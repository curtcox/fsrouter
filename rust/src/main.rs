use axum::{
    body::{to_bytes, Body, Bytes},
    extract::{ConnectInfo, State},
    http::{
        header::{CONTENT_LENGTH, CONTENT_TYPE, HOST},
        request::Parts,
        HeaderMap, HeaderName, HeaderValue, Method, Response, StatusCode,
    },
    routing::any,
    Router,
};
use serde_json::{json, Map, Value};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    error::Error,
    fs,
    io::Write,
    net::SocketAddr,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::TcpListener,
    process::Command,
    sync::mpsc,
    task::{AbortHandle, JoinSet},
    time::timeout,
};
use url::{form_urlencoded, Host, Url};
use urlencoding::{decode, encode};
use walkdir::WalkDir;

/// Unlike the standard one, this does not panic when nothing reads stderr any more. An
/// MCP client that started this server may close it.
macro_rules! eprintln {
    ($($arg:tt)*) => {{
        let _ = writeln!(std::io::stderr(), $($arg)*);
    }};
}

const HTTP_METHODS: [&str; 7] = ["GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"];

#[derive(Default)]
struct Node {
    literal: BTreeMap<String, Node>,
    param: Option<Box<Node>>,
    param_name: String,
    handlers: BTreeMap<String, PathBuf>,
    implicit_handler: Option<PathBuf>,
}

impl Node {
    fn handler(&self, method: &str) -> Option<&PathBuf> {
        self.handlers.get(method).or(self.implicit_handler.as_ref())
    }

    fn match_segments<'a>(&'a self, segs: &[String]) -> Option<(&'a Node, BTreeMap<String, String>)> {
        let mut params = BTreeMap::new();
        let mut cur = self;
        for seg in segs {
            if let Some(child) = cur.literal.get(seg) {
                cur = child;
            } else if let Some(param) = cur.param.as_deref() {
                params.insert(param.param_name.clone(), seg.clone());
                cur = param;
            } else {
                return None;
            }
        }
        Some((cur, params))
    }
}

struct AppState {
    root: Arc<Node>,
    timeout: Duration,
    listen_addr: String,
    route_dir: PathBuf,
    /// The problems of MCP definition files that are already logged.
    mcp_problems: Mutex<Vec<String>>,
}

/// What a handler is told about the connection. All of it is empty over MCP's stdio.
#[derive(Clone, Default)]
struct Connection {
    remote_addr: String,
    server_name: String,
    server_port: Option<String>,
}

const SINGLE_USER: &str = "fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in.";

#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    let route_dir = env_or("ROUTE_DIR", "./routes");
    let addr = env_or("LISTEN_ADDR", "127.0.0.1:8080");
    let timeout_sec = env_or("COMMAND_TIMEOUT", "30")
        .parse::<u64>()
        .ok()
        .filter(|value| *value > 0)
        .unwrap_or(30);

    let stdio = match std::env::var_os("MCP_STDIO").unwrap_or_default().to_string_lossy().as_ref() {
        "" | "0" => false,
        "1" => true,
        value => {
            eprintln!("invalid MCP_STDIO: {value}");
            std::process::exit(1);
        }
    };

    let root = match build_tree(Path::new(&route_dir)) {
        Ok(root) => root,
        Err(err) => {
            eprintln!("failed to scan {route_dir}: {err}");
            std::process::exit(1);
        }
    };

    log_routes(&root, &route_dir);

    let route_dir_abs = std::fs::canonicalize(&route_dir)
        .unwrap_or_else(|_| PathBuf::from(&route_dir));
    let state = Arc::new(AppState {
        root: Arc::new(root),
        timeout: Duration::from_secs(timeout_sec),
        listen_addr: addr.clone(),
        route_dir: route_dir_abs,
        mcp_problems: Mutex::default(),
    });

    let mcp = match start_mcp(&state) {
        Ok(false) if stdio => Err(format!("MCP_STDIO needs {}", state.route_dir.join(DEFINITION).display())),
        result => result,
    };
    if let Err(problem) = mcp {
        eprintln!("{problem}");
        std::process::exit(1);
    }
    if stdio {
        eprintln!("speaking MCP on stdin and stdout");
        eprintln!("{SINGLE_USER}");
        serve_stdio(state).await;
        std::process::exit(0); // do not wait for a read of stdin
    }

    let app = Router::new()
        .fallback(any(handle_request))
        .with_state(state);

    let bind_addr = normalize_listen_addr(&addr);
    let listener = TcpListener::bind(&bind_addr).await?;

    eprintln!("listening on {} (timeout {}s)", addr, timeout_sec);
    eprintln!("{SINGLE_USER}");
    if !["127.", "localhost:", "[::1]:"].iter().any(|local| addr.starts_with(local)) {
        eprintln!("LISTEN_ADDR={addr} also lets other computers in, which fsrouter is not meant for. Use 127.0.0.1.");
    }

    axum::serve(listener, app.into_make_service_with_connect_info::<SocketAddr>())
        .with_graceful_shutdown(shutdown_signal())
        .await?;

    Ok(())
}

async fn handle_request(
    State(state): State<Arc<AppState>>,
    ConnectInfo(remote_addr): ConnectInfo<SocketAddr>,
    request: axum::http::Request<Body>,
) -> Response<Body> {
    let start = Instant::now();
    let method = request.method().clone();
    let raw_path = request.uri().path().to_string();

    let segs = match normalize_request_path(&raw_path) {
        Ok(segs) => segs,
        Err(response) => {
            log_request(method.as_str(), &raw_path, response.status(), start.elapsed());
            return response;
        }
    };

    let (parts, body) = request.into_parts();
    let body = match to_bytes(body, usize::MAX).await {
        Ok(body) => body,
        Err(err) => {
            let response = json_response(
                StatusCode::BAD_REQUEST,
                json!({"error":"invalid_body","message":err.to_string()}),
            );
            log_request(method.as_str(), &raw_path, response.status(), start.elapsed());
            return response;
        }
    };

    let host = parts
        .headers
        .get(HOST)
        .and_then(|value| value.to_str().ok())
        .unwrap_or(&state.listen_addr);
    let (server_name, server_port) = split_host_port(host);
    let connection = Connection { remote_addr: remote_addr.to_string(), server_name, server_port };

    if segs == [DEFINITION] {
        if let Some(response) = serve_mcp(&state, &parts, &body, &connection).await {
            log_request(method.as_str(), &raw_path, response.status(), start.elapsed());
            return response;
        }
    }

    let (node, params) = match state.root.match_segments(&segs) {
        Some(result) => result,
        None => {
            let response = serve_filesystem(&state, &parts, &body, &connection, &segs, &raw_path).await;
            log_request(method.as_str(), &raw_path, response.status(), start.elapsed());
            return response;
        }
    };

    if node.handlers.is_empty() && node.implicit_handler.is_none() {
        let response = serve_filesystem(&state, &parts, &body, &connection, &segs, &raw_path).await;
        log_request(method.as_str(), &raw_path, response.status(), start.elapsed());
        return response;
    }

    let handler_path = if let Some(path) = node.handler(method.as_str()) {
        path
    } else {
        // Method handlers exist but none match this method
        let allowed: Vec<String> = node.handlers.keys().cloned().collect();
        let mut response = json_response(
            StatusCode::METHOD_NOT_ALLOWED,
            json!({"error":"method_not_allowed","allow":allowed}),
        );
        if let Ok(value) = HeaderValue::from_str(&node.handlers.keys().cloned().collect::<Vec<_>>().join(", ")) {
            response.headers_mut().insert("Allow", value);
        }
        log_request(method.as_str(), &raw_path, response.status(), start.elapsed());
        return response;
    };

    let response = handle_handler(
        &state,
        &parts,
        &body,
        &connection,
        handler_path,
        &params,
    )
    .await;

    log_request(method.as_str(), &raw_path, response.status(), start.elapsed());
    response
}

