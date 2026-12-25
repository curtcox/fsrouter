import com.sun.net.httpserver.Headers
import com.sun.net.httpserver.HttpContext
import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpHandler
import com.sun.net.httpserver.HttpPrincipal
import com.sun.net.httpserver.HttpServer
import groovy.json.JsonOutput
import groovy.transform.CompileStatic
import groovy.transform.Field

import java.net.InetSocketAddress
import java.net.URI
import java.net.URISyntaxException
import java.net.URLDecoder
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.StandardCharsets
import java.nio.file.FileVisitResult
import java.nio.file.FileVisitor
import java.nio.file.FileVisitOption
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.Paths
import java.nio.file.attribute.BasicFileAttributes
import java.nio.file.attribute.PosixFilePermission
import java.time.Duration
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutionException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.regex.Matcher
import java.util.regex.Pattern

@Field final Set<String> HTTP_METHODS = ["GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"] as Set<String>

class Node {
    final Map<String, Node> literal = new TreeMap<>()
    Node param
    String paramName = ""
    final Map<String, Path> handlers = new TreeMap<>()
    Path implicitHandler = null

    Map match(List<String> segs) {
        Map<String, String> params = new LinkedHashMap<>()
        Node cur = this
        for (String seg : segs) {
            Node next = cur.literal.get(seg)
            if (next != null) {
                cur = next
                continue
            }
            if (cur.param != null) {
                params.put(cur.param.paramName, seg)
                cur = cur.param
                continue
            }
            return [node: null, params: null]
        }
        [node: cur, params: params]
    }
}

class RouteItem {
    String route
    String method
    Path path
    String tag
}

class HostPort {
    String host
    String port
}

class ListenAddress {
    String host
    int port
}

class ExchangeContext {
    String method
    URI uri
    Headers headers
    InetSocketAddress remoteAddress
    String server
}

String envOr(String key, String fallback) {
    String value = System.getenv(key)
    value == null || value.isEmpty() ? fallback : value
}

int parseTimeout(String value) {
    try {
        int parsed = Integer.parseInt(value)
        parsed > 0 ? parsed : 30
    } catch (NumberFormatException ignored) {
        30
    }
}

List<String> normalizeRequestPath(String path) {
    String collapsed = path.replaceAll('/+', '/')
    if (collapsed.isEmpty()) {
        collapsed = '/'
    }
    String trimmed = collapsed == '/' ? collapsed : collapsed.replaceAll('/$', '')
    List<String> segs = []
    for (String segment : trimmed.split('/')) {
        if (segment.isEmpty()) {
            continue
        }
        String decoded = URLDecoder.decode(segment, StandardCharsets.UTF_8)
        if (decoded.contains('\0') || decoded.split('[/\\\\]').contains('..')) { // an encoded separator can hide a ".."
            throw new IllegalArgumentException('invalid path')
        }
        segs << decoded
    }
    segs
}

Node buildTree(String routeDir, Set<String> methods) {
    Path absDir = Paths.get(routeDir).toRealPath()
    Node root = new Node()
    Files.walkFileTree(absDir, EnumSet.of(FileVisitOption.FOLLOW_LINKS), Integer.MAX_VALUE, new FileVisitor<Path>() {
        @Override
        FileVisitResult preVisitDirectory(Path dir, BasicFileAttributes attrs) {
            FileVisitResult.CONTINUE
        }

        @Override
        FileVisitResult visitFile(Path file, BasicFileAttributes attrs) {
            String method = file.fileName.toString().toUpperCase(Locale.ROOT)
            if (methods.contains(method)) {
                Path relative = absDir.relativize(file.parent)
                Node cur = root
                for (Path segPath : relative) {
                    String seg = segPath.toString()
                    if (seg.startsWith(':')) {
                        if (cur.param == null) {
                            cur.param = new Node(paramName: seg.substring(1))
                        }
                        cur = cur.param
                    } else {
                        if (!cur.literal.containsKey(seg)) {
                            cur.literal.put(seg, new Node())
                        }
                        cur = cur.literal.get(seg)
                    }
                }
                cur.handlers.put(method, file)
            } else {
                try {
                    if (isExecutable(file)) {
                        Path relative = absDir.relativize(file)
                        Node cur = root
                        for (Path segPath : relative) {
                            String seg = segPath.toString()
                            if (seg.startsWith(':')) {
                                if (cur.param == null) {
                                    cur.param = new Node(paramName: seg.substring(1))
                                }
                                cur = cur.param
                            } else {
                                if (!cur.literal.containsKey(seg)) {
                                    cur.literal.put(seg, new Node())
                                }
                                cur = cur.literal.get(seg)
                            }
                        }
                        cur.implicitHandler = file
                    }
                } catch (IOException ignored) {}
            }
            FileVisitResult.CONTINUE
        }

        @Override
        FileVisitResult visitFileFailed(Path file, IOException exc) {
            System.err.printf('warning: skipping unreadable file %s: %s%n', file, exc.message)
            FileVisitResult.CONTINUE
        }

        @Override
        FileVisitResult postVisitDirectory(Path dir, IOException exc) {
            FileVisitResult.CONTINUE
        }
    })
    root
}

boolean isExecutable(Path path) {
    try {
        Set<PosixFilePermission> perms = Files.getPosixFilePermissions(path)
        perms.contains(PosixFilePermission.OWNER_EXECUTE) || perms.contains(PosixFilePermission.GROUP_EXECUTE) || perms.contains(PosixFilePermission.OTHERS_EXECUTE)
    } catch (UnsupportedOperationException ignored) {
        Files.isExecutable(path)
    }
}

String joinPrefix(String prefix, String seg) {
    prefix.isEmpty() ? seg : prefix + '/' + seg
}

void collectRoutes(Node node, String prefix, List<RouteItem> items) {
    String route = prefix.isEmpty() ? '/' : '/' + prefix
    node.handlers.each { String method, Path path ->
        String tag
        try {
            tag = isExecutable(path) ? 'exec' : 'static'
        } catch (IOException ignored) {
            tag = 'unknown'
        }
        items << new RouteItem(route: route, method: method, path: path, tag: tag)
    }
    if (node.implicitHandler != null) {
        items << new RouteItem(route: route, method: '*', path: node.implicitHandler, tag: 'exec')
    }
    node.literal.keySet().sort().each { String seg ->
        collectRoutes(node.literal.get(seg), joinPrefix(prefix, seg), items)
    }
    if (node.param != null) {
        collectRoutes(node.param, joinPrefix(prefix, ':' + node.param.paramName), items)
    }
}

List<RouteItem> sortedRoutes(Node root) {
    List<RouteItem> items = []
    collectRoutes(root, '', items)
    items.sort { a, b ->
        int routeCmp = a.route <=> b.route
        routeCmp != 0 ? routeCmp : (a.method <=> b.method)
    }
}

void printRoutes(Node root, String routeDir) {
    System.err.printf('routes from %s:%n', routeDir)
    sortedRoutes(root).each { item ->
        System.err.printf('  %-7s %-45s → %s [%s]%n', item.method, item.route, item.path, item.tag)
    }
    System.err.flush()
}

HostPort splitHostPort(String value) {
    if (value == null || value.isEmpty()) {
        return new HostPort(host: '', port: '')
    }
    if (value.startsWith('[') && value.contains(']')) {
        int end = value.indexOf(']')
        String host = value.substring(1, end)
        String rest = value.substring(end + 1)
        if (rest.startsWith(':')) {
            return new HostPort(host: host, port: rest.substring(1))
        }
        return new HostPort(host: host, port: '')
    }
    if (value.count(':') == 1) {
        int idx = value.lastIndexOf(':')
        return new HostPort(host: value.substring(0, idx), port: value.substring(idx + 1))
    }
    new HostPort(host: value, port: '')
}

String envKey(String value) {
    value.toUpperCase(Locale.ROOT).replace('-', '_')
}

