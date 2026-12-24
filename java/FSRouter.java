import com.sun.net.httpserver.Headers;
import com.sun.net.httpserver.HttpContext;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpHandler;
import com.sun.net.httpserver.HttpPrincipal;
import com.sun.net.httpserver.HttpServer;

import java.io.BufferedInputStream;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileDescriptor;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.PrintStream;
import java.net.InetSocketAddress;
import java.net.URI;
import java.net.URISyntaxException;
import java.net.URLDecoder;
import java.nio.ByteBuffer;
import java.nio.CharBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;
import java.nio.file.FileVisitResult;
import java.nio.file.FileVisitOption;
import java.nio.file.FileVisitor;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.attribute.BasicFileAttributes;
import java.nio.file.attribute.PosixFilePermission;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.Collections;
import java.util.Comparator;
import java.util.EnumSet;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.concurrent.Callable;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.Predicate;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

public class FSRouter {
    private static final Set<String> HTTP_METHODS = Set.of("GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "OPTIONS");

    private static final class Node {
        final Map<String, Node> literal = new TreeMap<>();
        Node param;
        String paramName = "";
        final Map<String, Path> handlers = new TreeMap<>();
        Path implicitHandler;

        MatchResult match(List<String> segs) {
            Map<String, String> params = new LinkedHashMap<>();
            Node cur = this;
            for (String seg : segs) {
                Node next = cur.literal.get(seg);
                if (next != null) {
                    cur = next;
                    continue;
                }
                if (cur.param != null) {
                    params.put(cur.param.paramName, seg);
                    cur = cur.param;
                    continue;
                }
                return new MatchResult(null, null);
            }
            return new MatchResult(cur, params);
        }
    }

    private record MatchResult(Node node, Map<String, String> params) {}
    private record RouteItem(String route, String method, Path path, String tag) {}
    private record ListenAddress(String host, int port) {}
    private record HostPort(String host, String port) {}
    private record ExchangeContext(String method, URI uri, Headers headers, InetSocketAddress remoteAddress, String server) {}

    public static void main(String[] args) throws Exception {
        useUtf8();
        String routeDir = envOr("ROUTE_DIR", "./routes");
        String listenAddr = envOr("LISTEN_ADDR", "127.0.0.1:8080");
        int timeoutSeconds = parseTimeout(envOr("COMMAND_TIMEOUT", "30"));

        String stdio = envOr("MCP_STDIO", "0");
        if (!stdio.equals("0") && !stdio.equals("1")) {
            System.err.println("invalid MCP_STDIO: " + stdio);
            System.exit(1);
        }

        Node root;
        Path realRouteDir;
        try {
            root = buildTree(routeDir);
            realRouteDir = Paths.get(routeDir).toRealPath();
        } catch (IOException e) {
            System.err.printf("failed to scan %s: %s%n", routeDir, e.getMessage());
            System.err.flush();
            System.exit(1);
            return;
        }

        printRoutes(root, routeDir);
        Mcp mcp = new Mcp(root, timeoutSeconds, realRouteDir);
        boolean mcpFits = mcp.start();
        if (!mcpFits || (stdio.equals("1") && !mcp.isOn())) {
            System.err.println(mcpFits ? "MCP_STDIO needs " + realRouteDir.resolve(DEFINITION) : "invalid MCP definition, see above");
            System.exit(1);
        }
        if (stdio.equals("1")) {
            System.err.println("speaking MCP on stdin and stdout");
            System.err.println(SINGLE_USER);
            serveStdio(mcp);
            return;
        }

        ListenAddress address = parseListenAddr(listenAddr);
        InetSocketAddress bind = address.host().isEmpty() ? new InetSocketAddress(address.port()) : new InetSocketAddress(address.host(), address.port());
        HttpServer server = HttpServer.create(bind, 0);
        Path routeDirAbs = Paths.get(routeDir).toAbsolutePath().normalize();
        server.createContext("/", new RouterHandler(root, timeoutSeconds, listenAddr, routeDirAbs, mcp));
        server.setExecutor(Executors.newCachedThreadPool());
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            System.err.println("shutting down...");
            System.err.flush();
            server.stop(0);
        }));
        System.err.printf("listening on %s (timeout %ds)%n", listenAddr, timeoutSeconds);
        System.err.println(SINGLE_USER);
        if (!listenAddr.startsWith("127.") && !listenAddr.startsWith("localhost:") && !listenAddr.startsWith("[::1]:")) {
            System.err.println("LISTEN_ADDR=" + listenAddr + " also lets other computers in, which fsrouter is not meant for. Use 127.0.0.1.");
        }
        System.err.flush();
        server.start();
    }

    private static final class RouterHandler implements HttpHandler {
        private final Node root;
        private final int timeoutSeconds;
        private final String listenAddr;
        private final Path routeDir;
        private final Mcp mcp;

        private RouterHandler(Node root, int timeoutSeconds, String listenAddr, Path routeDir, Mcp mcp) {
            this.root = root;
            this.timeoutSeconds = timeoutSeconds;
            this.listenAddr = listenAddr;
            this.routeDir = routeDir;
            this.mcp = mcp;
        }

        @Override
        public void handle(HttpExchange exchange) throws IOException {
            long start = System.nanoTime();
            String method = exchange.getRequestMethod().toUpperCase(Locale.ROOT);
            int status = isEndpoint(method, exchange.getRequestURI(), exchange.getRequestHeaders()) && mcp.isOn()
                ? mcp.answer(exchange, method, serverOf(exchange, listenAddr))
                : route(exchange, method);
            logResult(method, exchange.getRequestURI().getPath(), status, start);
        }

        private int route(HttpExchange exchange, String method) throws IOException {
            String rawPath = exchange.getRequestURI().getPath();
            try {
                List<String> segs = normalizeRequestPath(exchange.getRequestURI().getRawPath()); // rawPath is already decoded
                MatchResult match = root.match(segs);
                if (match.node() == null || (match.node().handlers.isEmpty() && match.node().implicitHandler == null)) {
                    return serveFilesystem(exchange, method, routeDir, segs, rawPath, timeoutSeconds, listenAddr);
                }

                Path handlerPath = handlerOf(match.node(), method);
                if (handlerPath == null) {
                    List<String> allowed = new ArrayList<>(match.node().handlers.keySet());
                    Collections.sort(allowed);
                    exchange.getResponseHeaders().set("Allow", String.join(", ", allowed));
                    return writeJson(exchange, method, 405, "{\"error\":\"method_not_allowed\",\"allow\":[" + quoteList(allowed) + "]}");
                }

                return handleHandler(exchange, method, handlerPath, match.params(), timeoutSeconds, listenAddr);
            } catch (IllegalArgumentException e) {
                return writeJson(exchange, method, 400, jsonObject(Map.of("error", "invalid_path", "path", rawPath)));
            }
        }
    }

    private static Path handlerOf(Node node, String method) {
        if (node == null) {
            return null;
        }
        Path handlerPath = node.handlers.get(method);
        if (handlerPath == null && method.equals("HEAD")) {
            handlerPath = node.handlers.get("GET");
        }
        return handlerPath == null ? node.implicitHandler : handlerPath;
    }

    private static int serveFilesystem(HttpExchange exchange, String method, Path routeDir, List<String> segs, String rawPath, int timeoutSeconds, String listenAddr) throws IOException {
        Path fallback = routeDir;
        for (String seg : segs) {
            if (seg.contains("/")) {
                return writeJson(exchange, method, 404, jsonObject(Map.of("error", "not_found", "path", rawPath)));
            }
            fallback = fallback.resolve(seg);
        }
        if (!Files.exists(fallback)) {
            return writeJson(exchange, method, 404, jsonObject(Map.of("error", "not_found", "path", rawPath)));
        }
        if (Files.isRegularFile(fallback)) {
            return serveFallbackFile(exchange, method, fallback, timeoutSeconds, listenAddr);
        }
        if (Files.isDirectory(fallback)) {
            DirectoryIndex preferred = findDirectoryIndex(fallback);
            if (preferred != null) {
                return serveFallbackFile(exchange, method, preferred.path, timeoutSeconds, listenAddr);
            }
            return serveDirListing(exchange, method, fallback, rawPath);
        }
        return writeJson(exchange, method, 404, jsonObject(Map.of("error", "not_found", "path", rawPath)));
    }

    private static int serveFallbackFile(HttpExchange exchange, String method, Path path, int timeoutSeconds, String listenAddr) throws IOException {
        if (isExecutable(path)) {
            return handleHandler(exchange, method, path, Map.of(), timeoutSeconds, listenAddr);
        }
        return serveStatic(exchange, method, path);
    }

    private record DirectoryIndex(String kind, Path path) {}

    private static DirectoryIndex findDirectoryIndex(Path dirPath) {
        for (String name : List.of("index.html", "index.htm")) {
            Path candidate = dirPath.resolve(name);
            if (Files.isRegularFile(candidate)) {
                return new DirectoryIndex("static", candidate);
            }
        }
        try (var stream = Files.list(dirPath)) {
            return stream
                .filter(Files::isRegularFile)
                .filter(path -> path.getFileName().toString().startsWith("index."))
                .sorted(Comparator.comparing(path -> path.getFileName().toString()))
                .filter(path -> {
                    try {
                        return isExecutable(path);
                    } catch (IOException e) {
                        return false;
                    }
                })
                .findFirst()
                .map(path -> new DirectoryIndex("exec", path))
                .orElse(null);
        } catch (IOException e) {
            return null;
        }
    }

    private static final String SINGLE_USER = "fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in.";

    private static int serveDirListing(HttpExchange exchange, String method, Path dirPath, String requestPath) throws IOException {
        List<Path> entries;
        try (var stream = Files.list(dirPath)) {
            entries = stream.sorted((a, b) -> a.getFileName().toString().compareTo(b.getFileName().toString())).toList();
        } catch (IOException e) {
            return writeJson(exchange, method, 500, jsonObject(Map.of("error", "dir_listing_failed", "message", e.getMessage())));
        }
        String title = "Index of " + requestPath;
        StringBuilder sb = new StringBuilder();
        sb.append("<!DOCTYPE html><html><head><title>").append(title)
          .append("</title></head><body><h1>").append(title).append("</h1><ul>");
        if (!requestPath.equals("/")) {
            sb.append("<li><a href=\"../\">../</a></li>");
        }
        for (Path entry : entries) {
            String name = entry.getFileName().toString();
            if (Files.isDirectory(entry)) {
                sb.append("<li><a href=\"").append(name).append("/\">").append(name).append("/</a></li>");
            } else {
                sb.append("<li><a href=\"").append(name).append("\">").append(name).append("</a></li>");
            }
        }
        sb.append("</ul><footer><p>").append(SINGLE_USER).append("</p></footer></body></html>");
        byte[] body = sb.toString().getBytes(StandardCharsets.UTF_8);
        Headers headers = exchange.getResponseHeaders();
        headers.set("Content-Type", "text/html; charset=utf-8");
        headers.set("Content-Length", Integer.toString(body.length));
        exchange.sendResponseHeaders(200, method.equals("HEAD") ? -1 : body.length);
        if (!method.equals("HEAD")) {
            try (OutputStream out = exchange.getResponseBody()) {
                out.write(body);
            }
        } else {
            exchange.close();
        }
        return 200;
    }

    private static int handleHandler(HttpExchange exchange, String method, Path handlerPath, Map<String, String> params, int timeoutSeconds, String listenAddr) throws IOException {
        try {
            if (!isExecutable(handlerPath)) {
                return serveStatic(exchange, method, handlerPath);
            }
        } catch (IOException e) {
            return writeJson(exchange, method, 500, jsonObject(Map.of("error", "handler_stat_failed", "message", e.getMessage())));
        }

        byte[] requestBody = readAllBytes(exchange.getRequestBody());
        ExchangeContext context = new ExchangeContext(method, exchange.getRequestURI(), exchange.getRequestHeaders(), exchange.getRemoteAddress(), serverOf(exchange, listenAddr));
        Map<String, String> env = buildEnv(context, params);
        ProcessBuilder builder = new ProcessBuilder(handlerPath.toString());
        builder.directory(handlerPath.getParent().toFile());
        builder.environment().clear();
        builder.environment().putAll(env);

        Process process;
        try {
            process = builder.start();
        } catch (IOException e) {
            return writeJson(exchange, method, 502, jsonObject(Map.of("error", "exec_failed", "message", e.getMessage())));
        }

        if (exchange instanceof CapturedExchange captured) {
            captured.call.running(process);
        }
        ExecutorService ioExecutor = Executors.newFixedThreadPool(3);
        Future<byte[]> stdoutFuture = ioExecutor.submit(readStream(process.getInputStream()));
        Future<byte[]> stderrFuture = ioExecutor.submit(readStream(process.getErrorStream()));
        ioExecutor.execute(() -> {
            try (OutputStream stdin = process.getOutputStream()) {
                stdin.write(requestBody);
            } catch (IOException ignored) {} // a handler may exit without reading its input
        });

        byte[] stdout;
        byte[] stderr;
        int exitCode;
        try {
            long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(timeoutSeconds);
            if (!process.waitFor(timeoutSeconds, TimeUnit.SECONDS)) {
                throw new TimeoutException();
            }
            exitCode = process.exitValue();
            // A child of the handler can hold its output open after it has ended.
            stdout = stdoutFuture.get(deadline - System.nanoTime(), TimeUnit.NANOSECONDS);
            stderr = stderrFuture.get(deadline - System.nanoTime(), TimeUnit.NANOSECONDS);
        } catch (TimeoutException e) {
            process.destroyForcibly();
            return writeJson(exchange, method, 504, "{\"error\":\"handler_timeout\",\"timeout_seconds\":" + timeoutSeconds + "}");
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            process.destroyForcibly();
            ioExecutor.shutdownNow();
            return writeJson(exchange, method, 500, jsonObject(Map.of("error", "exec_failed", "message", e.getMessage())));
        } catch (ExecutionException e) {
            process.destroyForcibly();
            ioExecutor.shutdownNow();
            Throwable cause = e.getCause() == null ? e : e.getCause();
            return writeJson(exchange, method, 500, jsonObject(Map.of("error", "exec_failed", "message", cause.getMessage() == null ? cause.toString() : cause.getMessage())));
        } finally {
            ioExecutor.shutdownNow();
        }

        if (stderr.length > 0) {
            System.err.printf("  [handler stderr] %s%n", new String(stderr, StandardCharsets.UTF_8).stripTrailing());
            System.err.flush();
        }

        byte[] body = stdout;
        if (body.length == 0 && exitCode != 0 && stderr.length > 0) {
            body = stderr;
        }
        int status = exitToStatus(exitCode);
        Headers responseHeaders = exchange.getResponseHeaders();
        responseHeaders.set("Content-Type", "application/json");
        responseHeaders.set("Content-Length", Integer.toString(body.length));
        sendResponse(exchange, method, status, body);
        return status;
    }

    private static int serveStatic(HttpExchange exchange, String method, Path handlerPath) throws IOException {
        byte[] data;
        try {
            data = Files.readAllBytes(handlerPath);
        } catch (IOException e) {
            return writeJson(exchange, method, 500, jsonObject(Map.of("error", "static_read_failed", "message", e.getMessage())));
        }
        String contentType = Files.probeContentType(handlerPath);
        if (contentType == null || contentType.isBlank()) {
            contentType = "application/octet-stream";
        }
        Headers headers = exchange.getResponseHeaders();
        headers.set("Content-Type", contentType);
        headers.set("Content-Length", Integer.toString(data.length));
        sendResponse(exchange, method, 200, data);
        return 200;
    }

    private static int writeJson(HttpExchange exchange, String method, int status, String payload) throws IOException {
        byte[] body = payload.getBytes(StandardCharsets.UTF_8);
        Headers headers = exchange.getResponseHeaders();
        headers.set("Content-Type", "application/json");
        headers.set("Content-Length", Integer.toString(body.length));
        sendResponse(exchange, method, status, body);
        return status;
    }

    private static void sendResponse(HttpExchange exchange, String method, int status, byte[] body) throws IOException {
        if (method.equals("HEAD")) {
            exchange.sendResponseHeaders(status, -1);
            exchange.close();
            return;
        }
        exchange.sendResponseHeaders(status, body.length);
        try (OutputStream out = exchange.getResponseBody()) {
            out.write(body);
        }
    }

    private static List<String> normalizeRequestPath(String path) {
        String collapsed = path.replaceAll("/+", "/");
        if (collapsed.isEmpty()) {
            collapsed = "/";
        }
        String trimmed = collapsed.equals("/") ? collapsed : collapsed.replaceAll("/$", "");
        List<String> segs = new ArrayList<>();
        for (String segment : trimmed.split("/")) {
            if (segment.isEmpty()) {
                continue;
            }
            String decoded = URLDecoder.decode(segment, StandardCharsets.UTF_8);
            if (decoded.indexOf('\0') >= 0 || List.of(decoded.split("[/\\\\]")).contains("..")) { // an encoded separator can hide a ".."
                throw new IllegalArgumentException("invalid path");
            }
            segs.add(decoded);
        }
        return segs;
    }

    private static Node buildTree(String routeDir) throws IOException {
        Path absDir = Paths.get(routeDir).toRealPath();
        Node root = new Node();
        Files.walkFileTree(absDir, EnumSet.of(FileVisitOption.FOLLOW_LINKS), Integer.MAX_VALUE, new FileVisitor<>() {
            @Override
            public FileVisitResult preVisitDirectory(Path dir, BasicFileAttributes attrs) {
                return FileVisitResult.CONTINUE;
            }

            @Override
            public FileVisitResult visitFile(Path file, BasicFileAttributes attrs) {
                String method = file.getFileName().toString().toUpperCase(Locale.ROOT);
                if (HTTP_METHODS.contains(method)) {
                    Path relative = absDir.relativize(file.getParent());
                    Node cur = root;
                    for (Path segPath : relative) {
                        String seg = segPath.toString();
                        if (seg.startsWith(":")) {
                            if (cur.param == null) {
                                cur.param = new Node();
                                cur.param.paramName = seg.substring(1);
                            }
                            cur = cur.param;
                        } else {
                            cur.literal.putIfAbsent(seg, new Node());
                            cur = cur.literal.get(seg);
                        }
                    }
                    cur.handlers.put(method, file);
                } else {
                    try {
                        if (isExecutable(file)) {
                            Path relative = absDir.relativize(file);
                            Node cur = root;
                            for (Path segPath : relative) {
                                String seg = segPath.toString();
                                if (seg.startsWith(":")) {
                                    if (cur.param == null) {
                                        cur.param = new Node();
                                        cur.param.paramName = seg.substring(1);
                                    }
                                    cur = cur.param;
                                } else {
                                    cur.literal.putIfAbsent(seg, new Node());
                                    cur = cur.literal.get(seg);
                                }
                            }
                            cur.implicitHandler = file;
                        }
                    } catch (IOException ignored) {}
                }
                return FileVisitResult.CONTINUE;
            }

            @Override
            public FileVisitResult visitFileFailed(Path file, IOException exc) {
                System.err.printf("warning: skipping unreadable file %s: %s%n", file, exc.getMessage());
                return FileVisitResult.CONTINUE;
            }

            @Override
            public FileVisitResult postVisitDirectory(Path dir, IOException exc) {
                return FileVisitResult.CONTINUE;
            }
        });
        return root;
    }

    private static void collectRoutes(Node node, String prefix, List<RouteItem> items) {
        String route = prefix.isEmpty() ? "/" : "/" + prefix;
        for (Map.Entry<String, Path> entry : node.handlers.entrySet()) {
            String tag;
            try {
                tag = isExecutable(entry.getValue()) ? "exec" : "static";
            } catch (IOException e) {
                tag = "unknown";
            }
            items.add(new RouteItem(route, entry.getKey(), entry.getValue(), tag));
        }
        if (node.implicitHandler != null) {
            String tag;
            try {
                tag = isExecutable(node.implicitHandler) ? "exec" : "static";
            } catch (IOException e) {
                tag = "unknown";
            }
            items.add(new RouteItem(route, "*", node.implicitHandler, tag));
        }
        for (String seg : node.literal.keySet()) {
            collectRoutes(node.literal.get(seg), joinPrefix(prefix, seg), items);
        }
        if (node.param != null) {
            collectRoutes(node.param, joinPrefix(prefix, ":" + node.param.paramName), items);
        }
    }

    private static String joinPrefix(String prefix, String seg) {
        return prefix.isEmpty() ? seg : prefix + "/" + seg;
    }

    private static List<RouteItem> sortedRoutes(Node root) {
        List<RouteItem> items = new ArrayList<>();
        collectRoutes(root, "", items);
        items.sort(Comparator.comparing(RouteItem::route).thenComparing(RouteItem::method));
        return items;
    }

    private static void printRoutes(Node root, String routeDir) {
        System.err.printf("routes from %s:%n", routeDir);
        for (RouteItem item : sortedRoutes(root)) {
            System.err.printf("  %-7s %-45s → %s [%s]%n", item.method(), item.route(), item.path(), item.tag());
        }
        System.err.flush();
    }

    private static Map<String, String> buildEnv(ExchangeContext context, Map<String, String> params) {
        Map<String, String> env = new HashMap<>(System.getenv());
        env.put("REQUEST_METHOD", context.method());
        env.put("REQUEST_URI", context.uri().toString());
        env.put("REQUEST_PATH", context.uri().getPath());
        env.put("QUERY_STRING", context.uri().getRawQuery() == null ? "" : context.uri().getRawQuery());
        env.put("CONTENT_TYPE", firstHeader(context.headers(), "Content-Type"));
        env.put("CONTENT_LENGTH", firstHeader(context.headers(), "Content-Length"));
        env.put("REMOTE_ADDR", context.remoteAddress() == null ? "" : context.remoteAddress().getAddress().getHostAddress() + ":" + context.remoteAddress().getPort());

        HostPort hostPort = splitHostPort(context.server());
        env.put("SERVER_NAME", hostPort.host());
        if (!hostPort.port().isEmpty() || context.server().isEmpty()) {
            env.put("SERVER_PORT", hostPort.port());
        }

        for (Map.Entry<String, String> entry : params.entrySet()) {
            env.put("PARAM_" + envKey(entry.getKey()), entry.getValue());
        }

        Set<String> seenQuery = new HashSet<>();
        String rawQuery = context.uri().getRawQuery();
        if (rawQuery != null && !rawQuery.isEmpty()) {
            for (String pair : rawQuery.split("&")) {
                String[] parts = pair.split("=", 2);
                String key = URLDecoder.decode(parts[0], StandardCharsets.UTF_8);
                if (seenQuery.contains(key)) {
                    continue;
                }
                seenQuery.add(key);
                String value = parts.length > 1 ? URLDecoder.decode(parts[1], StandardCharsets.UTF_8) : "";
                env.put("QUERY_" + envKey(key), value);
            }
        }

        Set<String> seenHeaders = new HashSet<>();
        for (Map.Entry<String, List<String>> entry : context.headers().entrySet()) {
            String lower = entry.getKey().toLowerCase(Locale.ROOT);
            if (seenHeaders.contains(lower) || CONTENT_HEADER.matcher(lower).matches()) { // these have variables of their own
                continue;
            }
            seenHeaders.add(lower);
            env.put("HTTP_" + entry.getKey().toUpperCase(Locale.ROOT).replace('-', '_'), entry.getValue().isEmpty() ? "" : entry.getValue().get(0));
        }
        return env;
    }

    /** What SERVER_NAME and SERVER_PORT come from. An MCP call has no Host header of its own. */
    private static String serverOf(HttpExchange exchange, String listenAddr) {
        String hostHeader = exchange instanceof CapturedExchange ? "" : firstHeader(exchange.getRequestHeaders(), "Host");
        return hostHeader.isEmpty() ? listenAddr : hostHeader;
    }

    private static HostPort splitHostPort(String value) {
        if (value == null || value.isEmpty()) {
            return new HostPort("", "");
        }
        if (value.startsWith("[") && value.contains("]")) {
            int end = value.indexOf(']');
            String host = value.substring(1, end);
            String rest = value.substring(end + 1);
            if (rest.startsWith(":")) {
                return new HostPort(host, rest.substring(1));
            }
            return new HostPort(host, "");
        }
        if (value.chars().filter(ch -> ch == ':').count() == 1) {
            int idx = value.lastIndexOf(':');
            return new HostPort(value.substring(0, idx), value.substring(idx + 1));
        }
        return new HostPort(value, "");
    }

    private static String envKey(String value) {
        return value.toUpperCase(Locale.ROOT).replace('-', '_');
    }

    private static int exitToStatus(int code) {
        if (code == 0) {
            return 200;
        }
        if (code == 1) {
            return 400;
        }
        return 500;
    }

    private static boolean isExecutable(Path path) throws IOException {
        try {
            Set<PosixFilePermission> perms = Files.getPosixFilePermissions(path);
            return perms.contains(PosixFilePermission.OWNER_EXECUTE)
                || perms.contains(PosixFilePermission.GROUP_EXECUTE)
                || perms.contains(PosixFilePermission.OTHERS_EXECUTE);
        } catch (UnsupportedOperationException e) {
            return Files.isExecutable(path);
        }
    }

    private static String envOr(String key, String fallback) {
        String value = System.getenv(key);
        return value == null || value.isEmpty() ? fallback : value;
    }

    private static int parseTimeout(String value) {
        try {
            int parsed = Integer.parseInt(value);
            return parsed > 0 ? parsed : 30;
        } catch (NumberFormatException e) {
            return 30;
        }
    }

    private static ListenAddress parseListenAddr(String addr) {
        if (addr.startsWith(":")) {
            return new ListenAddress("", Integer.parseInt(addr.substring(1)));
        }
        if (addr.startsWith("[") && addr.contains("]")) {
            HostPort hp = splitHostPort(addr);
            return new ListenAddress(hp.host(), Integer.parseInt(hp.port()));
        }
        if (addr.chars().filter(ch -> ch == ':').count() == 1) {
            int idx = addr.lastIndexOf(':');
            return new ListenAddress(addr.substring(0, idx), Integer.parseInt(addr.substring(idx + 1)));
        }
        return new ListenAddress(addr, 8080);
    }

    private static byte[] readAllBytes(InputStream in) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buffer = new byte[8192];
        int read;
        while ((read = in.read(buffer)) != -1) {
            out.write(buffer, 0, read);
        }
        return out.toByteArray();
    }

    private static Callable<byte[]> readStream(InputStream in) {
        return () -> {
            try (InputStream input = in) {
                return readAllBytes(input);
            }
        };
    }

    private static String firstHeader(Headers headers, String key) {
        String value = headers.getFirst(key);
        return value == null ? "" : value;
    }

    private static void logResult(String method, String path, int status, long startNanos) {
        double elapsed = Duration.ofNanos(System.nanoTime() - startNanos).toNanos() / 1_000_000_000.0;
        System.err.printf("%s %s → %d (%.6fs)%n", method, path, status, elapsed);
        System.err.flush();
    }

    private static String jsonObject(Map<?, ?> values) {
        StringBuilder sb = new StringBuilder();
        sb.append('{');
        boolean first = true;
        for (Map.Entry<?, ?> entry : values.entrySet()) {
            if (!first) {
                sb.append(',');
            }
            first = false;
            sb.append(quoteJson(entry.getKey().toString())).append(':').append(jsonValue(entry.getValue()));
        }
        sb.append('}');
        return sb.toString();
    }

    private static String jsonValue(Object value) {
        if (value == null) {
            return "null";
        }
        if (value instanceof String s) {
            return quoteJson(s);
        }
        if (value instanceof Number || value instanceof JsonNumber || value instanceof Boolean) {
            return value.toString();
        }
        if (value instanceof Map<?, ?> map) {
            return jsonObject(map);
        }
        if (value instanceof List<?> list) {
            List<String> parts = new ArrayList<>();
            for (Object item : list) {
                parts.add(jsonValue(item));
            }
            return "[" + String.join(",", parts) + "]";
        }
        return quoteJson(value.toString());
    }

    private static String quoteList(List<String> items) {
        List<String> quoted = new ArrayList<>();
        for (String item : items) {
            quoted.add(quoteJson(item));
        }
        return String.join(",", quoted);
    }

    private static String quoteJson(String value) {
        StringBuilder sb = new StringBuilder();
        sb.append('"');
        for (int i = 0; i < value.length(); i++) {
            char ch = value.charAt(i);
            switch (ch) {
                case '\\' -> sb.append("\\\\");
                case '"' -> sb.append("\\\"");
                case '\b' -> sb.append("\\b");
                case '\f' -> sb.append("\\f");
                case '\n' -> sb.append("\\n");
                case '\r' -> sb.append("\\r");
                case '\t' -> sb.append("\\t");
                default -> {
                    boolean paired = i + 1 < value.length() && Character.isSurrogatePair(ch, value.charAt(i + 1))
                        || i > 0 && Character.isSurrogatePair(value.charAt(i - 1), ch);
                    if (ch < 0x20 || (Character.isSurrogate(ch) && !paired)) {
                        sb.append(String.format("\\u%04x", (int) ch));
                    } else {
                        sb.append(ch);
                    }
                }
            }
        }
        sb.append('"');
        return sb.toString();
    }

    /**
     * Log in UTF-8 whatever the locale is. For the environment of handlers and for file names Java uses the
     * charset of the locale, which a program cannot change.
     */
    private static void useUtf8() {
        System.setErr(new PrintStream(new FileOutputStream(FileDescriptor.err), true, StandardCharsets.UTF_8));
        if (File.separatorChar == '/' && !"UTF-8".equalsIgnoreCase(System.getProperty("sun.jnu.encoding"))) {
            System.err.println("warning: this locale is not UTF-8, so handlers get ? for some characters; start with LC_ALL=C.UTF-8 to avoid it");
        }
    }

    /* Reading JSON. Objects are maps, arrays lists, and numbers keep their text. */

    private record JsonNumber(String text) {
        @Override
        public String toString() {
            return text;
        }
    }

    /** JSON, a definition file or arguments that do not fit; the message says why. */
    private static final class Invalid extends Exception {
        private Invalid(String message) {
            super(message);
        }
    }

    private static final class JsonParser {
        private static final Pattern NUMBER = Pattern.compile("-?(0|[1-9][0-9]*)(\\.[0-9]+)?([eE][+-]?[0-9]+)?");
        private static final int MAX_DEPTH = 1000;
        private final String text;
        private int at;
        private int depth;

        private JsonParser(String text) {
            this.text = text;
        }

        private static Object parse(String text) throws Invalid {
            JsonParser parser = new JsonParser(text);
            Object value = parser.value();
            if (parser.peek() != -1) {
                throw parser.unexpected();
            }
            return value;
        }

        /** The next character that is not white space, or -1 at the end. */
        private int peek() {
            while (at < text.length() && " \t\r\n".indexOf(text.charAt(at)) >= 0) {
                at++;
            }
            return at < text.length() ? text.charAt(at) : -1;
        }

        private boolean take(char expected) {
            if (peek() != expected) {
                return false;
            }
            at++;
            return true;
        }

        private void need(char expected) throws Invalid {
            if (!take(expected)) {
                throw unexpected();
            }
        }

        private Invalid unexpected() {
            long line = text.substring(0, at).chars().filter(ch -> ch == '\n').count() + 1;
            String found = at < text.length() ? "unexpected " + quoteJson(text.substring(at, text.offsetByCodePoints(at, 1))) : "it ends too early";
            return new Invalid("not valid JSON: " + found + " in line " + line);
        }

        private Object value() throws Invalid {
            int next = peek();
            if (next == '"') {
                return string();
            }
            if (next == '{' || next == '[') {
                if (++depth > MAX_DEPTH) {
                    throw new Invalid("JSON is nested too deeply");
                }
                Object value = next == '{' ? object() : array();
                depth--;
                return value;
            }
            for (String word : List.of("true", "false", "null")) {
                if (text.startsWith(word, at)) {
                    at += word.length();
                    return word.equals("null") ? null : (Object) word.equals("true");
                }
            }
            Matcher number = NUMBER.matcher(text).region(at, text.length());
            if (!number.lookingAt()) {
                throw unexpected();
            }
            at = number.end();
            return new JsonNumber(number.group());
        }

        private Map<String, Object> object() throws Invalid {
            Map<String, Object> values = new LinkedHashMap<>();
            need('{');
            if (take('}')) {
                return values;
            }
            do {
                if (peek() != '"') {
                    throw unexpected();
                }
                String key = string();
                need(':');
                values.put(key, value());
            } while (take(','));
            need('}');
            return values;
        }

        private List<Object> array() throws Invalid {
            List<Object> values = new ArrayList<>();
            need('[');
            if (take(']')) {
                return values;
            }
            do {
                values.add(value());
            } while (take(','));
            need(']');
            return values;
        }

        private String string() throws Invalid {
            StringBuilder sb = new StringBuilder();
            at++;
            while (at < text.length() && text.charAt(at) >= 0x20) {
                char ch = text.charAt(at);
                if (ch == '"') {
                    at++;
                    return sb.toString();
                }
                if (ch == '\\' && at + 1 < text.length()) {
                    int escape = "\"\\/bfnrtu".indexOf(text.charAt(++at));
                    if (escape < 0) {
                        throw unexpected();
                    }
                    if (escape < 8) {
                        sb.append("\"\\/\b\f\n\r\t".charAt(escape));
                    } else {
                        if (!text.substring(at + 1, Math.min(at + 5, text.length())).matches("[0-9a-fA-F]{4}")) {
                            throw unexpected();
                        }
                        sb.append((char) Integer.parseInt(text.substring(at + 1, at + 5), 16));
                        at += 4;
                    }
                } else {
                    sb.append(ch);
                }
                at++;
            }
            throw unexpected();
        }
    }

    /** The value as an object, or null when it is none. */
    @SuppressWarnings("unchecked")
    private static Map<String, Object> asObject(Object value) {
        return value instanceof Map ? (Map<String, Object>) value : null;
    }

    private static Map<String, Object> object(Object... pairs) {
        Map<String, Object> values = new LinkedHashMap<>();
        for (int i = 0; i < pairs.length; i += 2) {
            values.put((String) pairs[i], pairs[i + 1]);
        }
        return values;
    }

    /* MCP definition files (spec/MCP.md; its sections 2, 3 and 5) */

    private static final String DEFINITION = "mcp.json";
    private static final Pattern TOOL_NAME = Pattern.compile("[A-Za-z0-9_-]{1,64}");
    private static final Pattern HEADER_NAME = Pattern.compile("[A-Za-z0-9!#$%&'*+.^_`|~-]+");
    private static final Pattern HEADER_VALUE = Pattern.compile("[^\0\r\n]*");
    private static final Pattern CONTENT_HEADER = Pattern.compile("(?i)content-(type|length)");
    private static final List<String> BODY_METHODS = List.of("POST", "PUT", "PATCH");
    private static final List<String> CALL_METHODS = List.of("GET", "POST", "PUT", "PATCH", "DELETE");

    private static boolean isText(Object value) {
        return value instanceof String;
    }

    private static boolean isScalar(Object value) {
        return value instanceof String || value instanceof JsonNumber || value instanceof Boolean;
    }

    private static boolean isSchema(Object value) {
        return value instanceof Map || value instanceof Boolean;
    }

    private static boolean isObjectSchema(Object value) {
        Map<String, Object> schema = asObject(value);
        if (schema == null || !"object".equals(schema.get("type"))) {
            return false;
        }
        Map<String, Object> properties = asObject(schema.get("properties"));
        return (!schema.containsKey("properties") || (properties != null && properties.values().stream().allMatch(FSRouter::isSchema)))
            && (!schema.containsKey("required") || (schema.get("required") instanceof List<?> required && required.stream().allMatch(FSRouter::isText)));
    }

    private record FieldRule(String expected, Predicate<Object> fits) {}

    private static final FieldRule TEXT = new FieldRule("text", FSRouter::isText);
    private static final FieldRule OBJECT_SCHEMA = new FieldRule("a JSON Schema with \"type\": \"object\"", FSRouter::isObjectSchema);
    private static final FieldRule DEFAULT = new FieldRule("\"include\" or \"exclude\"", value -> "include".equals(value) || "exclude".equals(value));
    private static final Map<String, FieldRule> FILE_FIELDS = Map.of("tools", new FieldRule("an object", value -> value instanceof Map));
    private static final Map<String, FieldRule> ROOT_FIELDS = Map.of(
        "default", DEFAULT,
        "name", TEXT,
        "instructions", TEXT,
        "tools", FILE_FIELDS.get("tools"));
    private static final Map<String, FieldRule> ENTRY_FIELDS = Map.of(
        "name", new FieldRule("1 to 64 of A-Z a-z 0-9 _ -", value -> value instanceof String s && TOOL_NAME.matcher(s).matches()),
        "title", TEXT,
        "description", TEXT,
        "path", OBJECT_SCHEMA,
        "query", new FieldRule(OBJECT_SCHEMA.expected() + ", or false", value -> Boolean.FALSE.equals(value) || isObjectSchema(value)),
        "headers", OBJECT_SCHEMA,
        "body", new FieldRule("a JSON Schema, true or false", FSRouter::isSchema),
        "contentType", new FieldRule("a content type", value -> value instanceof String s && HEADER_VALUE.matcher(s).matches()),
        "method", new FieldRule("an HTTP method", value -> value instanceof String s && HTTP_METHODS.contains(s)),
        "annotations", new FieldRule("an object", value -> value instanceof Map));

    private static void checkFields(Map<String, Object> value, Map<String, FieldRule> fields, String where) throws Invalid {
        for (Map.Entry<String, Object> entry : value.entrySet()) {
            FieldRule field = fields.get(entry.getKey());
            if (field == null) {
                throw new Invalid(where + "unknown field " + quoteJson(entry.getKey()));
            }
            if (!field.fits().test(entry.getValue())) {
                throw new Invalid(where + quoteJson(entry.getKey()) + " must be " + field.expected());
            }
        }
    }

    private static boolean isMethodFile(String name) {
        return HTTP_METHODS.contains(name.toUpperCase(Locale.ROOT));
    }

    private static List<String> paramsOf(String route) {
        return Arrays.stream(route.split("/")).filter(seg -> seg.startsWith(":")).map(seg -> seg.substring(1)).distinct().toList();
    }

    /** Whether there is a definition file at this path. An executable one is a handler. */
    private static boolean isDefinition(Path path) throws IOException {
        return Files.isRegularFile(path) && !isExecutable(path);
    }

    /** What the definition file says, or why it is invalid (MCP.md section 5.1). */
    private static Map<String, Object> readDefinition(Path path, Path routeDir, List<RouteItem> routes) throws IOException, Invalid {
        String text;
        try {
            text = StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(Files.readAllBytes(path))).toString();
        } catch (CharacterCodingException e) {
            throw new Invalid("it is not UTF-8");
        }
        Map<String, Object> content = asObject(JsonParser.parse(text.startsWith("\ufeff") ? text.substring(1) : text));
        if (content == null) {
            throw new Invalid("it must hold one JSON object");
        }
        Path directory = path.getParent();
        boolean atRoot = directory.equals(routeDir);
        checkFields(content, atRoot ? ROOT_FIELDS : FILE_FIELDS, "");
        if (atRoot && !content.containsKey("default")) {
            throw new Invalid("\"default\" must be " + DEFAULT.expected());
        }
        Map<String, Path> files = new HashMap<>();
        try (var stream = Files.list(directory)) {
            stream.forEach(file -> files.put(file.getFileName().toString(), file));
        }
        for (Map.Entry<String, Object> tool : content.containsKey("tools") ? asObject(content.get("tools")).entrySet() : Set.<Map.Entry<String, Object>>of()) {
            String where = "tools: " + quoteJson(tool.getKey()) + ": ";
            Path handler = files.get(tool.getKey());
            if (handler == null) {
                throw new Invalid(where + "there is no such file here");
            }
            boolean methodFile = isMethodFile(tool.getKey());
            if (!Files.isRegularFile(handler) || !(methodFile || isExecutable(handler))) {
                throw new Invalid(where + "this is not a handler");
            }
            if (tool.getValue() instanceof Boolean) {
                continue;
            }
            Map<String, Object> entry = asObject(tool.getValue());
            if (entry == null) {
                throw new Invalid(where + "must be true, false or an object");
            }
            checkFields(entry, ENTRY_FIELDS, where);
            if (methodFile && entry.containsKey("method")) {
                throw new Invalid(where + "\"method\" is only for a handler of all methods");
            }
            // A handler added since startup has no route yet.
            String route = routes.stream().filter(item -> item.path().equals(handler)).map(RouteItem::route).findFirst()
                .orElse(routeDir.relativize(handler).toString());
            for (String name : propertiesOf(entry.get("path")).keySet()) {
                if (!paramsOf(route).contains(name)) {
                    throw new Invalid(where + "\"path\" has " + quoteJson(name) + ", which is no parameter of " + route);
                }
            }
            for (String name : propertiesOf(entry.get("headers")).keySet()) {
                if (CONTENT_HEADER.matcher(name).matches()) {
                    throw new Invalid(where + "\"headers\" cannot have " + name);
                }
            }
        }
        return content;
    }

    private static Map<String, Object> propertiesOf(Object schema) {
        Map<String, Object> properties = schema instanceof Map<?, ?> map ? asObject(map.get("properties")) : null;
        return properties == null ? Map.of() : properties;
    }

    private static boolean hasRequired(Object schema) {
        return schema instanceof Map<?, ?> map && map.get("required") instanceof List<?> required && !required.isEmpty();
    }

    /** MCP.md section 3. */
    private static String toolName(RouteItem item) {
        List<String> parts = new ArrayList<>();
        if (!item.method().equals("*")) {
            parts.add(item.method().toLowerCase(Locale.ROOT));
        }
        for (String seg : item.route().split("/")) {
            if (!seg.isEmpty()) {
                parts.add(seg.startsWith(":") ? "by_" + seg.substring(1) : seg);
            }
        }
        return String.join("_", parts).replaceAll("[^A-Za-z0-9_-]", "_");
    }

    /** `method` is null when the call chooses it. `definition` is what tools/list says. */
    private record Tool(String name, String label, String route, Path path, String method, String contentType, Map<String, Object> definition) {
        @SuppressWarnings("unchecked")
        private Map<String, Object> schema() {
            return (Map<String, Object>) definition.get("inputSchema");
        }
    }

    /** The tool for a route; `entry` has what its definition file says about it (MCP.md sections 3 and 4.1). */
    private static Tool toolOf(RouteItem item, Map<String, Object> entry) {
        boolean implicit = item.method().equals("*");
        String method = implicit ? (String) entry.get("method") : item.method();
        String label = item.method() + " " + item.route();
        Map<String, Object> properties = new LinkedHashMap<>();
        List<String> required = new ArrayList<>();
        List<String> params = paramsOf(item.route());
        if (!params.isEmpty()) {
            Map<String, Object> each = new LinkedHashMap<>();
            for (String name : params) {
                each.put(name, object("type", "string"));
            }
            each.putAll(propertiesOf(entry.get("path")));
            Map<String, Object> path = object("type", "object");
            if (entry.containsKey("path")) {
                path.putAll(asObject(entry.get("path")));
            }
            path.putAll(object("properties", each, "required", params, "additionalProperties", false));
            properties.put("path", path);
            required.add("path");
        }
        Object query = entry.getOrDefault("query", object("type", "object"));
        if (!Boolean.FALSE.equals(query)) {
            properties.put("query", query);
            if (hasRequired(query)) {
                required.add("query");
            }
        }
        if (entry.containsKey("headers")) {
            properties.put("headers", entry.get("headers"));
            if (hasRequired(entry.get("headers"))) {
                required.add("headers");
            }
        }
        Object body = entry.getOrDefault("body", method == null || BODY_METHODS.contains(method));
        if (body.equals(true)) {
            properties.put("body", object("description", "The request body. Text is sent as it is, and any other value as JSON."));
        } else if (!body.equals(false)) {
            properties.put("body", body);
            required.add("body");
        }
        if (method == null) {
            properties.put("method", object("type", "string", "enum", CALL_METHODS, "description", "Default: POST with a body, and GET without."));
        }
        Map<String, Object> schema = object("type", "object", "properties", properties);
        if (!required.isEmpty()) {
            schema.put("required", required);
        }
        schema.put("additionalProperties", false);

        String name = (String) entry.getOrDefault("name", toolName(item));
        Map<String, Object> definition = object("name", name);
        if (entry.containsKey("title")) {
            definition.put("title", entry.get("title"));
        }
        definition.put("description", entry.getOrDefault("description", implicit ? item.route() : label));
        definition.put("inputSchema", schema);
        if (entry.containsKey("annotations")) {
            definition.put("annotations", entry.get("annotations"));
        }
        return new Tool(name, label, item.route(), item.path(), method, (String) entry.get("contentType"), definition);
    }

    /* MCP calls (MCP.md section 4) */

    /** A call that can be cancelled, which kills its handler. */
    private static final class Call {
        private Process process;
        private boolean cancelled;

        private synchronized void running(Process process) {
            this.process = process;
            if (cancelled) {
                process.destroyForcibly();
            }
        }

        private synchronized void cancel() {
            cancelled = true;
            if (process != null) {
                process.destroyForcibly();
            }
        }

        private synchronized boolean isCancelled() {
            return cancelled;
        }
    }

    /** The equivalent request of a call, which keeps the response that HTTP would have sent. */
    private static final class CapturedExchange extends HttpExchange {
        private final String method;
        private final URI uri;
        private final Headers requestHeaders;
        private final InputStream requestBody;
        private final InetSocketAddress remoteAddress;
        private final Call call;
        private final Headers responseHeaders = new Headers();
        private final ByteArrayOutputStream responseBody = new ByteArrayOutputStream();
        private int status = -1;

        private CapturedExchange(String method, URI uri, Headers requestHeaders, byte[] requestBody, InetSocketAddress remoteAddress, Call call) {
            this.method = method;
            this.uri = uri;
            this.requestHeaders = requestHeaders;
            this.requestBody = new ByteArrayInputStream(requestBody);
            this.remoteAddress = remoteAddress;
            this.call = call;
        }

        @Override public Headers getRequestHeaders() { return requestHeaders; }
        @Override public Headers getResponseHeaders() { return responseHeaders; }
        @Override public URI getRequestURI() { return uri; }
        @Override public String getRequestMethod() { return method; }
        @Override public HttpContext getHttpContext() { return null; }
        @Override public void close() {}
        @Override public InputStream getRequestBody() { return requestBody; }
        @Override public OutputStream getResponseBody() { return responseBody; }
        @Override public void sendResponseHeaders(int status, long length) { this.status = status; }
        @Override public InetSocketAddress getRemoteAddress() { return remoteAddress; }
        @Override public int getResponseCode() { return status; }
        @Override public InetSocketAddress getLocalAddress() { return null; }
        @Override public String getProtocol() { return "HTTP/1.1"; }
        @Override public Object getAttribute(String name) { return null; }
        @Override public void setAttribute(String name, Object value) {}
        @Override public void setStreams(InputStream in, OutputStream out) {}
        @Override public HttpPrincipal getPrincipal() { return null; }
    }

    private static String percentEncode(Object value, String where) throws Invalid {
        ByteBuffer bytes;
        try {
            bytes = StandardCharsets.UTF_8.newEncoder().encode(CharBuffer.wrap(value.toString()));
        } catch (CharacterCodingException e) {
            throw new Invalid(where + " is not valid Unicode");
        }
        StringBuilder sb = new StringBuilder();
        while (bytes.hasRemaining()) {
            int ch = bytes.get() & 0xff;
            boolean unreserved = ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || "-_.~".indexOf(ch) >= 0;
            sb.append(unreserved ? String.valueOf((char) ch) : String.format("%%%02X", ch));
        }
        return sb.toString();
    }

    private static Map<String, Object> argumentGroup(Map<String, Object> given, String name) throws Invalid {
        Map<String, Object> group = given.containsKey(name) ? asObject(given.get(name)) : Map.of();
        if (group == null) {
            throw new Invalid(name + " must be an object");
        }
        return group;
    }

    /** The equivalent request (MCP.md section 4.2), unless the arguments do not fit (section 4.3). */
    private static CapturedExchange requestOf(Tool tool, Map<String, Object> given, InetSocketAddress remoteAddress, Call call) throws Invalid {
        Set<?> groups = asObject(tool.schema().get("properties")).keySet();
        for (String name : given.keySet()) {
            if (!groups.contains(name)) {
                throw new Invalid("unknown argument " + name + "; expected one of: " + groups);
            }
        }

        Map<String, Object> values = argumentGroup(given, "path");
        for (String name : values.keySet()) {
            if (!paramsOf(tool.route()).contains(name)) {
                throw new Invalid("unknown parameter path." + name);
            }
        }
        StringBuilder target = new StringBuilder();
        for (String seg : tool.route().split("/")) {
            if (seg.isEmpty()) {
                continue;
            }
            if (!seg.startsWith(":")) {
                target.append('/').append(percentEncode(seg, tool.route()));
                continue;
            }
            String where = "path." + seg.substring(1);
            Object value = values.get(seg.substring(1));
            if (!values.containsKey(seg.substring(1))) {
                throw new Invalid(where + " is required");
            }
            if (!isScalar(value)) {
                throw new Invalid(where + " must be text, a number or a boolean");
            }
            String encoded = percentEncode(value, where);
            try {
                if (encoded.isEmpty() || encoded.equals(".")) {
                    throw new IllegalArgumentException();
                }
                normalizeRequestPath(encoded);
            } catch (IllegalArgumentException e) {
                throw new Invalid(where + " is not a usable path segment");
            }
            target.append('/').append(encoded);
        }
        if (target.isEmpty()) {
            target.append('/');
        }
        if (tool.schema().get("required") instanceof List<?> required) {
            for (Object name : required) {
                if (!given.containsKey((String) name)) {
                    throw new Invalid(name + " is required");
                }
            }
        }

        char separator = '?';
        for (Map.Entry<String, Object> entry : argumentGroup(given, "query").entrySet()) {
            for (Object item : entry.getValue() instanceof List<?> list ? list : Collections.singletonList(entry.getValue())) {
                if (!isScalar(item)) {
                    throw new Invalid("query." + entry.getKey() + " must be text, a number, a boolean or an array of these");
                }
                target.append(separator).append(percentEncode(entry.getKey(), "query")).append('=').append(percentEncode(item, "query." + entry.getKey()));
                separator = '&';
            }
        }

        Headers headers = new Headers();
        for (Map.Entry<String, Object> entry : argumentGroup(given, "headers").entrySet()) {
            String name = entry.getKey();
            if (!HEADER_NAME.matcher(name).matches() || CONTENT_HEADER.matcher(name).matches()) {
                throw new Invalid("headers." + name + " is not allowed");
            }
            if (!isScalar(entry.getValue()) || !HEADER_VALUE.matcher(entry.getValue().toString()).matches()) {
                throw new Invalid("headers." + name + " must be one line of text, a number or a boolean");
            }
            headers.set(name, entry.getValue().toString());
        }

        boolean hasBody = given.containsKey("body");
        Object chosen = given.getOrDefault("method", hasBody ? "POST" : "GET");
        if (!(chosen instanceof String s && CALL_METHODS.contains(s))) {
            throw new Invalid("method must be one of " + String.join(", ", CALL_METHODS));
        }
        byte[] body = new byte[0];
        if (hasBody) {
            boolean text = given.get("body") instanceof String;
            body = (text ? (String) given.get("body") : jsonValue(given.get("body"))).getBytes(StandardCharsets.UTF_8);
            String derived = text ? "text/plain; charset=utf-8" : "application/json";
            headers.set("Content-Type", tool.contentType() == null ? derived : tool.contentType());
            headers.set("Content-Length", Integer.toString(body.length));
        }
        String method = tool.method() == null ? (String) chosen : tool.method();
        return new CapturedExchange(method, URI.create(target.toString()), headers, body, remoteAddress, call);
    }

    private static Map<String, Object> textContent(String text) {
        return object("type", "text", "text", text);
    }

    /** MCP.md section 4.4. */
    private static Map<String, Object> contentOf(CapturedExchange exchange) {
        byte[] body = exchange.responseBody.toByteArray();
        try {
            return textContent(StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(body)).toString());
        } catch (CharacterCodingException e) {
            String data = Base64.getEncoder().encodeToString(body);
            String type = firstHeader(exchange.responseHeaders, "Content-Type").split(";")[0].trim();
            if (type.startsWith("image/") || type.startsWith("audio/")) {
                return object("type", type.substring(0, 5), "data", data, "mimeType", type);
            }
            // Handler output is labelled JSON whatever it is, and JSON would have been text.
            String mimeType = type.equals("application/json") ? "application/octet-stream" : type;
            return object("type", "resource", "resource", object("uri", "fsrouter:" + exchange.uri.getRawPath(), "mimeType", mimeType, "blob", data));
        }
    }

    /* MCP messages (MCP.md section 6) */

    private static final String MCP_VERSION = "1.0.0";
    private static final String REVISION = "2026-07-28";
    private static final List<String> EARLIER = Arrays.asList("2025-11-25", "2025-06-18"); // unlike List.of, these can be asked about null
    private static final List<String> REVISIONS = Arrays.asList(REVISION, EARLIER.get(0), EARLIER.get(1));
    private static final String META = "io.modelcontextprotocol/";

    /** An error to answer with: `code` is JSON-RPC's, `status` HTTP's. */
    private static final class RpcError extends Exception {
        private final int code;
        private final int status;
        private final Map<String, Object> data;

        private RpcError(int code, String message, int status, Map<String, Object> data) {
            super(message);
            this.code = code;
            this.status = status;
            this.data = data;
        }

        private RpcError(int code, String message, int status) {
            this(code, message, status, null);
        }

        /** `message` is null when it could not be read. */
        private String reply(Map<String, Object> message) {
            Map<String, Object> error = object("code", code, "message", getMessage());
            if (data != null) {
                error.put("data", data);
            }
            Map<String, Object> reply = object("jsonrpc", "2.0");
            if (message != null) {
                reply.put("id", message.get("id"));
            }
            reply.put("error", error);
            return jsonObject(reply);
        }
    }

    private static String replyTo(Map<String, Object> message, Map<String, Object> result) {
        return jsonObject(object("jsonrpc", "2.0", "id", message.get("id"), "result", result));
    }

    private static Map<String, Object> parseMessage(String text) throws RpcError {
        Map<String, Object> message;
        try {
            message = asObject(JsonParser.parse(text));
        } catch (Invalid e) {
            throw new RpcError(-32700, "Parse error", 400);
        }
        boolean fits = message != null
            && "2.0".equals(message.get("jsonrpc"))
            && message.get("method") instanceof String
            && (!message.containsKey("id") || message.get("id") instanceof String || message.get("id") instanceof JsonNumber id && id.text().matches("-?[0-9]+"))
            && (!message.containsKey("params") || message.get("params") instanceof Map);
        if (!fits) {
            throw new RpcError(-32600, "Invalid request: expected one JSON-RPC request or notification", 400);
        }
        return message;
    }

    private static Map<String, Object> paramsOf(Map<String, Object> message) {
        return message.containsKey("params") ? asObject(message.get("params")) : Map.of();
    }

    private static Map<String, Object> metaOf(Map<String, Object> message) {
        Map<String, Object> meta = asObject(paramsOf(message).get("_meta"));
        return meta == null ? Map.of() : meta;
    }

    private static RpcError unsupportedVersion(Object version) {
        return new RpcError(-32022, "Unsupported protocol version", 400, object("supported", REVISIONS, "requested", version));
    }

    /** The metadata that revision 2026-07-28 wants in each request. */
    private static void checkMeta(Map<String, Object> message) throws RpcError {
        Map<String, Object> meta = metaOf(message);
        if (!meta.containsKey(META + "protocolVersion")) {
            throw new RpcError(-32602, "Missing _meta " + META + "protocolVersion. Supported: " + String.join(", ", REVISIONS), 400);
        }
        if (!REVISIONS.contains(meta.get(META + "protocolVersion"))) {
            throw unsupportedVersion(meta.get(META + "protocolVersion"));
        }
        if (!(meta.get(META + "clientCapabilities") instanceof Map)) {
            throw new RpcError(-32602, "Missing _meta " + META + "clientCapabilities", 400);
        }
    }

    private static void checkHeader(Headers headers, String name, boolean hasValue, Object value) throws RpcError {
        String header = headers.getFirst(name);
        if (header == null) {
            throw new RpcError(-32020, "Header mismatch: " + name + " is missing", 400);
        }
        String meant = header;
        if (header.startsWith("=?base64?") && header.endsWith("?=") && header.length() > 10) {
            try {
                meant = new String(Base64.getDecoder().decode(header.substring(9, header.length() - 2)), StandardCharsets.UTF_8);
            } catch (IllegalArgumentException ignored) {} // then it is compared as it is
        }
        if (hasValue && !meant.equals(value)) {
            throw new RpcError(-32020, "Header mismatch: " + name + " '" + header + "' does not match the body", 400);
        }
    }

    /** The headers that revision 2026-07-28 wants to match the message. */
    private static void checkHeaders(Map<String, Object> message, Headers headers) throws RpcError {
        Map<String, Object> meta = metaOf(message);
        checkHeader(headers, "MCP-Protocol-Version", meta.containsKey(META + "protocolVersion"), meta.get(META + "protocolVersion"));
        checkHeader(headers, "Mcp-Method", true, message.get("method"));
        if ("tools/call".equals(message.get("method"))) {
            checkHeader(headers, "Mcp-Name", paramsOf(message).containsKey("name"), paramsOf(message).get("name"));
        }
    }

    /** Whether a page at this `Origin` is on this computer. */
    private static boolean originAllowed(String origin) {
        if (origin == null) {
            return true;
        }
        try {
            String host = new URI(origin).getHost();
            return host != null && host.toLowerCase(Locale.ROOT).matches("localhost|\\[::1]|127\\.[0-9]+\\.[0-9]+\\.[0-9]+");
        } catch (URISyntaxException e) {
            return false;
        }
    }

    /** Whether MCP answers this request when it is on (MCP.md section 7.1). */
    private static boolean isEndpoint(String method, URI uri, Headers headers) {
        try {
            return normalizeRequestPath(uri.getRawPath()).equals(List.of(DEFINITION))
                && (method.equals("POST") || method.equals("DELETE")
                    || method.equals("GET") && String.join(",", headers.getOrDefault("Accept", List.of())).toLowerCase(Locale.ROOT).contains("text/event-stream"));
        } catch (IllegalArgumentException e) {
            return false;
        }
    }

    /** `root` is null when MCP is off or `rootProblem` says what is wrong with the root file. */
    private record Loaded(Map<String, Object> root, String rootProblem, List<Tool> tools, List<String> invalid) {}

    private static final class Mcp {
        private final Node root;
        private final int timeoutSeconds;
        private final Path routeDir;
        private Set<String> logged = Set.of();

        private Mcp(Node root, int timeoutSeconds, Path routeDir) {
            this.root = root;
            this.timeoutSeconds = timeoutSeconds;
            this.routeDir = routeDir;
        }

        private boolean isOn() throws IOException {
            return isDefinition(routeDir.resolve(DEFINITION));
        }

        /** Logs the tools, or returns false when a definition file is invalid (MCP.md section 5.2). */
        private boolean start() {
            Loaded loaded = load();
            for (Tool tool : loaded.invalid().isEmpty() ? loaded.tools() : List.<Tool>of()) {
                System.err.println("MCP  " + tool.name() + "  →  " + tool.label());
            }
            return loaded.invalid().isEmpty();
        }

        /** The tools as the definition files describe them now (MCP.md section 5.3). Logs each problem when it appears. */
        private synchronized Loaded load() {
            List<String> invalid = new ArrayList<>();
            List<RouteItem> routes = sortedRoutes(root);
            Map<Path, Map<String, Object>> files = new HashMap<>(); // null: no file, or an invalid one
            Map<Path, String> problems = new HashMap<>();
            List<Path> directories = new ArrayList<>(List.of(routeDir));
            routes.forEach(item -> directories.add(item.path().getParent()));
            for (Path directory : directories) {
                if (files.containsKey(directory) || (directory != routeDir && files.get(routeDir) == null && problems.isEmpty())) {
                    continue; // read already, or MCP is off
                }
                Path path = directory.resolve(DEFINITION);
                files.put(directory, null);
                try {
                    if (isDefinition(path)) {
                        files.put(directory, readDefinition(path, routeDir, routes));
                    }
                } catch (IOException | RuntimeException e) {
                    problems.put(directory, path + ": it cannot be read (" + e + ")");
                } catch (Invalid e) {
                    problems.put(directory, path + ": " + e.getMessage());
                }
                if (problems.containsKey(directory)) {
                    invalid.add(problems.get(directory));
                }
            }

            Map<String, Object> settings = files.get(routeDir);
            Map<String, List<Tool>> named = new LinkedHashMap<>();
            for (RouteItem item : settings == null ? List.<RouteItem>of() : routes) {
                Path directory = item.path().getParent();
                if (problems.containsKey(directory)) {
                    continue;
                }
                Map<String, Object> written = files.get(directory) == null ? null : asObject(files.get(directory).get("tools"));
                boolean derived = settings.get("default").equals("include") && !item.method().equals("HEAD") && !item.method().equals("OPTIONS");
                Object entry = written == null ? derived : written.getOrDefault(item.path().getFileName().toString(), derived);
                if (!entry.equals(false)) {
                    Tool tool = toolOf(item, entry instanceof Map ? asObject(entry) : Map.of());
                    named.computeIfAbsent(tool.name(), name -> new ArrayList<>()).add(tool);
                }
            }
            List<String> messages = new ArrayList<>(invalid);
            List<Tool> tools = new ArrayList<>();
            named.forEach((name, same) -> {
                if (same.size() == 1 && TOOL_NAME.matcher(name).matches()) {
                    tools.add(same.get(0));
                    return;
                }
                String why = same.size() > 1 ? "is not unique" : "is too long";
                messages.add("tool name " + name + " " + why + ", so MCP leaves out: " + String.join(", ", same.stream().map(Tool::label).toList()));
            });
            for (String message : messages) {
                if (!logged.contains(message)) {
                    System.err.println("mcp: " + message);
                }
            }
            logged = new HashSet<>(messages);
            return new Loaded(settings, problems.get(routeDir), tools, invalid);
        }

        /** Runs the tool's handler as its equivalent request would. `server` is where the message arrived. */
        private Map<String, Object> callTool(Tool tool, Map<String, Object> given, InetSocketAddress remoteAddress, String server, Call call) {
            CapturedExchange exchange;
            try {
                exchange = requestOf(tool, given, remoteAddress, call);
            } catch (Invalid e) {
                String report = jsonObject(object("error", "invalid_arguments", "message", e.getMessage()));
                return object("content", List.of(textContent(report)), "isError", true);
            }
            long start = System.nanoTime();
            String method = exchange.method;
            String path = exchange.uri.getPath();
            try {
                Node node = root.match(normalizeRequestPath(exchange.uri.getRawPath())).node();
                if (!tool.path().equals(handlerOf(node, method))) {
                    // A literal segment can win over the tool's parameter; then this is another handler's URL.
                    writeJson(exchange, method, 404, jsonObject(object("error", "not_found", "path", path)));
                } else {
                    new RouterHandler(root, timeoutSeconds, server, routeDir, this).route(exchange, method);
                }
            } catch (IOException | RuntimeException e) {
                System.err.println("error: " + method + " " + path + ": " + e);
                exchange.status = 500;
                exchange.responseBody.reset();
                exchange.responseBody.writeBytes("{\"error\":\"internal_error\"}".getBytes(StandardCharsets.UTF_8));
            }
            logResult("mcp: " + method, path, exchange.status, start);
            return object(
                "content", List.of(contentOf(exchange)),
                "isError", exchange.status >= 400,
                "_meta", object("fsrouter/status", exchange.status));
        }

        /** The result for one request. `earlier` is for a client that opened with `initialize`. */
        private Map<String, Object> resultOf(Map<String, Object> message, boolean earlier, InetSocketAddress remoteAddress, String server, Call call) throws RpcError {
            Loaded loaded = load();
            Map<String, Object> settings = loaded.root() == null ? Map.of() : loaded.root();
            Map<String, Object> serverInfo = object("name", settings.getOrDefault("name", "fsrouter"), "version", MCP_VERSION);
            String notes = (String) settings.getOrDefault("instructions", "");
            String instructions = notes.isEmpty() ? SINGLE_USER : SINGLE_USER + "\n\n" + notes;
            Map<String, Object> capabilities = object("tools", object());
            Map<String, Object> params = paramsOf(message);
            Map<String, Object> result = object("resultType", "complete");
            Map<String, Object> meta = object();
            switch ((String) message.get("method")) {
                case "server/discover" -> {
                    result.putAll(object("supportedVersions", REVISIONS, "capabilities", capabilities, "instructions", instructions));
                    result.putAll(object("ttlMs", 0, "cacheScope", "private"));
                }
                case "tools/list" -> {
                    needRoot(loaded);
                    result.putAll(object("tools", loaded.tools().stream().map(Tool::definition).toList(), "ttlMs", 0, "cacheScope", "private"));
                }
                case "tools/call" -> {
                    needRoot(loaded);
                    if (!(params.get("name") instanceof String name)) {
                        throw new RpcError(-32602, "Invalid params: name must be text", 200);
                    }
                    Map<String, Object> given = params.containsKey("arguments") ? asObject(params.get("arguments")) : Map.of();
                    if (given == null) {
                        throw new RpcError(-32602, "Invalid params: arguments must be an object", 200);
                    }
                    Tool tool = loaded.tools().stream().filter(each -> each.name().equals(name)).findFirst()
                        .orElseThrow(() -> new RpcError(-32602, "Unknown tool: " + name, 200));
                    Map<String, Object> called = callTool(tool, given, remoteAddress, server, call);
                    result.putAll(called);
                    if (called.containsKey("_meta")) {
                        meta.putAll(asObject(called.get("_meta")));
                    }
                }
                case "initialize", "ping" -> {
                    if (!earlier) {
                        throw unknownMethod(message, earlier);
                    }
                    if (message.get("method").equals("ping")) {
                        return object();
                    }
                    Object version = EARLIER.contains(params.get("protocolVersion")) ? params.get("protocolVersion") : EARLIER.get(0);
                    return object("protocolVersion", version, "capabilities", capabilities, "serverInfo", serverInfo, "instructions", instructions);
                }
                default -> throw unknownMethod(message, earlier);
            }
            meta.put(META + "serverInfo", serverInfo);
            result.put("_meta", meta);
            return result;
        }

        private static RpcError unknownMethod(Map<String, Object> message, boolean earlier) {
            return new RpcError(-32601, "Method not found: " + message.get("method"), earlier ? 200 : 404);
        }

        private void needRoot(Loaded loaded) throws RpcError {
            if (loaded.root() == null) {
                String problem = loaded.rootProblem() == null ? "there is no " + routeDir.resolve(DEFINITION) : loaded.rootProblem();
                throw new RpcError(-32603, problem, 200);
            }
        }

        /** One message over HTTP (MCP.md section 7.1). */
        private int answer(HttpExchange exchange, String httpMethod, String server) throws IOException {
            if (!httpMethod.equals("POST")) {
                exchange.getResponseHeaders().set("Allow", "GET, POST");
                return writeJson(exchange, httpMethod, 405, "{\"error\":\"method_not_allowed\",\"allow\":[\"GET\",\"POST\"]}");
            }
            Headers headers = exchange.getRequestHeaders();
            Map<String, Object> message = null;
            String reply;
            int status = 200;
            try {
                if (!originAllowed(headers.getFirst("Origin"))) {
                    throw new RpcError(-32600, "Origin is not on this computer", 403);
                }
                message = parseMessage(new String(readAllBytes(exchange.getRequestBody()), StandardCharsets.UTF_8));
                if (!message.containsKey("id")) {
                    exchange.sendResponseHeaders(202, -1);
                    exchange.close();
                    return 202;
                }
                String version = headers.getFirst("MCP-Protocol-Version");
                boolean modern = metaOf(message).containsKey(META + "protocolVersion");
                boolean earlier = !modern && ("initialize".equals(message.get("method")) || EARLIER.contains(version));
                if (!earlier) {
                    if (!modern && version != null && !REVISIONS.contains(version)) {
                        throw unsupportedVersion(version);
                    }
                    checkHeaders(message, headers);
                    checkMeta(message);
                }
                reply = replyTo(message, resultOf(message, earlier, exchange.getRemoteAddress(), server, new Call()));
            } catch (RpcError e) {
                reply = e.reply(message);
                status = e.status;
            } catch (RuntimeException e) {
                reply = internalError(e).reply(message);
            }
            return writeJson(exchange, httpMethod, status, reply);
        }

        private static RpcError internalError(RuntimeException e) {
            System.err.println("error: mcp: " + e);
            return new RpcError(-32603, "Internal error", 200);
        }
    }

    /* MCP over stdio (MCP.md section 7.2) */

    private static final long SHUTDOWN_NANOS = TimeUnit.SECONDS.toNanos(5);

    /** Speaks MCP on stdin and stdout until the input ends or a signal arrives. */
    private static void serveStdio(Mcp mcp) throws IOException {
        OutputStream out = new FileOutputStream(FileDescriptor.out);
        System.setOut(System.err);
        Set<Call> calls = ConcurrentHashMap.newKeySet();
        Map<Object, Call> byId = new ConcurrentHashMap<>();
        AtomicBoolean closing = new AtomicBoolean();
        // The end of the input exits too, so every way to end is here.
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            closing.set(true);
            System.err.println("shutting down...");
            long deadline = System.nanoTime() + SHUTDOWN_NANOS;
            try {
                while (!calls.isEmpty() && System.nanoTime() < deadline) {
                    Thread.sleep(10);
                }
            } catch (InterruptedException ignored) {}
            calls.forEach(Call::cancel);
            Runtime.getRuntime().halt(0);
        }));

        ExecutorService executor = Executors.newCachedThreadPool();
        InputStream in = new BufferedInputStream(System.in);
        boolean opened = false;
        for (String line = readLine(in); line != null; line = readLine(in)) {
            if (line.isBlank() || closing.get()) {
                continue;
            }
            Map<String, Object> message = null;
            try {
                message = parseMessage(line);
                if (!message.containsKey("id")) {
                    Object id = paramsOf(message).get("requestId");
                    Call call = id != null && message.get("method").equals("notifications/cancelled") ? byId.remove(id) : null;
                    if (call != null) {
                        call.cancel();
                        calls.remove(call);
                    }
                    continue;
                }
                opened |= message.get("method").equals("initialize");
                boolean earlier = opened && !metaOf(message).containsKey(META + "protocolVersion");
                if (!earlier) {
                    checkMeta(message);
                }
                Map<String, Object> request = message;
                Call call = new Call();
                calls.add(call);
                byId.put(message.get("id"), call);
                executor.execute(() -> {
                    String reply;
                    try {
                        reply = replyTo(request, mcp.resultOf(request, earlier, null, "", call));
                    } catch (RpcError e) {
                        reply = e.reply(request);
                    } catch (RuntimeException e) {
                        reply = Mcp.internalError(e).reply(request);
                    }
                    if (!call.isCancelled()) {
                        writeLine(out, reply);
                    }
                    byId.remove(request.get("id"), call);
                    calls.remove(call);
                });
            } catch (RpcError e) {
                writeLine(out, e.reply(message));
            }
        }
        System.exit(0);
    }

    /** The next line, or null at the end. Only a line feed ends one. */
    private static String readLine(InputStream in) throws IOException {
        ByteArrayOutputStream line = new ByteArrayOutputStream();
        int ch;
        while ((ch = in.read()) != -1 && ch != '\n') {
            line.write(ch);
        }
        return ch == -1 && line.size() == 0 ? null : line.toString(StandardCharsets.UTF_8);
    }

    private static void writeLine(OutputStream out, String message) {
        byte[] line = (message + "\n").getBytes(StandardCharsets.UTF_8);
        synchronized (out) {
            try {
                out.write(line);
            } catch (IOException ignored) {} // the client may leave before it has read everything
        }
    }
}