async fn handle_handler(
    state: &AppState,
    parts: &Parts,
    body: &Bytes,
    connection: &Connection,
    path: &Path,
    params: &BTreeMap<String, String>,
) -> Response<Body> {
    let metadata = match fs::metadata(path) {
        Ok(metadata) => metadata,
        Err(err) => {
            return json_response(
                StatusCode::INTERNAL_SERVER_ERROR,
                json!({"error":"handler_stat_failed","message":err.to_string()}),
            );
        }
    };

    if !is_executable(&metadata) {
        return serve_static(path, parts.method == Method::HEAD).await;
    }

    let mut command = Command::new(path);
    command
        .current_dir(path.parent().unwrap_or_else(|| Path::new(".")))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    for (key, value) in build_env(parts, params, connection) {
        command.env(key, value);
    }

    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(err) => {
            return json_response(
                StatusCode::BAD_GATEWAY,
                json!({"error":"exec_failed","message":err.to_string()}),
            );
        }
    };

    if let Some(mut stdin) = child.stdin.take() {
        // Not here: a handler may write before it has read everything.
        let body = body.clone();
        tokio::spawn(async move { stdin.write_all(&body).await });
    }

    let output = match timeout(state.timeout, child.wait_with_output()).await {
        Ok(result) => match result {
            Ok(output) => output,
            Err(err) => {
                return json_response(
                    StatusCode::BAD_GATEWAY,
                    json!({"error":"exec_failed","message":err.to_string()}),
                );
            }
        },
        Err(_) => {
            return json_response(
                StatusCode::GATEWAY_TIMEOUT,
                json!({"error":"handler_timeout","timeout_seconds":state.timeout.as_secs()}),
            );
        }
    };

    if !output.stderr.is_empty() {
        eprintln!(
            "  [handler stderr] {}",
            String::from_utf8_lossy(&output.stderr).trim_end_matches('\n')
        );
    }

    // A handler that a signal ended has no code.
    let exit_code = output.status.code().unwrap_or(128);
    let mut raw = output.stdout;
    if raw.is_empty() && exit_code != 0 && !output.stderr.is_empty() {
        raw = output.stderr;
    }

    handler_response(raw, exit_code, parts.method == Method::HEAD)
}

async fn serve_static(path: &Path, suppress_body: bool) -> Response<Body> {
    let data = match tokio::fs::read(path).await {
        Ok(data) => data,
        Err(err) => {
            return json_response(
                StatusCode::INTERNAL_SERVER_ERROR,
                json!({"error":"static_read_failed","message":err.to_string()}),
            );
        }
    };

    let content_type = mime_guess::from_path(path)
        .first_or_octet_stream()
        .essence_str()
        .to_string();

    let mut response = Response::new(if suppress_body {
        Body::empty()
    } else {
        Body::from(data)
    });
    *response.status_mut() = StatusCode::OK;
    if let Ok(value) = HeaderValue::from_str(&content_type) {
        response.headers_mut().insert(CONTENT_TYPE, value);
    }
    response
}

fn handler_response(body: Vec<u8>, exit_code: i32, suppress_body: bool) -> Response<Body> {
    let mut response = Response::new(if suppress_body {
        Body::empty()
    } else {
        Body::from(body)
    });
    *response.status_mut() = exit_to_status(exit_code);
    response
        .headers_mut()
        .insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    response
}

fn exit_to_status(code: i32) -> StatusCode {
    match code {
        0 => StatusCode::OK,
        1 => StatusCode::BAD_REQUEST,
        _ => StatusCode::INTERNAL_SERVER_ERROR,
    }
}

fn build_tree(route_dir: &Path) -> std::io::Result<Node> {
    let abs = fs::canonicalize(route_dir)?;
    let mut root = Node::default();

    for entry in WalkDir::new(&abs).follow_links(true) {
        let entry = match entry {
            Ok(entry) => entry,
            Err(err) => {
                eprintln!("warning: {err}");
                continue;
            }
        };

        if entry.file_type().is_dir() {
            continue;
        }

        let method = entry.file_name().to_string_lossy().to_uppercase();
        if HTTP_METHODS.contains(&method.as_str()) {
            let parent = entry.path().parent().unwrap_or(abs.as_path());
            let rel = parent.strip_prefix(&abs).unwrap_or_else(|_| Path::new(""));
            let segs = path_segments(rel);

            let mut cur = &mut root;
            for seg in segs {
                if let Some(name) = seg.strip_prefix(':') {
                    let param = cur.param.get_or_insert_with(|| Box::new(Node::default()));
                    if param.param_name.is_empty() {
                        param.param_name = name.to_string();
                    }
                    cur = param.as_mut();
                } else {
                    cur = cur.literal.entry(seg).or_default();
                }
            }

            cur.handlers.insert(method, entry.path().to_path_buf());
        } else {
            // Check if executable
            if let Ok(metadata) = fs::metadata(entry.path()) {
                if is_executable(&metadata) {
                    let rel = entry.path().strip_prefix(&abs).unwrap_or(Path::new(""));
                    let segs = path_segments(rel);
                    let mut cur = &mut root;
                    for seg in segs {
                        if let Some(name) = seg.strip_prefix(':') {
                            let param = cur.param.get_or_insert_with(|| Box::new(Node::default()));
                            if param.param_name.is_empty() {
                                param.param_name = name.to_string();
                            }
                            cur = param.as_mut();
                        } else {
                            cur = cur.literal.entry(seg).or_default();
                        }
                    }
                    cur.implicit_handler = Some(entry.path().to_path_buf());
                }
            }
        }
    }

    Ok(root)
}

fn path_segments(path: &Path) -> Vec<String> {
    path.components()
        .filter_map(|component| component.as_os_str().to_str().map(ToOwned::to_owned))
        .filter(|segment| !segment.is_empty() && segment != ".")
        .collect()
}

fn normalize_request_path(raw_path: &str) -> Result<Vec<String>, Response<Body>> {
    let mut segs = Vec::new();

    for segment in raw_path.split('/') {
        if segment.is_empty() {
            continue;
        }

        let decoded = match decode(segment) {
            Ok(decoded) => decoded.into_owned(),
            Err(_) => {
                return Err(json_response(
                    StatusCode::BAD_REQUEST,
                    json!({"error":"invalid_path","path":raw_path}),
                ));
            }
        };

        // An encoded separator can hide a ".." inside one segment.
        if decoded.contains('\0') || decoded.split(['/', '\\']).any(|part| part == "..") {
            return Err(json_response(
                StatusCode::BAD_REQUEST,
                json!({"error":"invalid_path","path":raw_path}),
            ));
        }

        segs.push(decoded);
    }

    Ok(segs)
}