String firstHeader(Headers headers, String key) {
    String value = headers.getFirst(key)
    value == null ? '' : value
}

/** What SERVER_NAME and SERVER_PORT come from. An MCP call has no Host header of its own. */
String serverOf(HttpExchange exchange, String listenAddr) {
    String hostHeader = exchange instanceof CapturedExchange ? '' : firstHeader(exchange.requestHeaders, 'Host')
    hostHeader.isEmpty() ? listenAddr : hostHeader
}

/** The request variables, which are added to the server's own environment. */
Map<String, String> buildEnv(ExchangeContext context, Map<String, String> params) {
    Map<String, String> env = new LinkedHashMap<>()
    env.put('REQUEST_METHOD', context.method)
    env.put('REQUEST_URI', context.uri.toString())
    env.put('REQUEST_PATH', context.uri.path)
    env.put('QUERY_STRING', context.uri.rawQuery == null ? '' : context.uri.rawQuery)
    env.put('CONTENT_TYPE', firstHeader(context.headers, 'Content-Type'))
    env.put('CONTENT_LENGTH', firstHeader(context.headers, 'Content-Length'))
    env.put('REMOTE_ADDR', context.remoteAddress == null ? '' : context.remoteAddress.address.hostAddress + ':' + context.remoteAddress.port)

    HostPort hostPort = splitHostPort(context.server)
    env.put('SERVER_NAME', hostPort.host)
    if (!hostPort.port.isEmpty() || context.server.isEmpty()) {
        env.put('SERVER_PORT', hostPort.port)
    }

    params.each { String key, String value ->
        env.put('PARAM_' + envKey(key), value)
    }

    Set<String> seenQuery = new HashSet<>()
    String rawQuery = context.uri.rawQuery
    if (rawQuery != null && !rawQuery.isEmpty()) {
        rawQuery.split('&').each { String pair ->
            String[] parts = pair.split('=', 2)
            String key = URLDecoder.decode(parts[0], StandardCharsets.UTF_8)
            if (!seenQuery.contains(key)) {
                seenQuery.add(key)
                String value = parts.length > 1 ? URLDecoder.decode(parts[1], StandardCharsets.UTF_8) : ''
                env.put('QUERY_' + envKey(key), value)
            }
        }
    }

    Set<String> seenHeaders = new HashSet<>()
    context.headers.entrySet().each { Map.Entry<String, List<String>> entry ->
        String lower = entry.key.toLowerCase(Locale.ROOT)
        if (!seenHeaders.contains(lower) && !CONTENT_HEADER.matcher(lower).matches()) { // these have variables of their own
            seenHeaders.add(lower)
            env.put('HTTP_' + entry.key.toUpperCase(Locale.ROOT).replace('-', '_'), entry.value.isEmpty() ? '' : entry.value.get(0))
        }
    }
    env
}

int exitToStatus(int code) {
    if (code == 0) {
        return 200
    }
    if (code == 1) {
        return 400
    }
    500
}

byte[] readAllBytes(InputStream input) {
    ByteArrayOutputStream out = new ByteArrayOutputStream()
    byte[] buffer = new byte[8192]
    int read
    while ((read = input.read(buffer)) != -1) {
        out.write(buffer, 0, read)
    }
    out.toByteArray()
}

Callable<byte[]> readStream(InputStream input) {
    return { ->
        input.withCloseable { InputStream stream ->
            readAllBytes(stream)
        }
    } as Callable<byte[]>
}

void sendResponse(HttpExchange exchange, String method, int status, byte[] body) {
    if (method == 'HEAD') {
        exchange.sendResponseHeaders(status, -1)
        exchange.close()
        return
    }
    exchange.sendResponseHeaders(status, body.length)
    exchange.responseBody.withCloseable { OutputStream out ->
        out.write(body)
    }
}

int writeJson(HttpExchange exchange, String method, int status, Map payload) {
    byte[] body = JsonOutput.toJson(payload).getBytes(StandardCharsets.UTF_8)
    Headers headers = exchange.responseHeaders
    headers.set('Content-Type', 'application/json')
    headers.set('Content-Length', Integer.toString(body.length))
    sendResponse(exchange, method, status, body)
    status
}

int writeExecResponse(HttpExchange exchange, String method, byte[] body, int exitCode) {
    int status = exitToStatus(exitCode)
    Headers responseHeaders = exchange.responseHeaders
    responseHeaders.set('Content-Type', 'application/json')
    responseHeaders.set('Content-Length', Integer.toString(body.length))
    sendResponse(exchange, method, status, body)
    status
}

int serveFilesystem(HttpExchange exchange, String method, Path routeDir, List<String> segs, String rawPath, int timeoutSeconds, String listenAddr) {
    Path fallback = routeDir
    for (String seg : segs) {
        if (seg.contains('/')) {
            return writeJson(exchange, method, 404, [error: 'not_found', path: rawPath])
        }
        fallback = fallback.resolve(seg)
    }
    if (!Files.exists(fallback)) {
        return writeJson(exchange, method, 404, [error: 'not_found', path: rawPath])
    }
    if (Files.isRegularFile(fallback)) {
        return serveFallbackFile(exchange, method, fallback, timeoutSeconds, listenAddr)
    }
    if (Files.isDirectory(fallback)) {
        Map preferred = findDirectoryIndex(fallback)
        if (preferred != null) {
            return serveFallbackFile(exchange, method, preferred.path as Path, timeoutSeconds, listenAddr)
        }
        return serveDirListing(exchange, method, fallback, rawPath)
    }
    return writeJson(exchange, method, 404, [error: 'not_found', path: rawPath])
}

int serveFallbackFile(HttpExchange exchange, String method, Path path, int timeoutSeconds, String listenAddr) {
    try {
        if (isExecutable(path)) {
            return executePlainFile(exchange, method, path, timeoutSeconds, listenAddr)
        }
    } catch (IOException err) {
        return writeJson(exchange, method, 500, [error: 'handler_stat_failed', message: err.message])
    }
    return serveStatic(exchange, method, path)
}

Map findDirectoryIndex(Path dirPath) {
    for (String name : ['index.html', 'index.htm']) {
        Path candidate = dirPath.resolve(name)
        if (Files.isRegularFile(candidate)) {
            return [kind: 'static', path: candidate]
        }
    }
    try {
        return Files.list(dirPath)
            .filter { Files.isRegularFile(it) }
            .filter { it.fileName.toString().startsWith('index.') }
            .sorted { a, b -> a.fileName.toString() <=> b.fileName.toString() }
            .filter {
                try {
                    isExecutable(it)
                } catch (IOException ignored) {
                    false
                }
            }
            .findFirst()
            .map { [kind: 'exec', path: it] }
            .orElse(null)
    } catch (IOException ignored) {
        return null
    }
}

String singleUser() {
    'fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in.'
}

int serveDirListing(HttpExchange exchange, String method, Path dirPath, String requestPath) {
    List<Path> entries
    try {
        entries = Files.list(dirPath).sorted { a, b -> a.fileName.toString() <=> b.fileName.toString() }.toList()
    } catch (IOException err) {
        return writeJson(exchange, method, 500, [error: 'dir_listing_failed', message: err.message])
    }
    String title = 'Index of ' + requestPath
    StringBuilder sb = new StringBuilder()
    sb.append('<!DOCTYPE html><html><head><title>').append(title)
      .append('</title></head><body><h1>').append(title).append('</h1><ul>')
    if (requestPath != '/') {
        sb.append('<li><a href="../">../</a></li>')
    }
    for (Path entry : entries) {
        String name = entry.fileName.toString()
        if (Files.isDirectory(entry)) {
            sb.append('<li><a href="').append(name).append('/">').append(name).append('/</a></li>')
        } else {
            sb.append('<li><a href="').append(name).append('">').append(name).append('</a></li>')
        }
    }
    sb.append('</ul><footer><p>').append(singleUser()).append('</p></footer></body></html>')
    byte[] body = sb.toString().getBytes(StandardCharsets.UTF_8)
    Headers headers = exchange.responseHeaders
    headers.set('Content-Type', 'text/html; charset=utf-8')
    headers.set('Content-Length', Integer.toString(body.length))
    if (method == 'HEAD') {
        exchange.sendResponseHeaders(200, -1)
        exchange.close()
    } else {
        exchange.sendResponseHeaders(200, body.length)
        exchange.responseBody.withCloseable { OutputStream out -> out.write(body) }
    }
    return 200
}