fn build_env(
    parts: &Parts,
    params: &BTreeMap<String, String>,
    connection: &Connection,
) -> Vec<(String, String)> {
    let mut env = Vec::new();

    env.push(("REQUEST_METHOD".to_string(), parts.method.as_str().to_string()));
    env.push((
        "REQUEST_URI".to_string(),
        parts
            .uri
            .path_and_query()
            .map(|value| value.as_str().to_string())
            .unwrap_or_else(|| parts.uri.path().to_string()),
    ));
    env.push(("REQUEST_PATH".to_string(), parts.uri.path().to_string()));
    env.push((
        "QUERY_STRING".to_string(),
        parts.uri.query().unwrap_or("").to_string(),
    ));
    env.push((
        "CONTENT_TYPE".to_string(),
        header_text(&parts.headers, CONTENT_TYPE.as_str()).unwrap_or_default(),
    ));
    env.push((
        "CONTENT_LENGTH".to_string(),
        header_text(&parts.headers, CONTENT_LENGTH.as_str()).unwrap_or_default(),
    ));
    env.push(("REMOTE_ADDR".to_string(), connection.remote_addr.clone()));
    env.push(("SERVER_NAME".to_string(), connection.server_name.clone()));
    if let Some(port) = &connection.server_port {
        env.push(("SERVER_PORT".to_string(), port.clone()));
    }

    for (key, value) in params {
        env.push((format!("PARAM_{}", env_key(key)), value.clone()));
    }

    let mut seen_query = HashSet::new();
    if let Some(query) = parts.uri.query() {
        for (key, value) in form_urlencoded::parse(query.as_bytes()) {
            let key = key.into_owned();
            if seen_query.insert(key.clone()) {
                env.push((format!("QUERY_{}", env_key(&key)), value.into_owned()));
            }
        }
    }

    for name in parts.headers.keys() {
        // These two have variables of their own.
        if name == CONTENT_TYPE || name == CONTENT_LENGTH {
            continue;
        }
        if let Some(value) = header_text(&parts.headers, name.as_str()) {
            env.push((format!("HTTP_{}", env_key(name.as_str())), value));
        }
    }

    env
}

fn env_key(value: &str) -> String {
    value.to_uppercase().replace('-', "_")
}

/// The first value of a header.
fn header_text(headers: &HeaderMap, name: &str) -> Option<String> {
    headers
        .get(name)
        .map(|value| String::from_utf8_lossy(value.as_bytes()).into_owned())
}

fn split_host_port(host: &str) -> (String, Option<String>) {
    if host.is_empty() {
        return (String::new(), None);
    }

    if host.starts_with('[') {
        if let Some(end) = host.find(']') {
            let name = host[1..end].to_string();
            let port = host[end + 1..].strip_prefix(':').map(ToOwned::to_owned);
            return (name, port);
        }
    }

    if host.matches(':').count() == 1 {
        if let Some((name, port)) = host.rsplit_once(':') {
            return (name.to_string(), Some(port.to_string()));
        }
    }

    (host.to_string(), None)
}

fn normalize_listen_addr(addr: &str) -> String {
    if addr.starts_with(':') {
        format!("0.0.0.0{addr}")
    } else {
        addr.to_string()
    }
}

fn env_or(key: &str, fallback: &str) -> String {
    std::env::var(key).unwrap_or_else(|_| fallback.to_string())
}

/// `method` is `*` for an implicit handler.
struct Route {
    pattern: String,
    method: String,
    path: PathBuf,
}

/// Every route, by pattern and then method.
fn sorted_routes(root: &Node) -> Vec<Route> {
    let mut routes = Vec::new();
    collect_routes(root, String::new(), &mut routes);
    routes.sort_by(|a, b| a.pattern.cmp(&b.pattern).then_with(|| a.method.cmp(&b.method)));
    routes
}

fn log_routes(root: &Node, route_dir: &str) {
    eprintln!("routes from {route_dir}:");
    for Route { pattern, method, path } in sorted_routes(root) {
        let tag = match fs::metadata(&path) {
            Ok(metadata) if is_executable(&metadata) => "exec",
            Ok(_) => "static",
            Err(_) => "unknown",
        };
        eprintln!("  {:<7} {:<45} → {} [{}]", method, pattern, path.display(), tag);
    }
}

fn collect_routes(node: &Node, prefix: String, routes: &mut Vec<Route>) {
    let implicit = node.implicit_handler.iter().map(|path| ("*", path));
    for (method, path) in node.handlers.iter().map(|(method, path)| (method.as_str(), path)).chain(implicit) {
        routes.push(Route { pattern: format!("/{prefix}"), method: method.to_string(), path: path.clone() });
    }

    for (segment, child) in &node.literal {
        collect_routes(child, join_prefix(&prefix, segment), routes);
    }

    if let Some(param) = node.param.as_deref() {
        collect_routes(param, join_prefix(&prefix, &format!(":{}", param.param_name)), routes);
    }
}

fn join_prefix(prefix: &str, segment: &str) -> String {
    if prefix.is_empty() {
        segment.to_string()
    } else {
        format!("{prefix}/{segment}")
    }
}

async fn serve_filesystem(
    state: &AppState,
    parts: &Parts,
    body: &Bytes,
    connection: &Connection,
    segs: &[String],
    raw_path: &str,
) -> Response<Body> {
    let route_dir = &state.route_dir;
    // Never a name, and joining an absolute one would replace the route directory.
    if segs.iter().any(|seg| seg.contains('/')) {
        return json_response(StatusCode::NOT_FOUND, json!({"error":"not_found","path":raw_path}));
    }
    let full_path: PathBuf = segs.iter().fold(route_dir.to_path_buf(), |acc, s| acc.join(s));
    match tokio::fs::metadata(&full_path).await {
        Err(_) => json_response(StatusCode::NOT_FOUND, json!({"error":"not_found","path":raw_path})),
        Ok(meta) if meta.is_file() => handle_handler(state, parts, body, connection, &full_path, &BTreeMap::new()).await,
        Ok(_) => {
            if let Some((kind, path)) = find_directory_index(&full_path).await {
                let _ = kind;
                handle_handler(state, parts, body, connection, &path, &BTreeMap::new()).await
            } else {
                serve_dir_listing(&full_path, raw_path, parts.method == Method::HEAD).await
            }
        }
    }
}

async fn find_directory_index(dir_path: &Path) -> Option<(&'static str, PathBuf)> {
    for name in ["index.html", "index.htm"] {
        let candidate = dir_path.join(name);
        if let Ok(metadata) = tokio::fs::metadata(&candidate).await {
            if metadata.is_file() {
                return Some(("static", candidate));
            }
        }
    }

    let mut rd = tokio::fs::read_dir(dir_path).await.ok()?;
    let mut candidates: Vec<PathBuf> = Vec::new();
    while let Ok(Some(entry)) = rd.next_entry().await {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if !name.starts_with("index.") {
            continue;
        }
        let path = entry.path();
        if let Ok(metadata) = entry.metadata().await {
            if metadata.is_file() && is_executable(&metadata) {
                candidates.push(path);
            }
        }
    }
    candidates.sort();
    candidates.into_iter().next().map(|path| ("exec", path))
}