int serveStatic(HttpExchange exchange, String method, Path handlerPath) {
    try {
        byte[] data = Files.readAllBytes(handlerPath)
        String contentType = Files.probeContentType(handlerPath)
        if (contentType == null || contentType.isBlank()) {
            contentType = 'application/octet-stream'
        }
        Headers headers = exchange.responseHeaders
        headers.set('Content-Type', contentType)
        headers.set('Content-Length', Integer.toString(data.length))
        sendResponse(exchange, method, 200, data)
        return 200
    } catch (IOException err) {
        return writeJson(exchange, method, 500, [error: 'static_read_failed', message: err.message])
    }
}

int handleHandler(HttpExchange exchange, String method, Path handlerPath, Map<String, String> params, int timeoutSeconds, String listenAddr) {
    try {
        if (!isExecutable(handlerPath)) {
            return serveStatic(exchange, method, handlerPath)
        }
    } catch (IOException err) {
        return writeJson(exchange, method, 500, [error: 'handler_stat_failed', message: err.message])
    }

    byte[] requestBody = readAllBytes(exchange.requestBody)
    Map<String, String> env = buildEnv(new ExchangeContext(method: method, uri: exchange.requestURI, headers: exchange.requestHeaders, remoteAddress: exchange.remoteAddress, server: serverOf(exchange, listenAddr)), params)

    Process process
    try {
        ProcessBuilder builder = new ProcessBuilder(handlerPath.toString())
        builder.directory(handlerPath.parent.toFile())
        builder.environment().putAll(env)
        process = builder.start()
    } catch (IOException err) {
        return writeJson(exchange, method, 502, [error: 'exec_failed', message: err.message])
    }

    if (exchange instanceof CapturedExchange) {
        exchange.call.running(process)
    }
    ExecutorService ioExecutor = Executors.newFixedThreadPool(3)
    // The casts choose submit(Callable); submit(Runnable) would give null instead of the output.
    Future<byte[]> stdoutFuture = ioExecutor.submit((Callable<byte[]>) readStream(process.inputStream))
    Future<byte[]> stderrFuture = ioExecutor.submit((Callable<byte[]>) readStream(process.errorStream))
    ioExecutor.execute {
        try {
            process.outputStream.withCloseable { OutputStream stdin -> stdin.write(requestBody) }
        } catch (IOException ignored) {} // a handler may exit without reading its input
    }

    byte[] stdout
    byte[] stderr
    int exitCode
    try {
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(timeoutSeconds)
        if (!process.waitFor(timeoutSeconds, TimeUnit.SECONDS)) {
            throw new TimeoutException()
        }
        exitCode = process.exitValue()
        // A child of the handler can hold its output open after it has ended.
        stdout = stdoutFuture.get(deadline - System.nanoTime(), TimeUnit.NANOSECONDS)
        stderr = stderrFuture.get(deadline - System.nanoTime(), TimeUnit.NANOSECONDS)
    } catch (TimeoutException ignored) {
        process.destroyForcibly()
        return writeJson(exchange, method, 504, [error: 'handler_timeout', timeout_seconds: timeoutSeconds])
    } catch (InterruptedException err) {
        Thread.currentThread().interrupt()
        process.destroyForcibly()
        ioExecutor.shutdownNow()
        return writeJson(exchange, method, 500, [error: 'exec_failed', message: err.message])
    } catch (ExecutionException err) {
        process.destroyForcibly()
        ioExecutor.shutdownNow()
        Throwable cause = err.cause == null ? err : err.cause
        return writeJson(exchange, method, 500, [error: 'exec_failed', message: cause.message == null ? cause.toString() : cause.message])
    } finally {
        ioExecutor.shutdownNow()
    }

    if (stderr.length > 0) {
        System.err.printf('  [handler stderr] %s%n', new String(stderr, StandardCharsets.UTF_8).replaceFirst(/[\r\n]+$/, ''))
        System.err.flush()
    }

    byte[] body = stdout
    if (body.length == 0 && exitCode != 0 && stderr.length > 0) {
        body = stderr
    }
    writeExecResponse(exchange, method, body, exitCode)
}

int executePlainFile(HttpExchange exchange, String method, Path handlerPath, int timeoutSeconds, String listenAddr) {
    return handleHandler(exchange, method, handlerPath, [:], timeoutSeconds, listenAddr)
}

void logResult(String method, String path, int status, long startNanos) {
    double elapsed = Duration.ofNanos(System.nanoTime() - startNanos).toNanos() / 1_000_000_000.0d
    System.err.printf('%s %s → %d (%.6fs)%n', method, path, status, elapsed)
    System.err.flush()
}

class RouterHandler implements HttpHandler {
    Node root
    int timeoutSeconds
    String listenAddr
    Path routeDir
    Mcp mcp
    def support

    @Override
    void handle(HttpExchange exchange) throws IOException {
        long start = System.nanoTime()
        String method = exchange.requestMethod.toUpperCase(Locale.ROOT)
        int status = support.isEndpoint(method, exchange.requestURI, exchange.requestHeaders) && support.mcpIsOn(mcp)
            ? support.answerMcp(mcp, exchange, method, support.serverOf(exchange, listenAddr))
            : route(exchange, method)
        support.logResult(method, exchange.requestURI.path, status, start)
    }

    int route(HttpExchange exchange, String method) throws IOException {
        String rawPath = exchange.requestURI.path
        try {
            List<String> segs = support.normalizeRequestPath(exchange.requestURI.rawPath) // rawPath is already decoded
            Map match = root.match(segs)
            Node node = (Node) match.node
            Map<String, String> params = (Map<String, String>) (match.params ?: [:])
            if (node == null || (node.handlers.isEmpty() && node.implicitHandler == null)) {
                return support.serveFilesystem(exchange, method, routeDir, segs, rawPath, timeoutSeconds, listenAddr)
            }

            Path handlerPath = support.handlerOf(node, method)
            if (handlerPath == null) {
                List<String> allowed = node.handlers.keySet().toList().sort()
                exchange.responseHeaders.set('Allow', allowed.join(', '))
                return support.writeJson(exchange, method, 405, [error: 'method_not_allowed', allow: allowed])
            }
            return support.handleHandler(exchange, method, handlerPath, params, timeoutSeconds, listenAddr)
        } catch (IllegalArgumentException ignored) {
            return support.writeJson(exchange, method, 400, [error: 'invalid_path', path: rawPath])
        }
    }
}

Path handlerOf(Node node, String method) {
    if (node == null) {
        return null
    }
    Path handlerPath = node.handlers.get(method)
    if (handlerPath == null && method == 'HEAD') {
        handlerPath = node.handlers.get('GET')
    }
    handlerPath == null ? node.implicitHandler : handlerPath
}

ListenAddress parseListenAddr(String addr) {
    if (addr.startsWith(':')) {
        return new ListenAddress(host: '', port: Integer.parseInt(addr.substring(1)))
    }
    if (addr.startsWith('[') && addr.contains(']')) {
        HostPort hp = splitHostPort(addr)
        return new ListenAddress(host: hp.host, port: Integer.parseInt(hp.port))
    }
    if (addr.count(':') == 1) {
        int idx = addr.lastIndexOf(':')
        return new ListenAddress(host: addr.substring(0, idx), port: Integer.parseInt(addr.substring(idx + 1)))
    }
    new ListenAddress(host: addr, port: 8080)
}