async fn serve_dir_listing(dir_path: &Path, request_path: &str, suppress_body: bool) -> Response<Body> {
    let mut rd = match tokio::fs::read_dir(dir_path).await {
        Err(err) => {
            return json_response(
                StatusCode::INTERNAL_SERVER_ERROR,
                json!({"error":"dir_listing_failed","message":err.to_string()}),
            );
        }
        Ok(rd) => rd,
    };
    let mut entries: Vec<(String, bool)> = Vec::new();
    while let Ok(Some(entry)) = rd.next_entry().await {
        let is_dir = entry.file_type().await.map(|t| t.is_dir()).unwrap_or(false);
        entries.push((entry.file_name().to_string_lossy().to_string(), is_dir));
    }
    entries.sort_by(|a, b| a.0.cmp(&b.0));

    let title = format!("Index of {}", request_path);
    let mut html = format!(
        "<!DOCTYPE html><html><head><title>{title}</title></head><body><h1>{title}</h1><ul>"
    );
    if request_path != "/" {
        html.push_str(r#"<li><a href="../">../</a></li>"#);
    }
    for (name, is_dir) in &entries {
        if *is_dir {
            html.push_str(&format!(r#"<li><a href="{name}/">{name}/</a></li>"#));
        } else {
            html.push_str(&format!(r#"<li><a href="{name}">{name}</a></li>"#));
        }
    }
    html.push_str(&format!("</ul><footer><p>{SINGLE_USER}</p></footer></body></html>"));

    let body_bytes = html.into_bytes();
    let len = body_bytes.len();
    let mut response = Response::new(if suppress_body { Body::empty() } else { Body::from(body_bytes) });
    *response.status_mut() = StatusCode::OK;
    response.headers_mut().insert(CONTENT_TYPE, HeaderValue::from_static("text/html; charset=utf-8"));
    if let Ok(v) = HeaderValue::from_str(&len.to_string()) {
        response.headers_mut().insert("content-length", v);
    }
    response
}

fn json_response(status: StatusCode, value: serde_json::Value) -> Response<Body> {
    let body = serde_json::to_vec(&value).unwrap_or_else(|_| b"{}".to_vec());
    let mut response = Response::new(Body::from(body));
    *response.status_mut() = status;
    response
        .headers_mut()
        .insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    response
}

fn log_request(method: &str, path: &str, status: StatusCode, elapsed: Duration) {
    eprintln!("{} {} → {} ({elapsed:?})", method, path, status.as_u16());
}

#[cfg(unix)]
fn is_executable(metadata: &fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt;
    metadata.permissions().mode() & 0o111 != 0
}

#[cfg(not(unix))]
fn is_executable(_: &fs::Metadata) -> bool {
    false
}

async fn shutdown_signal() {
    #[cfg(unix)]
    {
        let mut terminate = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
            .expect("failed to install SIGTERM handler");
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {},
            _ = terminate.recv() => {},
        }
    }

    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

/* MCP definition files (spec/MCP.md §2, §3, §5) */

type Object = Map<String, Value>;
/// Name, what the value must be, and whether it is that.
type Field = (&'static str, &'static str, fn(&Value) -> bool);

const DEFINITION: &str = "mcp.json";
const DEFAULT_VALUES: &str = r#""include" or "exclude""#;
const OBJECT_SCHEMA: &str = r#"a JSON Schema with "type": "object""#;
const BODY_METHODS: [&str; 3] = ["POST", "PUT", "PATCH"];
const CALL_METHODS: [&str; 5] = ["GET", "POST", "PUT", "PATCH", "DELETE"];

const TOOLS_FIELD: Field = ("tools", "an object", Value::is_object);
const DIRECTORY_FIELDS: [Field; 1] = [TOOLS_FIELD];
const ROOT_FIELDS: [Field; 4] = [
    ("default", DEFAULT_VALUES, |value| value == "include" || value == "exclude"),
    ("name", "text", Value::is_string),
    ("instructions", "text", Value::is_string),
    TOOLS_FIELD,
];
const ENTRY_FIELDS: [Field; 10] = [
    ("name", "1 to 64 of A-Z a-z 0-9 _ -", |value| value.as_str().is_some_and(is_tool_name)),
    ("title", "text", Value::is_string),
    ("description", "text", Value::is_string),
    ("path", OBJECT_SCHEMA, is_object_schema),
    ("query", r#"a JSON Schema with "type": "object", or false"#, |value| {
        *value == false || is_object_schema(value)
    }),
    ("headers", OBJECT_SCHEMA, is_object_schema),
    ("body", "a JSON Schema, true or false", is_schema),
    ("contentType", "a content type", |value| {
        value.as_str().is_some_and(|text| HeaderValue::from_bytes(text.as_bytes()).is_ok())
    }),
    ("method", "an HTTP method", |value| value.as_str().is_some_and(|method| HTTP_METHODS.contains(&method))),
    ("annotations", "an object", Value::is_object),
];

fn is_schema(value: &Value) -> bool {
    value.is_object() || value.is_boolean()
}

fn is_object_schema(value: &Value) -> bool {
    value["type"] == "object"
        && value.get("properties").is_none_or(|properties| {
            properties.as_object().is_some_and(|properties| properties.values().all(is_schema))
        })
        && value.get("required").is_none_or(|required| {
            required.as_array().is_some_and(|names| names.iter().all(Value::is_string))
        })
}

fn is_tool_name_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_' || c == '-'
}

fn is_tool_name(name: &str) -> bool {
    (1..=64).contains(&name.len()) && name.chars().all(is_tool_name_char)
}

fn is_content_header(name: &str) -> bool {
    name.eq_ignore_ascii_case("content-type") || name.eq_ignore_ascii_case("content-length")
}

fn check_fields(object: &Object, fields: &[Field], place: &str) -> Result<(), String> {
    for (name, value) in object {
        match fields.iter().find(|field| field.0 == name) {
            None => return Err(format!("{place}unknown field \"{name}\"")),
            Some((_, expected, fits)) if !fits(value) => {
                return Err(format!("{place}\"{name}\" must be {expected}"));
            }
            Some(_) => {}
        }
    }
    Ok(())
}

fn file_name(path: &Path) -> String {
    path.file_name().unwrap_or_default().to_string_lossy().into_owned()
}

fn is_method_file(path: &Path) -> bool {
    HTTP_METHODS.contains(&file_name(path).to_uppercase().as_str())
}

fn segments_of(pattern: &str) -> impl Iterator<Item = &str> {
    pattern.split('/').filter(|segment| !segment.is_empty())
}

fn params_of(pattern: &str) -> Vec<&str> {
    segments_of(pattern).filter_map(|segment| segment.strip_prefix(':')).collect()
}

/// The names of the properties of the schema that `entry` has in a field.
fn properties_of<'a>(entry: &'a Object, field: &str) -> impl Iterator<Item = &'a String> {
    entry
        .get(field)
        .and_then(|schema| schema["properties"].as_object())
        .into_iter()
        .flat_map(Map::keys)
}

/// The definition file directly in `directory`. An executable one is a handler (§2.1).
fn definition_at(directory: &Path) -> Option<PathBuf> {
    let path = directory.join(DEFINITION);
    match fs::metadata(&path) {
        Ok(metadata) => (metadata.is_file() && !is_executable(&metadata)).then_some(path),
        Err(err) => (err.kind() != std::io::ErrorKind::NotFound).then_some(path),
    }
}

/// What the file says, or why it is invalid (§5.1).
fn read_definition(state: &AppState, path: &Path, routes: &[Route]) -> Result<Object, String> {
    let directory = path.parent().unwrap_or(Path::new(""));
    let at_root = directory == state.route_dir;
    let data = fs::read(path).map_err(|err| err.to_string())?;
    let data = data.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&data);
    let Value::Object(content) = serde_json::from_slice(data).map_err(|err| err.to_string())? else {
        return Err("it must hold one JSON object".to_string());
    };
    check_fields(&content, if at_root { &ROOT_FIELDS } else { &DIRECTORY_FIELDS }, "")?;
    if at_root && !content.contains_key("default") {
        return Err(format!("\"default\" must be {DEFAULT_VALUES}"));
    }

    let Some(tools) = content.get("tools").and_then(Value::as_object) else {
        return Ok(content);
    };
    let files: HashSet<_> = fs::read_dir(directory)
        .and_then(|entries| entries.map(|entry| Ok(entry?.file_name())).collect::<Result<_, _>>())
        .map_err(|err| err.to_string())?;
    for (key, entry) in tools {
        let place = format!("tools: \"{key}\": ");
        if !files.contains(std::ffi::OsStr::new(key)) {
            return Err(format!("{place}there is no such file here"));
        }
        let handler = directory.join(key);
        let metadata = fs::metadata(&handler).map_err(|err| format!("{place}{err}"))?;
        if !metadata.is_file() || !(is_method_file(&handler) || is_executable(&metadata)) {
            return Err(format!("{place}this is not a handler"));
        }
        if entry.is_boolean() {
            continue;
        }
        let Some(entry) = entry.as_object() else {
            return Err(format!("{place}must be true, false or an object"));
        };
        check_fields(entry, &ENTRY_FIELDS, &place)?;
        if entry.contains_key("method") && is_method_file(&handler) {
            return Err(format!("{place}\"method\" is only for a handler of all methods"));
        }
        let pattern = match routes.iter().find(|route| route.path == handler) {
            Some(route) => route.pattern.clone(),
            // A handler added since startup has no route yet.
            None => handler.strip_prefix(&state.route_dir).unwrap_or(&handler).to_string_lossy().into_owned(),
        };
        let params = params_of(&pattern);
        if let Some(name) = properties_of(entry, "path").find(|name| !params.contains(&name.as_str())) {
            return Err(format!("{place}\"path\" has \"{name}\", which is no parameter of {pattern}"));
        }
        if let Some(name) = properties_of(entry, "headers").find(|name| is_content_header(name)) {
            return Err(format!("{place}\"headers\" cannot have {name}"));
        }
    }
    Ok(content)
}