/**
 * Log in UTF-8 whatever the locale is. For the environment of handlers and for file names Java uses the
 * charset of the locale, which a program cannot change.
 */
void useUtf8() {
    System.setErr(new PrintStream(new FileOutputStream(FileDescriptor.err), true, StandardCharsets.UTF_8))
    if (File.separatorChar == ('/' as char) && !'UTF-8'.equalsIgnoreCase(System.getProperty('sun.jnu.encoding'))) {
        System.err.println('warning: this locale is not UTF-8, so handlers get ? for some characters; start with LC_ALL=C.UTF-8 to avoid it')
    }
}

/** JSON, a definition file or arguments that do not fit; the message says why. */
class Invalid extends Exception {
    Invalid(String message) {
        super(message)
    }
}

/** Strict, unlike JsonSlurper, which accepts text after the end and changes large numbers. */
@CompileStatic
class JsonParser {
    private static final Pattern NUMBER = ~/-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?/
    private static final int MAX_DEPTH = 1000
    private final String text
    private int at = 0
    private int depth = 0

    private JsonParser(String text) {
        this.text = text
    }

    static Object parse(String text) {
        JsonParser parser = new JsonParser(text)
        Object value = parser.value()
        if (parser.peek() != -1) {
            throw parser.unexpected()
        }
        value
    }

    /** The next character that is not white space, or -1 at the end. */
    private int peek() {
        while (at < text.length() && ' \t\r\n'.indexOf((int) text.charAt(at)) >= 0) {
            at++
        }
        at < text.length() ? (int) text.charAt(at) : -1
    }

    private boolean take(String expected) {
        if (peek() != (int) expected.charAt(0)) {
            return false
        }
        at++
        true
    }

    private void need(String expected) {
        if (!take(expected)) {
            throw unexpected()
        }
    }

    private Invalid unexpected() {
        String found = at < text.length() ? 'unexpected ' + JsonOutput.toJson(text.substring(at, text.offsetByCodePoints(at, 1))) : 'it ends too early'
        new Invalid('not valid JSON: ' + found + ' in line ' + (text.substring(0, at).count('\n') + 1))
    }

    private Object value() {
        int next = peek()
        if (next == (int) ('"' as char)) {
            return string()
        }
        if (next == (int) ('{' as char) || next == (int) ('[' as char)) {
            if (++depth > MAX_DEPTH) {
                throw new Invalid('JSON is nested too deeply')
            }
            Object value = next == (int) ('{' as char) ? (Object) object() : (Object) array()
            depth--
            return value
        }
        for (String word : ['true', 'false', 'null']) {
            if (text.startsWith(word, at)) {
                at += word.length()
                return word == 'null' ? null : (Object) (word == 'true')
            }
        }
        Matcher number = NUMBER.matcher(text).region(at, text.length())
        if (!number.lookingAt()) {
            throw unexpected()
        }
        at = number.end()
        try {
            boolean whole = number.group(2) == null && number.group(3) == null
            return whole ? (Object) new BigInteger(number.group()) : (Object) new BigDecimal(number.group())
        } catch (NumberFormatException ignored) {
            throw new Invalid('not valid JSON: ' + number.group() + ' is out of range')
        }
    }

    private Map<String, Object> object() {
        Map<String, Object> values = new LinkedHashMap<>()
        need('{')
        if (take('}')) {
            return values
        }
        while (true) {
            if (peek() != (int) ('"' as char)) {
                throw unexpected()
            }
            String key = string()
            need(':')
            values.put(key, value())
            if (!take(',')) {
                need('}')
                return values
            }
        }
    }

    private List<Object> array() {
        List<Object> values = new ArrayList<>()
        need('[')
        if (take(']')) {
            return values
        }
        while (true) {
            values.add(value())
            if (!take(',')) {
                need(']')
                return values
            }
        }
    }

    private String string() {
        StringBuilder sb = new StringBuilder()
        at++
        while (at < text.length() && (int) text.charAt(at) >= 0x20) {
            char ch = text.charAt(at)
            if (ch == ('"' as char)) {
                at++
                return sb.toString()
            }
            if (ch == ('\\' as char) && at + 1 < text.length()) {
                int escape = '"\\/bfnrtu'.indexOf((int) text.charAt(++at))
                if (escape < 0) {
                    throw unexpected()
                }
                if (escape < 8) {
                    sb.append('"\\/\b\f\n\r\t'.charAt(escape))
                } else {
                    String code = text.substring(at + 1, Math.min(at + 5, text.length()))
                    if (!code.matches('[0-9a-fA-F]{4}')) {
                        throw unexpected()
                    }
                    sb.append((char) Integer.parseInt(code, 16))
                    at += 4
                }
            } else {
                sb.append(ch)
            }
            at++
        }
        throw unexpected()
    }
}

/* MCP definition files (spec/MCP.md; its sections 2, 3 and 5) */

@Field final String DEFINITION = 'mcp.json'
@Field final Pattern TOOL_NAME = ~/[A-Za-z0-9_-]{1,64}/
@Field final Pattern HEADER_NAME = ~/[A-Za-z0-9!#$%&'*+.^_`|~-]+/
@Field final Pattern HEADER_VALUE = ~/[^\x00\r\n]*/
@Field final Pattern CONTENT_HEADER = ~/(?i)content-(type|length)/
@Field final List<String> BODY_METHODS = ['POST', 'PUT', 'PATCH']
@Field final List<String> CALL_METHODS = ['GET', 'POST', 'PUT', 'PATCH', 'DELETE']

// For each field, what it must be and whether a value is that.
@Field final List TEXT = ['text', { it instanceof String }]
@Field final List OBJECT_SCHEMA = ['a JSON Schema with "type": "object"', { isObjectSchema(it) }]
@Field final Map FILE_FIELDS = [tools: ['an object', { it instanceof Map }]]
@Field final Map ROOT_FIELDS = [
    default: ['"include" or "exclude"', { it in ['include', 'exclude'] }],
    name: TEXT,
    instructions: TEXT,
    *: FILE_FIELDS,
]
@Field final Map ENTRY_FIELDS = [
    name: ['1 to 64 of A-Z a-z 0-9 _ -', { it instanceof String && TOOL_NAME.matcher(it).matches() }],
    title: TEXT,
    description: TEXT,
    path: OBJECT_SCHEMA,
    query: [OBJECT_SCHEMA[0] + ', or false', { it == false || isObjectSchema(it) }],
    headers: OBJECT_SCHEMA,
    body: ['a JSON Schema, true or false', { isSchema(it) }],
    contentType: ['a content type', { it instanceof String && HEADER_VALUE.matcher(it).matches() }],
    method: ['an HTTP method', { it in HTTP_METHODS }],
    annotations: ['an object', { it instanceof Map }],
]

boolean isScalar(Object value) {
    value instanceof String || value instanceof Number || value instanceof Boolean
}

boolean isSchema(Object value) {
    value instanceof Map || value instanceof Boolean
}

boolean isObjectSchema(Object value) {
    if (!(value instanceof Map) || value.get('type') != 'object') {
        return false
    }
    Object properties = value.get('properties')
    Object required = value.get('required')
    (!value.containsKey('properties') || (properties instanceof Map && properties.values().every { isSchema(it) })) &&
        (!value.containsKey('required') || (required instanceof List && required.every { it instanceof String }))
}

void checkFields(Map value, Map fields, String where) {
    value.each { String name, Object content ->
        List field = fields.get(name)
        if (field == null) {
            throw new Invalid(where + 'unknown field "' + name + '"')
        }
        if (!field[1].call(content)) {
            throw new Invalid(where + '"' + name + '" must be ' + field[0])
        }
    }
}

boolean isMethodFile(String name) {
    HTTP_METHODS.contains(name.toUpperCase(Locale.ROOT))
}

List<String> paramsOfRoute(String route) {
    route.split('/').findAll { it.startsWith(':') }.collect { it.substring(1) }.unique()
}

/** Whether there is a definition file at this path. An executable one is a handler. */
boolean isDefinition(Path path) {
    Files.isRegularFile(path) && !isExecutable(path)
}

/** What the definition file says, or why it is invalid (MCP.md section 5.1). */
Map readDefinition(Path path, Path routeDir, List<RouteItem> routes) {
    String text
    try {
        text = StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(Files.readAllBytes(path))).toString()
    } catch (CharacterCodingException ignored) {
        throw new Invalid('it is not UTF-8')
    }
    Object content = JsonParser.parse(text.startsWith('\ufeff') ? text.substring(1) : text)
    if (!(content instanceof Map)) {
        throw new Invalid('it must hold one JSON object')
    }
    Path directory = path.parent
    boolean atRoot = directory == routeDir
    checkFields(content, atRoot ? ROOT_FIELDS : FILE_FIELDS, '')
    if (atRoot && !content.containsKey('default')) {
        throw new Invalid('"default" must be ' + ROOT_FIELDS.default[0])
    }
    Map<String, Path> files = [:]
    Files.list(directory).withCloseable { stream ->
        stream.forEach { Path file -> files.put(file.fileName.toString(), file) }
    }
    (content.get('tools') ?: [:]).each { String key, Object entry ->
        String where = 'tools: "' + key + '": '
        Path handler = files.get(key)
        if (handler == null) {
            throw new Invalid(where + 'there is no such file here')
        }
        if (!Files.isRegularFile(handler) || !(isMethodFile(key) || isExecutable(handler))) {
            throw new Invalid(where + 'this is not a handler')
        }
        if (entry instanceof Boolean) {
            return
        }
        if (!(entry instanceof Map)) {
            throw new Invalid(where + 'must be true, false or an object')
        }
        checkFields(entry, ENTRY_FIELDS, where)
        if (isMethodFile(key) && entry.containsKey('method')) {
            throw new Invalid(where + '"method" is only for a handler of all methods')
        }
        // A handler added since startup has no route yet.
        String route = routes.find { it.path == handler }?.route ?: routeDir.relativize(handler).toString()
        propertiesOf(entry.get('path')).keySet().each { String name ->
            if (!(name in paramsOfRoute(route))) {
                throw new Invalid(where + '"path" has "' + name + '", which is no parameter of ' + route)
            }
        }
        propertiesOf(entry.get('headers')).keySet().each { String name ->
            if (CONTENT_HEADER.matcher(name).matches()) {
                throw new Invalid(where + '"headers" cannot have ' + name)
            }
        }
    }
    content
}