/// A route as MCP offers it.
struct Tool {
    name: String,
    label: String,
    pattern: String,
    path: PathBuf,
    /// `None` when a call may choose it.
    method: Option<String>,
    content_type: Option<String>,
    definition: Value,
}

/// The name that comes from the route (§3).
fn tool_name(route: &Route) -> String {
    let method = (route.method != "*").then(|| route.method.to_lowercase());
    let segments = segments_of(&route.pattern).map(|segment| match segment.strip_prefix(':') {
        Some(name) => format!("by_{name}"),
        None => segment.to_string(),
    });
    let name = method.into_iter().chain(segments).collect::<Vec<_>>().join("_");
    name.chars().map(|c| if is_tool_name_char(c) { c } else { '_' }).collect()
}

/// `entry` has what the definition file says about the route (§3, §4.1).
fn tool_of(route: &Route, entry: &Object) -> Tool {
    let text = |field: &str| entry.get(field).and_then(Value::as_str).map(ToOwned::to_owned);
    let implicit = route.method == "*";
    let method = if implicit { text("method") } else { Some(route.method.clone()) };
    let label = format!("{} {}", route.method, route.pattern);
    let name = text("name").unwrap_or_else(|| tool_name(route));

    let mut properties = Object::new();
    let mut required = Vec::new();
    let mut offer = |group: &'static str, schema: Value, needed: bool| {
        properties.insert(group.to_string(), schema);
        if needed {
            required.push(group);
        }
    };
    // A group with a schema of its own is required when something in it is.
    let needs = |schema: &Value| schema["required"].as_array().is_some_and(|names| !names.is_empty());

    let mut params = params_of(&route.pattern);
    params.sort();
    params.dedup();
    if !params.is_empty() {
        let mut schema = entry.get("path").cloned().unwrap_or_else(|| json!({"type": "object"}));
        let all: Object = params
            .iter()
            .map(|name| {
                let written = schema["properties"].get(name).cloned();
                (name.to_string(), written.unwrap_or_else(|| json!({"type": "string"})))
            })
            .collect();
        schema["properties"] = Value::Object(all);
        schema["required"] = json!(params);
        schema["additionalProperties"] = json!(false);
        offer("path", schema, true);
    }
    match entry.get("query") {
        None => offer("query", json!({"type": "object"}), false),
        Some(Value::Bool(_)) => {}
        Some(schema) => offer("query", schema.clone(), needs(schema)),
    }
    if let Some(schema) = entry.get("headers") {
        offer("headers", schema.clone(), needs(schema));
    }
    let has_body = method.as_deref().is_none_or(|method| BODY_METHODS.contains(&method));
    match entry.get("body").unwrap_or(&json!(has_body)) {
        Value::Bool(false) => {}
        Value::Bool(true) => {
            let description = "The request body. Text is sent as it is, and any other value as JSON.";
            offer("body", json!({"description": description}), false);
        }
        schema => offer("body", schema.clone(), true),
    }
    if method.is_none() {
        let description = "Default: POST with a body, and GET without.";
        offer("method", json!({"type": "string", "enum": CALL_METHODS, "description": description}), false);
    }

    let mut input = json!({"type": "object", "properties": properties, "additionalProperties": false});
    if !required.is_empty() {
        input["required"] = json!(required);
    }
    let derived = if implicit { &route.pattern } else { &label };
    let mut definition = json!({
        "name": name,
        "description": text("description").unwrap_or_else(|| derived.clone()),
        "inputSchema": input,
    });
    for field in ["title", "annotations"] {
        if let Some(value) = entry.get(field) {
            definition[field] = value.clone();
        }
    }
    Tool {
        name,
        label,
        pattern: route.pattern.clone(),
        path: route.path.clone(),
        method,
        content_type: text("contentType"),
        definition,
    }
}

/// The tools as the definition files describe them. `root` is `None` when MCP is off
/// or the root file is invalid, and only then `root_problem` is set.
#[derive(Default)]
struct ToolSet {
    root: Option<Object>,
    root_problem: Option<String>,
    tools: Vec<Tool>,
    /// A line for each invalid file.
    invalid: Vec<String>,
    /// A line for each name that does not work.
    left_out: Vec<String>,
}

fn load_tools(state: &AppState) -> ToolSet {
    let routes = sorted_routes(&state.root);
    let load = |directory: &Path| match definition_at(directory) {
        Some(path) => read_definition(state, &path, &routes)
            .map(Some)
            .map_err(|problem| format!("{}: {problem}", path.display())),
        None => Ok(None),
    };
    let mut set = ToolSet::default();
    let root = load(&state.route_dir);
    match &root {
        Ok(None) => return set,
        Ok(content) => set.root = content.clone(),
        Err(problem) => {
            set.root_problem = Some(problem.clone());
            set.invalid.push(problem.clone());
        }
    }

    let mut files = HashMap::from([(state.route_dir.clone(), root)]);
    for route in &routes {
        let directory = route.path.parent().unwrap_or(Path::new(""));
        if !files.contains_key(directory) {
            let found = load(directory);
            if let Err(problem) = &found {
                set.invalid.push(problem.clone());
            }
            files.insert(directory.to_path_buf(), found);
        }
        let (Some(root), Ok(content)) = (&set.root, &files[directory]) else {
            continue;
        };
        let describes_url = route.method == "HEAD" || route.method == "OPTIONS";
        let fallback = Value::Bool(root["default"] == "include" && !describes_url);
        let written = content
            .as_ref()
            .and_then(|content| content.get("tools")?.get(file_name(&route.path)));
        match written.unwrap_or(&fallback) {
            Value::Bool(false) => {}
            Value::Object(entry) => set.tools.push(tool_of(route, entry)),
            _ => set.tools.push(tool_of(route, &Object::new())),
        }
    }

    let mut named: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for tool in &set.tools {
        named.entry(tool.name.clone()).or_default().push(tool.label.clone());
    }
    named.retain(|name, labels| !is_tool_name(name) || labels.len() > 1);
    set.tools.retain(|tool| !named.contains_key(&tool.name));
    for (name, labels) in named {
        let why = if is_tool_name(&name) { "is not unique" } else { "is too long" };
        set.left_out.push(format!("tool name {name} {why}, so MCP leaves out: {}", labels.join(", ")));
    }
    set
}

/// `load_tools`, with each problem logged when it appears.
fn current_tools(state: &AppState) -> ToolSet {
    let mut logged = state.mcp_problems.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let set = load_tools(state);
    let problems: Vec<String> = set.invalid.iter().chain(&set.left_out).cloned().collect();
    for problem in problems.iter().filter(|problem| !logged.contains(problem)) {
        eprintln!("mcp: {problem}");
    }
    *logged = problems;
    set
}

/// Logs the tools, and says whether MCP is on (§5.2).
fn start_mcp(state: &AppState) -> Result<bool, String> {
    let set = current_tools(state);
    if !set.invalid.is_empty() {
        return Err(format!("invalid MCP definitions, listed above: {}", set.invalid.len()));
    }
    for tool in &set.tools {
        eprintln!("MCP  {}  →  {}", tool.name, tool.label);
    }
    Ok(set.root.is_some())
}

/* MCP calls (spec/MCP.md §4) */

/// The text of a string, and a number or boolean as JSON writes it.
fn scalar(value: &Value) -> Option<String> {
    match value {
        Value::String(text) => Some(text.clone()),
        Value::Number(_) | Value::Bool(_) => Some(value.to_string()),
        _ => None,
    }
}

/// The request that a call stands for (§4.2), or which argument does not fit (§4.3).
fn equivalent_request(tool: &Tool, given: &Object) -> Result<(Parts, Bytes), String> {
    let input = &tool.definition["inputSchema"];
    let none = Object::new();
    let offered = input["properties"].as_object().unwrap_or(&none);
    if let Some(name) = given.keys().find(|name| !offered.contains_key(*name)) {
        let names = offered.keys().cloned().collect::<Vec<_>>().join(", ");
        return Err(format!("unknown argument {name}; expected one of: {names}"));
    }
    let group = |name: &str| match given.get(name) {
        None => Ok(&none),
        Some(value) => value.as_object().ok_or(format!("{name} must be an object")),
    };

    let values = group("path")?;
    let params = params_of(&tool.pattern);
    if let Some(name) = values.keys().find(|name| !params.contains(&name.as_str())) {
        return Err(format!("unknown parameter path.{name}"));
    }
    let mut target = String::new();
    for segment in segments_of(&tool.pattern) {
        target.push('/');
        let Some(name) = segment.strip_prefix(':') else {
            target.push_str(&encode(segment));
            continue;
        };
        let value = values.get(name).ok_or(format!("path.{name} is required"))?;
        let value = scalar(value).ok_or(format!("path.{name} must be text, a number or a boolean"))?;
        let encoded = encode(&value);
        if value.is_empty() || value == "." || normalize_request_path(&encoded).is_err() {
            return Err(format!("path.{name} is not a usable path segment"));
        }
        target.push_str(&encoded);
    }
    if target.is_empty() {
        target.push('/');
    }
    for name in input["required"].as_array().into_iter().flatten().filter_map(Value::as_str) {
        if !given.contains_key(name) {
            return Err(format!("{name} is required"));
        }
    }

    let mut separator = '?';
    for (name, value) in group("query")? {
        let items = value.as_array().map_or(std::slice::from_ref(value), Vec::as_slice);
        for item in items {
            let item = scalar(item)
                .ok_or(format!("query.{name} must be text, a number, a boolean or an array of these"))?;
            target.push_str(&format!("{separator}{}={}", encode(name), encode(&item)));
            separator = '&';
        }
    }

    let mut headers = HeaderMap::new();
    for (name, value) in group("headers")? {
        let header = HeaderName::from_bytes(name.as_bytes())
            .ok()
            .filter(|_| !is_content_header(name))
            .ok_or(format!("headers.{name} is not allowed"))?;
        let value = scalar(value)
            .and_then(|text| HeaderValue::from_bytes(text.as_bytes()).ok())
            .ok_or(format!("headers.{name} must be one line of text, a number or a boolean"))?;
        headers.insert(header, value);
    }

    let mut body = Bytes::new();
    if let Some(value) = given.get("body") {
        let (data, derived) = match value {
            Value::String(text) => (text.clone(), "text/plain; charset=utf-8"),
            _ => (value.to_string(), "application/json"),
        };
        let content_type = tool.content_type.as_deref().unwrap_or(derived);
        if let Ok(value) = HeaderValue::from_bytes(content_type.as_bytes()) {
            headers.insert(CONTENT_TYPE, value);
        }
        headers.insert(CONTENT_LENGTH, HeaderValue::from(data.len()));
        body = Bytes::from(data);
    }
    let chosen = match given.get("method") {
        None if given.contains_key("body") => "POST",
        None => "GET",
        Some(value) => value
            .as_str()
            .filter(|method| CALL_METHODS.contains(method))
            .ok_or(format!("method must be one of {}", CALL_METHODS.join(", ")))?,
    };

    let request = axum::http::Request::builder()
        .method(tool.method.as_deref().unwrap_or(chosen))
        .uri(target)
        .body(())
        .map_err(|err| format!("path and query do not make a request: {err}"))?;
    let (mut parts, ()) = request.into_parts();
    parts.headers = headers;
    Ok((parts, body))
}

fn base64(data: &[u8]) -> String {
    const DIGITS: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut text = String::with_capacity(data.len().div_ceil(3) * 4);
    for chunk in data.chunks(3) {
        let bits = (0..3).fold(0, |bits, i| bits << 8 | *chunk.get(i).unwrap_or(&0) as usize);
        for i in 0..4 {
            let digit = DIGITS[bits >> (18 - 6 * i) & 63] as char;
            text.push(if i <= chunk.len() { digit } else { '=' });
        }
    }
    text
}

/// The one content item of a result (§4.4).
fn content_of(body: Bytes, content_type: &str, path: &str) -> Value {
    let body = match String::from_utf8(body.into()) {
        Ok(text) => return json!({"type": "text", "text": text}),
        Err(err) => err.into_bytes(),
    };
    let mime_type = content_type.split(';').next().unwrap_or_default();
    let kind = mime_type.split('/').next().unwrap_or_default();
    if kind == "image" || kind == "audio" {
        return json!({"type": kind, "data": base64(&body), "mimeType": mime_type});
    }
    // Handler output is labelled JSON whatever it is, and JSON would have been text.
    let mime_type = if mime_type == "application/json" { "application/octet-stream" } else { mime_type };
    let uri = format!("fsrouter:{path}");
    json!({"type": "resource", "resource": {"uri": uri, "mimeType": mime_type, "blob": base64(&body)}})
}