Map propertiesOf(Map schema) {
    (Map) (schema?.get('properties') ?: [:])
}

/** MCP.md section 3. */
String toolName(RouteItem item) {
    List<String> parts = item.method == '*' ? [] : [item.method.toLowerCase(Locale.ROOT)]
    item.route.split('/').findAll { !it.isEmpty() }.each { String seg ->
        parts << (seg.startsWith(':') ? 'by_' + seg.substring(1) : seg)
    }
    parts.join('_').replaceAll('[^A-Za-z0-9_-]', '_')
}

class Tool {
    String name
    String label
    String route
    Path path
    String method // null when the call chooses it
    String contentType
    Map definition // what tools/list says
}

/** The tool for a route; `entry` has what its definition file says about it (MCP.md sections 3 and 4.1). */
Tool toolOf(RouteItem item, Map entry) {
    boolean implicit = item.method == '*'
    String method = implicit ? entry.get('method') : item.method
    String label = item.method + ' ' + item.route
    Map properties = [:]
    List<String> required = []
    List<String> params = paramsOfRoute(item.route)
    if (params) {
        Map each = params.collectEntries { [(it): [type: 'string']] }
        each.putAll(propertiesOf(entry.get('path')))
        Map path = [type: 'object']
        path.putAll(entry.get('path') ?: [:])
        path.putAll([properties: each, required: params, additionalProperties: false])
        properties.put('path', path)
        required << 'path'
    }
    Map group = [query: entry.getOrDefault('query', [type: 'object']), headers: entry.getOrDefault('headers', false)]
    group.each { String name, Object schema ->
        if (schema != false) {
            properties.put(name, schema)
            if (schema.get('required')) {
                required << name
            }
        }
    }
    Object body = entry.getOrDefault('body', method == null || method in BODY_METHODS)
    if (body instanceof Map) {
        properties.put('body', body)
        required << 'body'
    } else if (body) {
        properties.put('body', [description: 'The request body. Text is sent as it is, and any other value as JSON.'])
    }
    if (method == null) {
        properties.put('method', [type: 'string', enum: CALL_METHODS, description: 'Default: POST with a body, and GET without.'])
    }
    Map schema = [type: 'object', properties: properties]
    if (required) {
        schema.put('required', required)
    }
    schema.put('additionalProperties', false)

    Map definition = [name: entry.getOrDefault('name', toolName(item))]
    if (entry.containsKey('title')) {
        definition.put('title', entry.get('title'))
    }
    definition.put('description', entry.getOrDefault('description', implicit ? item.route : label))
    definition.put('inputSchema', schema)
    if (entry.containsKey('annotations')) {
        definition.put('annotations', entry.get('annotations'))
    }
    new Tool(name: definition.name, label: label, route: item.route, path: item.path, method: method, contentType: entry.get('contentType'), definition: definition)
}

class Mcp {
    Node root
    int timeoutSeconds
    Path routeDir
    Set<String> logged = []
}

boolean mcpIsOn(Mcp mcp) {
    isDefinition(mcp.routeDir.resolve(DEFINITION))
}

/**
 * The tools as the definition files describe them now (MCP.md section 5.3). Logs each problem when it appears.
 * `settings` is null when MCP is off or `problem` says what is wrong with the root file.
 */
Map loadMcp(Mcp mcp) {
    synchronized (mcp) {
        List<RouteItem> routes = sortedRoutes(mcp.root)
        Map<Path, Map> files = [:] // null: no file, or an invalid one
        Map<Path, String> problems = [:]
        Closure read = { Path directory ->
            Path path = directory.resolve(DEFINITION)
            files.put(directory, null)
            try {
                if (isDefinition(path)) {
                    files.put(directory, readDefinition(path, mcp.routeDir, routes))
                }
            } catch (Invalid err) {
                problems.put(directory, path.toString() + ': ' + err.message)
            } catch (IOException | RuntimeException err) {
                problems.put(directory, path.toString() + ': it cannot be read (' + err + ')')
            }
        }
        read(mcp.routeDir)
        Map settings = files.get(mcp.routeDir)
        if (settings != null || problems) {
            routes.each { item ->
                if (!files.containsKey(item.path.parent)) {
                    read(item.path.parent)
                }
            }
        }

        List<Tool> all = []
        routes.each { item ->
            Path directory = item.path.parent
            if (settings == null || problems.containsKey(directory)) {
                return
            }
            boolean derived = settings.get('default') == 'include' && !(item.method in ['HEAD', 'OPTIONS'])
            Map written = files.get(directory)?.get('tools') ?: [:]
            Object entry = written.getOrDefault(item.path.fileName.toString(), derived)
            if (entry != false) {
                all << toolOf(item, entry instanceof Map ? entry : [:])
            }
        }
        List<String> messages = problems.values().toList()
        List<Tool> tools = []
        all.groupBy { it.name }.each { String name, List<Tool> same ->
            if (same.size() == 1 && TOOL_NAME.matcher(name).matches()) {
                tools << same[0]
            } else {
                messages << 'tool name ' + name + (same.size() > 1 ? ' is not unique' : ' is too long') + ', so MCP leaves out: ' + same*.label.join(', ')
            }
        }
        messages.each { if (!(it in mcp.logged)) System.err.println('mcp: ' + it) }
        mcp.logged = messages as Set
        [settings: settings, problem: problems.get(mcp.routeDir), tools: tools, valid: problems.isEmpty()]
    }
}

/** Logs the tools, or returns false when a definition file is invalid (MCP.md section 5.2). */
boolean startMcp(Mcp mcp) {
    Map loaded = loadMcp(mcp)
    if (loaded.valid) {
        loaded.tools.each { System.err.println('MCP  ' + it.name + '  →  ' + it.label) }
    }
    loaded.valid
}

/* MCP calls (MCP.md section 4) */

/** A call that can be cancelled, which kills its handler. */
class Call {
    private Process process
    private boolean cancelled

    synchronized void running(Process started) {
        process = started
        if (cancelled) {
            process.destroyForcibly()
        }
    }

    synchronized void cancel() {
        cancelled = true
        process?.destroyForcibly()
    }

    synchronized boolean isCancelled() {
        cancelled
    }
}

/** The equivalent request of a call, which keeps the response that HTTP would have sent. */
class CapturedExchange extends HttpExchange {
    String requestMethod
    URI requestURI
    Headers requestHeaders
    InputStream requestBody
    InetSocketAddress remoteAddress
    Call call
    Headers responseHeaders = new Headers()
    ByteArrayOutputStream responseBody = new ByteArrayOutputStream()
    int responseCode = -1
    InetSocketAddress localAddress
    HttpContext httpContext
    HttpPrincipal principal
    String protocol = 'HTTP/1.1'

    void sendResponseHeaders(int status, long length) { responseCode = status }
    void close() {}
    Object getAttribute(String name) { null }
    void setAttribute(String name, Object value) {}
    void setStreams(InputStream input, OutputStream output) {}
}

String percentEncode(Object value, String where) {
    ByteBuffer bytes
    try {
        bytes = StandardCharsets.UTF_8.newEncoder().encode(CharBuffer.wrap(value.toString()))
    } catch (CharacterCodingException ignored) {
        throw new Invalid(where + ' is not valid Unicode')
    }
    StringBuilder sb = new StringBuilder()
    while (bytes.hasRemaining()) {
        int code = bytes.get() & 0xff
        String ch = String.valueOf((char) code)
        sb.append(ch.matches('[A-Za-z0-9_.~-]') ? ch : String.format('%%%02X', code))
    }
    sb.toString()
}

Map argumentGroup(Map given, String name) {
    Object group = given.getOrDefault(name, [:])
    if (!(group instanceof Map)) {
        throw new Invalid(name + ' must be an object')
    }
    group
}

/** The equivalent request (MCP.md section 4.2), unless the arguments do not fit (section 4.3). */
CapturedExchange requestOf(Tool tool, Map given, InetSocketAddress remoteAddress, Call call) {
    Map schema = tool.definition.inputSchema
    List<String> groups = schema.get('properties').keySet().toList()
    given.keySet().each { String name ->
        if (!(name in groups)) {
            throw new Invalid('unknown argument ' + name + '; expected one of: ' + groups)
        }
    }

    Map values = argumentGroup(given, 'path')
    values.keySet().each { String name ->
        if (!(name in paramsOfRoute(tool.route))) {
            throw new Invalid('unknown parameter path.' + name)
        }
    }
    List<String> segs = tool.route.split('/').findAll { !it.isEmpty() }.collect { String seg ->
        if (!seg.startsWith(':')) {
            return percentEncode(seg, tool.route)
        }
        String where = 'path.' + seg.substring(1)
        Object value = values.get(seg.substring(1))
        if (!values.containsKey(seg.substring(1))) {
            throw new Invalid(where + ' is required')
        }
        if (!isScalar(value)) {
            throw new Invalid(where + ' must be text, a number or a boolean')
        }
        String encoded = percentEncode(value, where)
        try {
            if (encoded in ['', '.']) {
                throw new IllegalArgumentException()
            }
            normalizeRequestPath(encoded)
        } catch (IllegalArgumentException ignored) {
            throw new Invalid(where + ' is not a usable path segment')
        }
        encoded
    }
    schema.get('required').each { String name ->
        if (!given.containsKey(name)) {
            throw new Invalid(name + ' is required')
        }
    }

    List<String> query = []
    argumentGroup(given, 'query').each { String name, Object value ->
        (value instanceof List ? value : [value]).each { Object item ->
            if (!isScalar(item)) {
                throw new Invalid('query.' + name + ' must be text, a number, a boolean or an array of these')
            }
            query << percentEncode(name, 'query') + '=' + percentEncode(item, 'query.' + name)
        }
    }

    Headers headers = new Headers()
    argumentGroup(given, 'headers').each { String name, Object value ->
        if (!HEADER_NAME.matcher(name).matches() || CONTENT_HEADER.matcher(name).matches()) {
            throw new Invalid('headers.' + name + ' is not allowed')
        }
        if (!isScalar(value) || !HEADER_VALUE.matcher(value.toString()).matches()) {
            throw new Invalid('headers.' + name + ' must be one line of text, a number or a boolean')
        }
        headers.set(name, value.toString())
    }

    boolean hasBody = given.containsKey('body')
    Object chosen = given.getOrDefault('method', hasBody ? 'POST' : 'GET')
    if (!(chosen in CALL_METHODS)) {
        throw new Invalid('method must be one of ' + CALL_METHODS.join(', '))
    }
    byte[] body = new byte[0]
    if (hasBody) {
        boolean text = given.get('body') instanceof String
        body = (text ? given.get('body') : JsonOutput.toJson(given.get('body'))).getBytes(StandardCharsets.UTF_8)
        headers.set('Content-Type', tool.contentType ?: (text ? 'text/plain; charset=utf-8' : 'application/json'))
        headers.set('Content-Length', Integer.toString(body.length))
    }
    new CapturedExchange(
        requestMethod: tool.method ?: chosen,
        requestURI: URI.create('/' + segs.join('/') + (query ? '?' + query.join('&') : '')),
        requestHeaders: headers,
        requestBody: new ByteArrayInputStream(body),
        remoteAddress: remoteAddress,
        call: call)
}

/** MCP.md section 4.4. */
Map contentOf(CapturedExchange exchange) {
    byte[] body = exchange.responseBody.toByteArray()
    try {
        return [type: 'text', text: StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(body)).toString()]
    } catch (CharacterCodingException ignored) {
        String data = Base64.encoder.encodeToString(body)
        String type = firstHeader(exchange.responseHeaders, 'Content-Type').split(';')[0].trim()
        if (type.startsWith('image/') || type.startsWith('audio/')) {
            return [type: type.substring(0, 5), data: data, mimeType: type]
        }
        // Handler output is labelled JSON whatever it is, and JSON would have been text.
        String mimeType = type == 'application/json' ? 'application/octet-stream' : type
        return [type: 'resource', resource: [uri: 'fsrouter:' + exchange.requestURI.rawPath, mimeType: mimeType, blob: data]]
    }
}

/** Runs the tool's handler as its equivalent request would. `server` is where the message arrived. */
Map callTool(Mcp mcp, Tool tool, Map given, InetSocketAddress remoteAddress, String server, Call call) {
    CapturedExchange exchange
    try {
        exchange = requestOf(tool, given, remoteAddress, call)
    } catch (Invalid err) {
        return [content: [[type: 'text', text: JsonOutput.toJson([error: 'invalid_arguments', message: err.message])]], isError: true]
    }
    long start = System.nanoTime()
    String method = exchange.requestMethod
    String path = exchange.requestURI.path
    try {
        Node node = (Node) mcp.root.match(normalizeRequestPath(exchange.requestURI.rawPath)).node
        if (handlerOf(node, method) != tool.path) {
            // A literal segment can win over the tool's parameter; then this is another handler's URL.
            writeJson(exchange, method, 404, [error: 'not_found', path: path])
        } else {
            new RouterHandler(root: mcp.root, timeoutSeconds: mcp.timeoutSeconds, listenAddr: server, routeDir: mcp.routeDir, mcp: mcp, support: this).route(exchange, method)
        }
    } catch (IOException | RuntimeException err) {
        System.err.println('error: ' + method + ' ' + path + ': ' + err)
        exchange.responseCode = 500
        exchange.responseBody.reset()
        exchange.responseBody.writeBytes('{"error":"internal_error"}'.getBytes(StandardCharsets.UTF_8))
    }
    int status = exchange.responseCode
    logResult('mcp: ' + method, path, status, start)
    [content: [contentOf(exchange)], isError: status >= 400, _meta: ['fsrouter/status': status]]
}