/// Runs the tool's handler as its equivalent request would.
async fn call_tool(state: &AppState, tool: &Tool, given: &Object, connection: &Connection) -> Result<Value, RpcError> {
    let start = Instant::now();
    let (parts, body) = match equivalent_request(tool, given) {
        Ok(request) => request,
        Err(message) => {
            let text = json!({"error": "invalid_arguments", "message": message}).to_string();
            return Ok(json!({"content": [{"type": "text", "text": text}], "isError": true}));
        }
    };
    let path = parts.uri.path();
    let segs = normalize_request_path(path).unwrap_or_default();
    let response = match state.root.match_segments(&segs) {
        Some((node, params)) if node.handler(parts.method.as_str()) == Some(&tool.path) => {
            handle_handler(state, &parts, &body, connection, &tool.path, &params).await
        }
        // A literal segment can win over the tool's parameter; then this is another handler's URL.
        _ => json_response(StatusCode::NOT_FOUND, json!({"error":"not_found","path":path})),
    };
    let status = response.status();
    eprintln!("mcp: {} {} → {} ({:?})", parts.method, parts.uri, status.as_u16(), start.elapsed());
    let (answer, body) = response.into_parts();
    let body = to_bytes(body, usize::MAX)
        .await
        .map_err(|err| RpcError::new(-32603, format!("Internal error: {err}")))?;
    let content_type = header_text(&answer.headers, CONTENT_TYPE.as_str()).unwrap_or_default();
    Ok(json!({
        "content": [content_of(body, &content_type, path)],
        "isError": status.as_u16() >= 400,
        "_meta": {"fsrouter/status": status.as_u16()},
    }))
}

/* MCP messages (spec/MCP.md §6) */

const MCP_VERSION: &str = "1.0.0";
const REVISIONS: [&str; 3] = ["2026-07-28", "2025-11-25", "2025-06-18"];
const PROTOCOL_VERSION: &str = "io.modelcontextprotocol/protocolVersion";
const CLIENT_CAPABILITIES: &str = "io.modelcontextprotocol/clientCapabilities";
const SERVER_INFO: &str = "io.modelcontextprotocol/serverInfo";

/// The revisions whose clients open with `initialize`.
fn is_earlier(version: &str) -> bool {
    REVISIONS[1..].contains(&version)
}

/// An error to answer with: `code` is JSON-RPC's, `status` HTTP's.
struct RpcError {
    code: i32,
    message: String,
    status: StatusCode,
    data: Option<Value>,
}

impl RpcError {
    fn new(code: i32, message: impl Into<String>) -> Self {
        Self { code, message: message.into(), status: StatusCode::OK, data: None }
    }

    fn bad_request(code: i32, message: impl Into<String>) -> Self {
        Self { status: StatusCode::BAD_REQUEST, ..Self::new(code, message) }
    }

    fn unsupported(version: Value) -> Self {
        let data = json!({"supported": REVISIONS, "requested": version});
        Self { data: Some(data), ..Self::bad_request(-32022, "Unsupported protocol version") }
    }
}

/// A request, or a notification when it has no id.
struct Message {
    id: Option<Value>,
    method: String,
    params: Object,
}

impl Message {
    fn parse(data: &[u8]) -> Result<Self, RpcError> {
        let parsed = serde_json::from_slice(data).map_err(|_| RpcError::bad_request(-32700, "Parse error"))?;
        let read = |message: Value| {
            let Value::Object(mut message) = message else { return None };
            let id = message.remove("id");
            let id_fits = match &id {
                None | Some(Value::String(_)) => true,
                Some(Value::Number(number)) => {
                    number.is_i64() || number.is_u64() || number.as_f64().is_some_and(|value| value.fract() == 0.0)
                }
                Some(_) => false,
            };
            match (message.remove("jsonrpc"), message.remove("method"), message.remove("params")) {
                (Some(version), Some(Value::String(method)), None) if version == "2.0" && id_fits => {
                    Some(Self { id, method, params: Object::new() })
                }
                (Some(version), Some(Value::String(method)), Some(Value::Object(params)))
                    if version == "2.0" && id_fits =>
                {
                    Some(Self { id, method, params })
                }
                _ => None,
            }
        };
        read(parsed).ok_or_else(|| {
            RpcError::bad_request(-32600, "Invalid request: expected one JSON-RPC request or notification")
        })
    }

    fn meta(&self, name: &str) -> Option<&Value> {
        self.params.get("_meta")?.get(name)
    }

    /// The metadata that revision 2026-07-28 wants in each request.
    fn check_meta(&self) -> Result<(), RpcError> {
        let Some(version) = self.meta(PROTOCOL_VERSION) else {
            let message = format!("Missing _meta {PROTOCOL_VERSION}. Supported: {}", REVISIONS.join(", "));
            return Err(RpcError::bad_request(-32602, message));
        };
        if !REVISIONS.iter().any(|revision| version == revision) {
            return Err(RpcError::unsupported(version.clone()));
        }
        if !self.meta(CLIENT_CAPABILITIES).is_some_and(Value::is_object) {
            return Err(RpcError::bad_request(-32602, format!("Missing _meta {CLIENT_CAPABILITIES}")));
        }
        Ok(())
    }

    /// The headers that revision 2026-07-28 wants to match the message.
    fn check_headers(&self, headers: &HeaderMap) -> Result<(), RpcError> {
        let method = json!(self.method);
        let mut expected = vec![
            ("MCP-Protocol-Version", self.meta(PROTOCOL_VERSION)),
            ("Mcp-Method", Some(&method)),
        ];
        if self.method == "tools/call" {
            expected.push(("Mcp-Name", self.params.get("name")));
        }
        for (name, value) in expected {
            let Some(header) = header_text(headers, name) else {
                return Err(RpcError::bad_request(-32020, format!("Header mismatch: {name} is missing")));
            };
            // A value that a header cannot hold is sent in base64.
            let same = |value: &str| header == value || header == format!("=?base64?{}?=", base64(value.as_bytes()));
            if value.is_some_and(|value| !value.as_str().is_some_and(same)) {
                let message = format!("Header mismatch: {name} '{header}' does not match the body");
                return Err(RpcError::bad_request(-32020, message));
            }
        }
        Ok(())
    }
}

fn reply(id: Option<Value>, outcome: Result<Value, RpcError>) -> Value {
    let mut answer = json!({"jsonrpc": "2.0"});
    if let Some(id) = id {
        answer["id"] = id;
    }
    match outcome {
        Ok(result) => answer["result"] = result,
        Err(error) => {
            answer["error"] = json!({"code": error.code, "message": error.message});
            if let Some(data) = error.data {
                answer["error"]["data"] = data;
            }
        }
    }
    answer
}

/// The result for one request. `earlier` is for a client that opened with `initialize`.
async fn result_of(
    state: &AppState,
    message: &Message,
    earlier: bool,
    connection: &Connection,
) -> Result<Value, RpcError> {
    let set = current_tools(state);
    let written = |field: &str| set.root.as_ref()?.get(field)?.as_str();
    let server_info = json!({"name": written("name").unwrap_or("fsrouter"), "version": MCP_VERSION});
    let mut instructions = SINGLE_USER.to_string();
    if let Some(text) = written("instructions").filter(|text| !text.is_empty()) {
        instructions.push_str(&format!("\n\n{text}"));
    }
    let capabilities = json!({"tools": {}});
    let complete = |mut result: Value| {
        result["resultType"] = json!("complete");
        result["_meta"][SERVER_INFO] = server_info.clone();
        result
    };

    match message.method.as_str() {
        "server/discover" => {
            return Ok(complete(json!({
                "supportedVersions": REVISIONS, "capabilities": capabilities, "instructions": instructions,
                "ttlMs": 0, "cacheScope": "private",
            })));
        }
        "initialize" if earlier => {
            let asked = message.params.get("protocolVersion").and_then(Value::as_str);
            let version = asked.filter(|version| is_earlier(version)).unwrap_or(REVISIONS[1]);
            return Ok(json!({
                "protocolVersion": version, "capabilities": capabilities,
                "serverInfo": server_info, "instructions": instructions,
            }));
        }
        "ping" if earlier => return Ok(json!({})),
        "tools/list" | "tools/call" => {}
        method => {
            let status = if earlier { StatusCode::OK } else { StatusCode::NOT_FOUND };
            return Err(RpcError { status, ..RpcError::new(-32601, format!("Method not found: {method}")) });
        }
    }
    if set.root.is_none() {
        let missing = || format!("there is no {}", state.route_dir.join(DEFINITION).display());
        return Err(RpcError::new(-32603, set.root_problem.unwrap_or_else(missing)));
    }
    if message.method == "tools/list" {
        let tools: Vec<_> = set.tools.into_iter().map(|tool| tool.definition).collect();
        return Ok(complete(json!({"tools": tools, "ttlMs": 0, "cacheScope": "private"})));
    }

    let Some(name) = message.params.get("name").and_then(Value::as_str) else {
        return Err(RpcError::new(-32602, "Invalid params: name must be text"));
    };
    let none = Object::new();
    let given = match message.params.get("arguments") {
        None => &none,
        Some(Value::Object(given)) => given,
        Some(_) => return Err(RpcError::new(-32602, "Invalid params: arguments must be an object")),
    };
    let Some(tool) = set.tools.iter().find(|tool| tool.name == name) else {
        return Err(RpcError::new(-32602, format!("Unknown tool: {name}")));
    };
    Ok(complete(call_tool(state, tool, given, connection).await?))
}