/* MCP messages (MCP.md section 6) */

@Field final String MCP_VERSION = '1.0.0'
@Field final List<String> EARLIER = ['2025-11-25', '2025-06-18']
@Field final List<String> REVISIONS = ['2026-07-28', *EARLIER]
@Field final String PROTOCOL_VERSION = 'io.modelcontextprotocol/protocolVersion'
@Field final String CLIENT_CAPABILITIES = 'io.modelcontextprotocol/clientCapabilities'
@Field final String SERVER_INFO = 'io.modelcontextprotocol/serverInfo'

/** An error to answer with: `code` is JSON-RPC's, `status` HTTP's. */
class RpcError extends Exception {
    final int code
    final int status
    final Map data

    RpcError(int code, String message, int status = 200, Map data = null) {
        super(message)
        this.code = code
        this.status = status
        this.data = data
    }
}

/** `message` is null when it could not be read. */
Map errorReply(Map message, RpcError err) {
    Map error = [code: err.code, message: err.message]
    if (err.data != null) {
        error.put('data', err.data)
    }
    message == null ? [jsonrpc: '2.0', error: error] : [jsonrpc: '2.0', id: message.get('id'), error: error]
}

RpcError internalError(RuntimeException err) {
    System.err.println('error: mcp: ' + err)
    new RpcError(-32603, 'Internal error')
}

Map parseMessage(String text) {
    Object message
    try {
        message = JsonParser.parse(text)
    } catch (Invalid ignored) {
        throw new RpcError(-32700, 'Parse error', 400)
    }
    boolean fits = message instanceof Map &&
        message.get('jsonrpc') == '2.0' &&
        message.get('method') instanceof String &&
        (!message.containsKey('id') || message.get('id') instanceof String || message.get('id') instanceof BigInteger) &&
        (!message.containsKey('params') || message.get('params') instanceof Map)
    if (!fits) {
        throw new RpcError(-32600, 'Invalid request: expected one JSON-RPC request or notification', 400)
    }
    message
}

Map paramsOfMessage(Map message) {
    (Map) message.getOrDefault('params', [:])
}

Map metaOf(Map message) {
    Object meta = paramsOfMessage(message).get('_meta')
    meta instanceof Map ? meta : [:]
}

RpcError unsupportedVersion(Object version) {
    new RpcError(-32022, 'Unsupported protocol version', 400, [supported: REVISIONS, requested: version])
}

/** The metadata that revision 2026-07-28 wants in each request. */
void checkMeta(Map message) {
    Map meta = metaOf(message)
    if (!meta.containsKey(PROTOCOL_VERSION)) {
        throw new RpcError(-32602, 'Missing _meta ' + PROTOCOL_VERSION + '. Supported: ' + REVISIONS.join(', '), 400)
    }
    if (!(meta.get(PROTOCOL_VERSION) in REVISIONS)) {
        throw unsupportedVersion(meta.get(PROTOCOL_VERSION))
    }
    if (!(meta.get(CLIENT_CAPABILITIES) instanceof Map)) {
        throw new RpcError(-32602, 'Missing _meta ' + CLIENT_CAPABILITIES, 400)
    }
}

/** The headers that revision 2026-07-28 wants to match the message. */
void checkHeaders(Map message, Headers headers) {
    Map expected = ['Mcp-Method': message.get('method')]
    if (metaOf(message).containsKey(PROTOCOL_VERSION)) {
        expected.put('MCP-Protocol-Version', metaOf(message).get(PROTOCOL_VERSION))
    }
    if (message.get('method') == 'tools/call' && paramsOfMessage(message).containsKey('name')) {
        expected.put('Mcp-Name', paramsOfMessage(message).get('name'))
    }
    List<String> needed = ['MCP-Protocol-Version', 'Mcp-Method'] + (message.get('method') == 'tools/call' ? ['Mcp-Name'] : [])
    needed.each { String name ->
        String header = headers.getFirst(name)
        if (header == null) {
            throw new RpcError(-32020, 'Header mismatch: ' + name + ' is missing', 400)
        }
        String meant = header
        Matcher encoded = header =~ /^=\?base64\?(.*)\?=$/
        if (encoded.matches()) {
            try {
                meant = new String(Base64.decoder.decode(encoded.group(1)), StandardCharsets.UTF_8)
            } catch (IllegalArgumentException ignored) {} // then it is compared as it is
        }
        if (expected.containsKey(name) && !meant.equals(expected.get(name))) {
            throw new RpcError(-32020, 'Header mismatch: ' + name + " '" + header + "' does not match the body", 400)
        }
    }
}

/** The result for one request. `earlier` is for a client that opened with `initialize`. */
Map resultOf(Mcp mcp, Map message, boolean earlier, InetSocketAddress remoteAddress, String server, Call call) {
    Map loaded = loadMcp(mcp)
    Map settings = loaded.settings ?: [:]
    Map serverInfo = [name: settings.getOrDefault('name', 'fsrouter'), version: MCP_VERSION]
    String instructions = [singleUser(), settings.get('instructions')].findAll().join('\n\n')
    Map capabilities = [tools: [:]]
    Map params = paramsOfMessage(message)
    String method = message.get('method')
    Closure complete = { Map result ->
        [resultType: 'complete', *: result, _meta: [*: result.get('_meta') ?: [:], (SERVER_INFO): serverInfo]]
    }
    if (method == 'server/discover') {
        return complete([supportedVersions: REVISIONS, capabilities: capabilities, instructions: instructions, ttlMs: 0, cacheScope: 'private'])
    }
    if (earlier && method == 'initialize') {
        Object version = params.get('protocolVersion') in EARLIER ? params.get('protocolVersion') : EARLIER[0]
        return [protocolVersion: version, capabilities: capabilities, serverInfo: serverInfo, instructions: instructions]
    }
    if (earlier && method == 'ping') {
        return [:]
    }
    if (!(method in ['tools/list', 'tools/call'])) {
        throw new RpcError(-32601, 'Method not found: ' + method, earlier ? 200 : 404)
    }
    if (loaded.settings == null) {
        throw new RpcError(-32603, loaded.problem ?: 'there is no ' + mcp.routeDir.resolve(DEFINITION))
    }
    if (method == 'tools/list') {
        return complete([tools: loaded.tools*.definition, ttlMs: 0, cacheScope: 'private'])
    }
    Object name = params.get('name')
    Object given = params.getOrDefault('arguments', [:])
    if (!(name instanceof String)) {
        throw new RpcError(-32602, 'Invalid params: name must be text')
    }
    if (!(given instanceof Map)) {
        throw new RpcError(-32602, 'Invalid params: arguments must be an object')
    }
    Tool tool = loaded.tools.find { it.name == name }
    if (tool == null) {
        throw new RpcError(-32602, 'Unknown tool: ' + name)
    }
    complete(callTool(mcp, tool, given, remoteAddress, server, call))
}

/** Whether a page at this `Origin` is on this computer. */
boolean originAllowed(String origin) {
    if (origin == null) {
        return true
    }
    try {
        String host = new URI(origin).host
        return host != null && host.toLowerCase(Locale.ROOT).matches(/localhost|\[::1]|127\.[0-9]+\.[0-9]+\.[0-9]+/)
    } catch (URISyntaxException ignored) {
        return false
    }
}

/** Whether MCP answers this request when it is on (MCP.md section 7.1). */
boolean isEndpoint(String method, URI uri, Headers headers) {
    try {
        return normalizeRequestPath(uri.rawPath) == [DEFINITION] &&
            (method in ['POST', 'DELETE'] ||
                method == 'GET' && (headers.get('Accept') ?: []).join(',').toLowerCase(Locale.ROOT).contains('text/event-stream'))
    } catch (IllegalArgumentException ignored) {
        return false
    }
}

/** One message over HTTP (MCP.md section 7.1). */
int answerMcp(Mcp mcp, HttpExchange exchange, String httpMethod, String server) {
    if (httpMethod != 'POST') {
        exchange.responseHeaders.set('Allow', 'GET, POST')
        return writeJson(exchange, httpMethod, 405, [error: 'method_not_allowed', allow: ['GET', 'POST']])
    }
    Headers headers = exchange.requestHeaders
    Map message = null
    Map reply
    int status = 200
    try {
        if (!originAllowed(headers.getFirst('Origin'))) {
            throw new RpcError(-32600, 'Origin is not on this computer', 403)
        }
        message = parseMessage(new String(readAllBytes(exchange.requestBody), StandardCharsets.UTF_8))
        if (!message.containsKey('id')) {
            exchange.sendResponseHeaders(202, -1)
            exchange.close()
            return 202
        }
        String version = headers.getFirst('MCP-Protocol-Version')
        boolean modern = metaOf(message).containsKey(PROTOCOL_VERSION)
        boolean earlier = !modern && (message.get('method') == 'initialize' || version in EARLIER)
        if (!earlier) {
            if (!modern && version != null && !(version in REVISIONS)) {
                throw unsupportedVersion(version)
            }
            checkHeaders(message, headers)
            checkMeta(message)
        }
        reply = [jsonrpc: '2.0', id: message.get('id'), result: resultOf(mcp, message, earlier, exchange.remoteAddress, server, new Call())]
    } catch (RpcError err) {
        reply = errorReply(message, err)
        status = err.status
    } catch (RuntimeException err) {
        reply = errorReply(message, internalError(err))
    }
    writeJson(exchange, httpMethod, status, reply)
}

/* MCP over stdio (MCP.md section 7.2) */

/** The next line, or null at the end. Only a line feed ends one. */
@CompileStatic
String readLine(InputStream input) {
    ByteArrayOutputStream line = new ByteArrayOutputStream()
    int ch
    while ((ch = input.read()) != -1 && ch != 10) {
        line.write(ch)
    }
    ch == -1 && line.size() == 0 ? null : line.toString(StandardCharsets.UTF_8)
}

void writeLine(OutputStream out, Map message) {
    byte[] line = (JsonOutput.toJson(message) + '\n').getBytes(StandardCharsets.UTF_8)
    synchronized (out) {
        try {
            out.write(line)
        } catch (IOException ignored) {} // the client may leave before it has read everything
    }
}

/** Speaks MCP on stdin and stdout until the input ends or a signal arrives. */
void serveStdio(Mcp mcp) {
    OutputStream out = new FileOutputStream(FileDescriptor.out)
    System.setOut(System.err)
    Set<Call> calls = ConcurrentHashMap.newKeySet()
    Map<Object, Call> byId = new ConcurrentHashMap<>()
    AtomicBoolean closing = new AtomicBoolean()
    // The end of the input exits too, so every way to end is here.
    Runtime.runtime.addShutdownHook(new Thread({
        closing.set(true)
        System.err.println('shutting down...')
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while (!calls.isEmpty() && System.nanoTime() < deadline) {
            Thread.sleep(10)
        }
        calls.each { it.cancel() }
        Runtime.runtime.halt(0)
    }))

    ExecutorService executor = Executors.newCachedThreadPool()
    InputStream input = new BufferedInputStream(System.in)
    boolean opened = false
    String line
    while ((line = readLine(input)) != null) {
        if (line.isBlank() || closing.get()) {
            continue
        }
        Map message = null
        try {
            message = parseMessage(line)
            if (!message.containsKey('id')) {
                Object id = paramsOfMessage(message).get('requestId')
                Call call = id != null && message.get('method') == 'notifications/cancelled' ? byId.remove(id) : null
                if (call != null) {
                    call.cancel()
                    calls.remove(call)
                }
                continue
            }
            opened |= message.get('method') == 'initialize'
            boolean earlier = opened && !metaOf(message).containsKey(PROTOCOL_VERSION)
            if (!earlier) {
                checkMeta(message)
            }
            Map request = message
            Call call = new Call()
            calls.add(call)
            byId.put(request.get('id'), call)
            executor.execute {
                Map reply
                try {
                    reply = [jsonrpc: '2.0', id: request.get('id'), result: resultOf(mcp, request, earlier, null, '', call)]
                } catch (RpcError err) {
                    reply = errorReply(request, err)
                } catch (RuntimeException err) {
                    reply = errorReply(request, internalError(err))
                }
                if (!call.isCancelled()) {
                    writeLine(out, reply)
                }
                byId.remove(request.get('id'), call)
                calls.remove(call)
            }
        } catch (RpcError err) {
            writeLine(out, errorReply(message, err))
        }
    }
}

int main() {
    useUtf8()
    String routeDir = envOr('ROUTE_DIR', './routes')
    String listenAddr = envOr('LISTEN_ADDR', '127.0.0.1:8080')
    int timeoutSeconds = parseTimeout(envOr('COMMAND_TIMEOUT', '30'))

    String stdio = envOr('MCP_STDIO', '0')
    if (!(stdio in ['0', '1'])) {
        System.err.println('invalid MCP_STDIO: ' + stdio)
        return 1
    }

    Node root
    Path realRouteDir
    try {
        root = buildTree(routeDir, HTTP_METHODS)
        realRouteDir = Paths.get(routeDir).toRealPath()
    } catch (IOException err) {
        System.err.printf('failed to scan %s: %s%n', routeDir, err.message)
        System.err.flush()
        return 1
    }

    printRoutes(root, routeDir)
    Mcp mcp = new Mcp(root: root, timeoutSeconds: timeoutSeconds, routeDir: realRouteDir)
    if (!startMcp(mcp)) {
        System.err.println('invalid MCP definition, see above')
        return 1
    }
    if (stdio == '1') {
        if (!mcpIsOn(mcp)) {
            System.err.println('MCP_STDIO needs ' + realRouteDir.resolve(DEFINITION))
            return 1
        }
        System.err.println('speaking MCP on stdin and stdout')
        System.err.println(singleUser())
        serveStdio(mcp)
        return 0
    }

    ListenAddress address = parseListenAddr(listenAddr)
    InetSocketAddress bind = address.host.isEmpty() ? new InetSocketAddress(address.port) : new InetSocketAddress(address.host, address.port)
    HttpServer server = HttpServer.create(bind, 0)
    Path routeDirAbs = Paths.get(routeDir).toAbsolutePath().normalize()
    server.createContext('/', new RouterHandler(root: root, timeoutSeconds: timeoutSeconds, listenAddr: listenAddr, routeDir: routeDirAbs, mcp: mcp, support: this))
    server.executor = Executors.newCachedThreadPool()
    Runtime.runtime.addShutdownHook(new Thread({
        System.err.println('shutting down...')
        System.err.flush()
        server.stop(0)
    }))
    System.err.printf('listening on %s (timeout %ds)%n', listenAddr, timeoutSeconds)
    System.err.println(singleUser())
    if (!['127.', 'localhost:', '[::1]:'].any { listenAddr.startsWith(it) }) {
        System.err.println('LISTEN_ADDR=' + listenAddr + ' also lets other computers in, which fsrouter is not meant for. Use 127.0.0.1.')
    }
    System.err.flush()
    server.start()
    new CountDownLatch(1).await()
    return 0
}

System.exit(main())