/* MCP transports (spec/MCP.md §7) */

/// Answers a request for `/mcp.json`, or `None` for one to handle as without MCP.
async fn serve_mcp(state: &Arc<AppState>, parts: &Parts, body: &Bytes, connection: &Connection) -> Option<Response<Body>> {
    definition_at(&state.route_dir)?;
    let accept = header_text(&parts.headers, "accept").unwrap_or_default().to_lowercase();
    if parts.method == Method::DELETE || (parts.method == Method::GET && accept.contains("text/event-stream")) {
        let mut response = json_response(
            StatusCode::METHOD_NOT_ALLOWED,
            json!({"error":"method_not_allowed","allow":["GET","POST"]}),
        );
        response.headers_mut().insert("Allow", HeaderValue::from_static("GET, POST"));
        return Some(response);
    }
    if parts.method != Method::POST {
        return None;
    }

    let message = if header_text(&parts.headers, "origin").is_none_or(|origin| is_local_origin(&origin)) {
        Message::parse(body)
    } else {
        let error = RpcError::new(-32600, "Origin is not on this computer");
        Err(RpcError { status: StatusCode::FORBIDDEN, ..error })
    };
    let message = match message {
        Ok(message) => message,
        Err(error) => return Some(json_response(error.status, reply(None, Err(error)))),
    };
    let id = message.id.clone();
    if id.is_none() {
        let mut response = Response::new(Body::empty());
        *response.status_mut() = StatusCode::ACCEPTED;
        return Some(response);
    }
    let outcome = answer_post(state, message, &parts.headers, connection).await;
    let status = outcome.as_ref().map_or_else(|error| error.status, |_| StatusCode::OK);
    Some(json_response(status, reply(id, outcome)))
}

async fn answer_post(
    state: &Arc<AppState>,
    message: Message,
    headers: &HeaderMap,
    connection: &Connection,
) -> Result<Value, RpcError> {
    let version = header_text(headers, "mcp-protocol-version");
    let modern = message.meta(PROTOCOL_VERSION).is_some();
    if !modern && (message.method == "initialize" || version.as_deref().is_some_and(is_earlier)) {
        // For these clients a lost connection does not mean that the call is cancelled,
        // so the call has a task of its own.
        let (state, connection) = (state.clone(), connection.clone());
        let call = tokio::spawn(async move { result_of(&state, &message, true, &connection).await });
        return call.await.unwrap_or_else(|_| Err(RpcError::new(-32603, "Internal error")));
    }
    if let Some(version) = version.filter(|version| !modern && !REVISIONS.contains(&version.as_str())) {
        return Err(RpcError::unsupported(json!(version)));
    }
    message.check_headers(headers)?;
    message.check_meta()?;
    // The server drops this, and with it the handler, when the client goes away.
    result_of(state, &message, false, connection).await
}

/// Whether a page at this `Origin` is on this computer.
fn is_local_origin(origin: &str) -> bool {
    let url = Url::parse(origin);
    match url.as_ref().ok().and_then(Url::host) {
        Some(Host::Domain(name)) => name == "localhost",
        Some(Host::Ipv4(address)) => address.is_loopback(),
        Some(Host::Ipv6(address)) => address.is_loopback(),
        None => false,
    }
}

/// Speaks MCP on stdin and stdout until the input ends or a signal comes.
async fn serve_stdio(state: Arc<AppState>) {
    let (sender, mut lines) = mpsc::channel(16);
    tokio::spawn(async move {
        let mut input = BufReader::new(tokio::io::stdin());
        loop {
            let mut line = Vec::new();
            match input.read_until(b'\n', &mut line).await {
                Ok(0) => return,
                Ok(_) if sender.send(line).await.is_err() => return,
                Ok(_) => {}
                Err(err) => return eprintln!("error: mcp: {err}"),
            }
        }
    });
    // One task writes, so that a call which is cancelled cannot leave half a line.
    let (answers, mut written) = mpsc::unbounded_channel::<Value>();
    let writer = tokio::spawn(async move {
        let mut output = tokio::io::stdout();
        while let Some(answer) = written.recv().await {
            // The client may leave before it has read everything.
            let _ = output.write_all(format!("{answer}\n").as_bytes()).await;
            let _ = output.flush().await;
        }
    });

    let connection = Connection { server_port: Some(String::new()), ..Connection::default() };
    let mut calls = JoinSet::new();
    let mut running: HashMap<String, AbortHandle> = HashMap::new();
    let mut opened = false;
    let mut stop = std::pin::pin!(shutdown_signal());
    loop {
        let line = tokio::select! {
            line = lines.recv() => line,
            _ = &mut stop => None,
        };
        let Some(line) = line else { break };
        if line.trim_ascii().is_empty() {
            continue;
        }
        let message = match Message::parse(&line) {
            Ok(message) => message,
            Err(error) => {
                let _ = answers.send(reply(None, Err(error)));
                continue;
            }
        };
        let Some(id) = message.id.clone() else {
            if message.method == "notifications/cancelled" {
                let id = message.params.get("requestId").map(Value::to_string);
                if let Some(call) = id.and_then(|id| running.remove(&id)) {
                    call.abort();
                }
            }
            continue;
        };
        opened |= message.method == "initialize";
        let earlier = opened && message.meta(PROTOCOL_VERSION).is_none();
        let (state, connection, answers) = (state.clone(), connection.clone(), answers.clone());
        while calls.try_join_next().is_some() {}
        running.retain(|_, call| !call.is_finished());
        running.insert(
            id.to_string(),
            calls.spawn(async move {
                let outcome = match if earlier { Ok(()) } else { message.check_meta() } {
                    Ok(()) => result_of(&state, &message, earlier, &connection).await,
                    Err(error) => Err(error),
                };
                let _ = answers.send(reply(Some(id), outcome));
            }),
        );
    }

    eprintln!("shutting down...");
    let _ = timeout(Duration::from_secs(5), async { while calls.join_next().await.is_some() {} }).await;
    calls.shutdown().await; // kills the handlers that are left
    drop(answers);
    // Not for long: the client may not read.
    let _ = timeout(Duration::from_secs(1), writer).await;
}
