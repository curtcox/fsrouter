// fsrouter — a generic HTTP server whose routes, methods, and handlers
// are defined entirely by a directory tree.
//
// Directory layout:
//
//	routes/
//	  health/
//	    GET                          # executable → runs as handler
//	  api/v1/
//	    widgets/
//	      GET                        # list widgets
//	      POST                       # create widget
//	      :id/
//	        GET                      # get one widget (path param)
//	        DELETE                   # delete widget
//
// Conventions:
//   - Files named GET, POST, PUT, DELETE, PATCH, HEAD, OPTIONS are handlers.
//   - Executable handlers are invoked as subprocesses.
//   - Non-executable handler files are served as static content.
//   - Directories starting with ":" are path parameters.
//   - Literal path segments take priority over parameter segments.
//
// Handler subprocess protocol:
//   - stdin:   request body
//   - stdout:  response body (always used verbatim, no header parsing)
//   - stderr:  logged server-side; used as response body on error if stdout is empty
//   - cwd:     set to the handler file's parent directory
//   - env:     inherits server env plus CGI-like variables (see buildEnv)
//
// Response:
//   Content-Type is always application/json.
//   HTTP status is derived from the exit code: 0 → 200, 1 → 400, other → 500.
//
// Environment variables for configuration:
//   ROUTE_DIR        path to routes directory  (default: ./routes)
//   LISTEN_ADDR      bind address              (default: 127.0.0.1:8080)
//   COMMAND_TIMEOUT   handler timeout seconds   (default: 30)
//   MCP_STDIO        1 to speak MCP on stdin and stdout instead of listening
//
// An mcp.json in the root of the routes directory lets MCP clients call the same
// handlers (spec/MCP.md).

package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"math"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"
)

// ---------------------------------------------------------------------------
// Route trie
// ---------------------------------------------------------------------------

var httpMethods = map[string]bool{
	"GET": true, "HEAD": true, "POST": true, "PUT": true,
	"DELETE": true, "PATCH": true, "OPTIONS": true,
}

type node struct {
	literal         map[string]*node  // exact-match children
	param           *node             // single wildcard child (:name)
	paramName       string            // name without leading colon
	handlers        map[string]string // METHOD → absolute file path
	implicitHandler string            // path to implicit handler (executable non-method file)
}

func newNode() *node {
	return &node{
		literal:  make(map[string]*node),
		handlers: make(map[string]string),
	}
}

// match resolves URL path segments against the trie.
// Literal children are checked before the param child at each level.
func (n *node) match(segs []string) (*node, map[string]string) {
	params := map[string]string{}
	cur := n
	for _, s := range segs {
		if child, ok := cur.literal[s]; ok {
			cur = child
		} else if cur.param != nil {
			params[cur.param.paramName] = s
			cur = cur.param
		} else {
			return nil, nil
		}
	}
	return cur, params
}

// handler returns the path of the handler for method, or "".
func (n *node) handler(method string) string {
	if path, ok := n.handlers[method]; ok {
		return path
	}
	return n.implicitHandler
}

// buildTree walks routeDir and registers every method file and implicit handler it finds.
func buildTree(root *node, routeDir string) error {
	abs, err := filepath.Abs(routeDir)
	if err != nil {
		return err
	}
	return filepath.Walk(abs, func(path string, info os.FileInfo, err error) error {
		if err != nil || info.IsDir() {
			return err
		}
		// Walk describes a symlink itself, and those always look executable.
		info, err = os.Stat(path)
		if err != nil {
			log.Printf("warning: skipped %s: %v", path, err)
			return nil
		}
		if !info.Mode().IsRegular() {
			return nil
		}
		method := strings.ToUpper(filepath.Base(path))
		if httpMethods[method] {
			rel, _ := filepath.Rel(abs, filepath.Dir(path))
			segs := splitSegments(filepath.ToSlash(rel))

			cur := root
			for _, seg := range segs {
				if strings.HasPrefix(seg, ":") {
					if cur.param == nil {
						cur.param = newNode()
						cur.param.paramName = seg[1:]
					}
					cur = cur.param
				} else {
					if _, ok := cur.literal[seg]; !ok {
						cur.literal[seg] = newNode()
					}
					cur = cur.literal[seg]
				}
			}
			cur.handlers[method] = path
		} else if info.Mode()&0111 != 0 {
			rel, _ := filepath.Rel(abs, path)
			segs := splitSegments(filepath.ToSlash(rel))

			cur := root
			for _, seg := range segs {
				if strings.HasPrefix(seg, ":") {
					if cur.param == nil {
						cur.param = newNode()
						cur.param.paramName = seg[1:]
					}
					cur = cur.param
				} else {
					if _, ok := cur.literal[seg]; !ok {
						cur.literal[seg] = newNode()
					}
					cur = cur.literal[seg]
				}
			}
			cur.implicitHandler = path
		}
		return nil
	})
}

func splitSegments(p string) []string {
	p = strings.Trim(p, "/")
	if p == "" || p == "." {
		return nil
	}
	return strings.Split(p, "/")
}

// requestSegments splits a path that is still percent-encoded and decodes each
// segment. It reports false for a path to refuse: an encoded separator can hide
// a ".." inside one segment.
func requestSegments(escaped string) ([]string, bool) {
	var segs []string
	for _, raw := range strings.Split(escaped, "/") {
		if raw == "" {
			continue
		}
		seg, err := url.PathUnescape(raw)
		if err != nil || strings.Contains(seg, "\x00") {
			return nil, false
		}
		for _, part := range strings.Split(strings.ReplaceAll(seg, `\`, "/"), "/") {
			if part == ".." {
				return nil, false
			}
		}
		segs = append(segs, seg)
	}
	return segs, true
}

// route is one registered handler; method is "*" for an implicit one.
type route struct {
	method, pattern, path string
}

// routes lists every route under n, by pattern and then method.
func (n *node) routes() []route {
	var found []route
	var walk func(n *node, prefix string)
	walk = func(n *node, prefix string) {
		for method, path := range n.handlers {
			found = append(found, route{method, "/" + prefix, path})
		}
		if n.implicitHandler != "" {
			found = append(found, route{"*", "/" + prefix, n.implicitHandler})
		}
		for seg, child := range n.literal {
			walk(child, joinPrefix(prefix, seg))
		}
		if n.param != nil {
			walk(n.param, joinPrefix(prefix, ":"+n.param.paramName))
		}
	}
	walk(n, "")
	sort.Slice(found, func(i, j int) bool {
		a, b := found[i], found[j]
		return a.pattern < b.pattern || a.pattern == b.pattern && a.method < b.method
	})
	return found
}

// printRoutes logs the discovered route table at startup.
func printRoutes(routes []route) {
	for _, r := range routes {
		tag := "exec"
		if info, err := os.Stat(r.path); err == nil && info.Mode()&0111 == 0 {
			tag = "static"
		}
		log.Printf("  %-7s %-45s → %s [%s]", r.method, r.pattern, r.path, tag)
	}
}

func joinPrefix(prefix, seg string) string {
	if prefix == "" {
		return seg
	}
	return prefix + "/" + seg
}

// ---------------------------------------------------------------------------
// HTTP server
// ---------------------------------------------------------------------------

type server struct {
	root     *node
	timeout  time.Duration
	routeDir string

	mcpMu       sync.Mutex
	mcpProblems []string // those already logged
}

func (s *server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	segs, ok := requestSegments(r.URL.EscapedPath())
	if !ok {
		writeJSON(w, 400, `{"error":"invalid_path","path":%q}`, r.URL.Path)
		log.Printf("%s %s → 400 (%v)", r.Method, r.URL.Path, time.Since(start))
		return
	}

	if len(segs) == 1 && segs[0] == definitionName {
		if status := s.serveMcp(w, r); status != 0 {
			log.Printf("%s %s → %d (%v)", r.Method, r.URL.Path, status, time.Since(start))
			return
		}
	}

	nd, params := s.root.match(segs)
	if nd == nil || (len(nd.handlers) == 0 && nd.implicitHandler == "") {
		status := s.serveFilesystem(w, r, segs)
		log.Printf("%s %s → %d (%v)", r.Method, r.URL.Path, status, time.Since(start))
		return
	}

	if handlerPath := nd.handler(r.Method); handlerPath != "" {
		status := s.handle(w, r, handlerPath, params)
		log.Printf("%s %s → %d (%v)", r.Method, r.URL.Path, status, time.Since(start))
		return
	}

	allowed := sortedKeys(nd.handlers)
	w.Header().Set("Allow", strings.Join(allowed, ", "))
	writeJSON(w, 405, `{"error":"method_not_allowed","allow":[%s]}`,
		`"`+strings.Join(allowed, `","`)+`"`)
	log.Printf("%s %s → 405 (%v)", r.Method, r.URL.Path, time.Since(start))
}

func (s *server) serveFilesystem(w http.ResponseWriter, r *http.Request, segs []string) int {
	for _, seg := range segs {
		if strings.Contains(seg, "/") { // never a name
			writeJSON(w, 404, `{"error":"not_found","path":%q}`, r.URL.Path)
			return 404
		}
	}
	parts := make([]string, 0, len(segs)+1)
	parts = append(parts, s.routeDir)
	parts = append(parts, segs...)
	fullPath := filepath.Join(parts...)

	info, err := os.Stat(fullPath)
	if err != nil {
		writeJSON(w, 404, `{"error":"not_found","path":%q}`, r.URL.Path)
		return 404
	}
	if !info.IsDir() {
		return s.serveFallbackFile(w, r, fullPath)
	}
	if kind, indexPath, ok := findDirectoryIndex(fullPath); ok {
		_ = kind
		return s.serveFallbackFile(w, r, indexPath)
	}
	return s.serveDirListing(w, r, fullPath)
}

func (s *server) serveFallbackFile(w http.ResponseWriter, r *http.Request, path string) int {
	info, err := os.Stat(path)
	if err != nil {
		writeJSON(w, 500, `{"error":"handler_stat_failed","message":%q}`, err.Error())
		return 500
	}
	if info.Mode()&0111 != 0 {
		return s.execute(w, r, path, nil)
	}
	http.ServeFile(w, r, path)
	return 200
}

const singleUser = "fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in."

func (s *server) serveDirListing(w http.ResponseWriter, r *http.Request, dirPath string) int {
	entries, err := os.ReadDir(dirPath)
	if err != nil {
		writeJSON(w, 500, `{"error":"dir_listing_failed","message":%q}`, err.Error())
		return 500
	}
	title := "Index of " + r.URL.Path
	var sb strings.Builder
	sb.WriteString("<!DOCTYPE html><html><head><title>")
	sb.WriteString(title)
	sb.WriteString("</title></head><body><h1>")
	sb.WriteString(title)
	sb.WriteString("</h1><ul>")
	if r.URL.Path != "/" {
		sb.WriteString(`<li><a href="../">../</a></li>`)
	}
	for _, entry := range entries {
		name := entry.Name()
		if entry.IsDir() {
			fmt.Fprintf(&sb, `<li><a href="%s/">%s/</a></li>`, name, name)
		} else {
			fmt.Fprintf(&sb, `<li><a href="%s">%s</a></li>`, name, name)
		}
	}
	sb.WriteString("</ul><footer><p>" + singleUser + "</p></footer></body></html>")
	body := sb.String()
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(200)
	if r.Method != "HEAD" {
		fmt.Fprint(w, body)
	}
	return 200
}

func (s *server) handle(w http.ResponseWriter, r *http.Request, path string, params map[string]string) int {
	info, err := os.Stat(path)
	if err != nil {
		writeJSON(w, 500, `{"error":"handler_stat_failed","message":%q}`, err.Error())
		return 500
	}

	// Non-executable file: serve as static content.
	if info.Mode()&0111 == 0 {
		http.ServeFile(w, r, path)
		return 200
	}

	return s.execute(w, r, path, params)
}

// execute runs an executable file as a subprocess.
func (s *server) execute(w http.ResponseWriter, r *http.Request, path string, params map[string]string) int {
	ctx, cancel := context.WithTimeout(r.Context(), s.timeout)
	defer cancel()

	cmd := exec.Command(path)
	cmd.Dir = filepath.Dir(path)
	cmd.Stdin = r.Body
	cmd.Env = buildEnv(r, params)

	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	runErr := cmd.Start()
	if runErr == nil {
		done := make(chan error, 1)
		go func() { done <- cmd.Wait() }()
		select {
		case runErr = <-done:
		case <-ctx.Done():
			// Do not wait for the pipes: a grandchild may still hold them.
			cmd.Process.Kill()
			if ctx.Err() == context.DeadlineExceeded {
				writeJSON(w, 504, `{"error":"handler_timeout","timeout_seconds":%d}`,
					int(s.timeout.Seconds()))
				return 504
			}
			w.WriteHeader(500) // only for the log: the client has gone
			return 500
		}
	}

	exitCode := 0
	if runErr != nil {
		if ee, ok := runErr.(*exec.ExitError); ok {
			exitCode = ee.ExitCode()
		} else {
			writeJSON(w, 502, `{"error":"exec_failed","message":%q}`, runErr.Error())
			return 502
		}
	}

	// Always log stderr output from the handler.
	if stderr.Len() > 0 {
		log.Printf("  [handler stderr] %s", strings.TrimRight(stderr.String(), "\n"))
	}

	// If the handler produced no stdout on failure, fall back to stderr.
	body := stdout.Bytes()
	if len(body) == 0 && exitCode != 0 && stderr.Len() > 0 {
		body = stderr.Bytes()
	}

	return writeHandlerResponse(w, body, exitCode)
}

// ---------------------------------------------------------------------------
// Handler response writing
// ---------------------------------------------------------------------------

// writeHandlerResponse writes the handler's stdout as the response body with
// Content-Type application/json and an HTTP status derived from the exit code.
func writeHandlerResponse(w http.ResponseWriter, body []byte, exitCode int) int {
	status := exitToStatus(exitCode)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(body)
	return status
}

func exitToStatus(code int) int {
	switch code {
	case 0:
		return 200
	case 1:
		return 400
	default:
		return 500
	}
}

// ---------------------------------------------------------------------------
// Environment construction
// ---------------------------------------------------------------------------

func buildEnv(r *http.Request, params map[string]string) []string {
	env := os.Environ()

	// CGI standard variables.
	env = append(env,
		"REQUEST_METHOD="+r.Method,
		"REQUEST_URI="+r.RequestURI,
		"REQUEST_PATH="+r.URL.Path,
		"QUERY_STRING="+r.URL.RawQuery,
		"CONTENT_TYPE="+r.Header.Get("Content-Type"),
		"CONTENT_LENGTH="+r.Header.Get("Content-Length"),
		"REMOTE_ADDR="+r.RemoteAddr,
	)

	if r.RemoteAddr == "" { // an MCP call over stdio: there is no connection to describe
		env = append(env, "SERVER_NAME=", "SERVER_PORT=")
	} else if host, port, err := net.SplitHostPort(r.Host); err == nil {
		env = append(env, "SERVER_NAME="+host, "SERVER_PORT="+port)
	} else {
		env = append(env, "SERVER_NAME="+r.Host)
	}

	// Path parameters: PARAM_HOSTNAME, PARAM_RUN_ID, etc.
	// Hyphens become underscores so that shell scripts can reference them.
	for k, v := range params {
		env = append(env, "PARAM_"+envKey(k)+"="+v)
	}

	// Query parameters: QUERY_STATUS, QUERY_RACK, etc. (first value per key).
	for k, vs := range r.URL.Query() {
		env = append(env, "QUERY_"+envKey(k)+"="+vs[0])
	}

	// Forward all request headers as HTTP_ACCEPT, HTTP_AUTHORIZATION, etc.,
	// except the two that have variables of their own.
	for k, vs := range r.Header {
		if k == "Content-Type" || k == "Content-Length" {
			continue
		}
		name := "HTTP_" + strings.ToUpper(strings.ReplaceAll(k, "-", "_"))
		env = append(env, name+"="+vs[0])
	}

	return env
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

func writeJSON(w http.ResponseWriter, status int, format string, args ...any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	fmt.Fprintf(w, format, args...)
}

func sortedKeys(m map[string]string) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

func findDirectoryIndex(dirPath string) (kind string, path string, ok bool) {
	for _, name := range []string{"index.html", "index.htm"} {
		candidate := filepath.Join(dirPath, name)
		if info, err := os.Stat(candidate); err == nil && info.Mode().IsRegular() {
			return "static", candidate, true
		}
	}
	entries, err := os.ReadDir(dirPath)
	if err != nil {
		return "", "", false
	}
	for _, entry := range entries {
		name := entry.Name()
		if entry.IsDir() || !strings.HasPrefix(name, "index.") {
			continue
		}
		candidate := filepath.Join(dirPath, name)
		if info, err := os.Stat(candidate); err == nil && info.Mode().IsRegular() && info.Mode()&0111 != 0 {
			return "exec", candidate, true
		}
	}
	return "", "", false
}

// envKey converts a parameter or query name to a valid env var suffix:
// uppercase, hyphens replaced with underscores.
func envKey(s string) string {
	return strings.ToUpper(strings.ReplaceAll(s, "-", "_"))
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

// ---------------------------------------------------------------------------
// JSON for MCP
// ---------------------------------------------------------------------------

// object is a JSON object that keeps the order of its fields and the text of
// their values, so that schemas and bodies pass through unchanged.
type object struct {
	names  []string
	values map[string]json.RawMessage
}

func newObject() *object {
	return &object{values: map[string]json.RawMessage{}}
}

// asObject reads valid JSON, and reports false for anything but an object.
func asObject(raw json.RawMessage) (*object, bool) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	if start, err := dec.Token(); err != nil || start != json.Delim('{') {
		return nil, false
	}
	o := newObject()
	for dec.More() {
		var value json.RawMessage
		name, err := dec.Token()
		if err != nil || dec.Decode(&value) != nil {
			return nil, false
		}
		o.set(name.(string), value)
	}
	return o, true
}

func (o *object) set(name string, value any) {
	if !o.has(name) {
		o.names = append(o.names, name)
	}
	o.values[name] = toJSON(value)
}

func (o *object) has(name string) bool {
	_, ok := o.values[name]
	return ok
}

func (o *object) MarshalJSON() ([]byte, error) {
	var buf bytes.Buffer
	for i, name := range o.names {
		buf.WriteByte("{,"[min(i, 1)])
		buf.Write(toJSON(name))
		buf.WriteByte(':')
		buf.Write(o.values[name])
	}
	if len(o.names) == 0 {
		buf.WriteByte('{')
	}
	buf.WriteByte('}')
	return buf.Bytes(), nil
}

// toJSON is json.Marshal without the escapes for HTML. Raw values stay as they are.
func toJSON(value any) json.RawMessage {
	if raw, ok := value.(json.RawMessage); ok {
		return raw
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(value); err != nil {
		panic(err) // only for types that JSON does not have
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n"))
}

// asText reports false for anything but a JSON string.
func asText(raw json.RawMessage) (string, bool) {
	var text *string
	err := json.Unmarshal(raw, &text)
	if err != nil || text == nil {
		return "", false
	}
	return *text, true
}

// asList reports false for anything but a JSON array.
func asList(raw json.RawMessage) ([]json.RawMessage, bool) {
	var list []json.RawMessage
	err := json.Unmarshal(raw, &list)
	return list, err == nil && list != nil
}

func isBool(raw json.RawMessage) bool {
	return string(raw) == "true" || string(raw) == "false"
}

// asScalar is the text of a string, and a number or boolean as JSON writes it.
func asScalar(raw json.RawMessage) (string, bool) {
	if text, ok := asText(raw); ok {
		return text, true
	}
	var number json.Number
	if isBool(raw) || json.Unmarshal(raw, &number) == nil && number != "" {
		return string(raw), true
	}
	return "", false
}

// ---------------------------------------------------------------------------
// MCP definition files (spec/MCP.md §2, §3, §5)
// ---------------------------------------------------------------------------

const definitionName = "mcp.json"

var (
	toolNamePattern    = regexp.MustCompile(`^[\w-]{1,64}$`)
	notInToolName      = regexp.MustCompile(`[^\w-]`)
	headerNamePattern  = regexp.MustCompile("^[\\w!#$%&'*+.^`|~-]+$")
	headerValuePattern = regexp.MustCompile(`^[^\x00\r\n]*$`)
	contentHeader      = regexp.MustCompile(`(?i)^content-(type|length)$`)

	bodyMethods = []string{"POST", "PUT", "PATCH"}
	callMethods = []string{"GET", "POST", "PUT", "PATCH", "DELETE"}
)

// field is a field that a definition file may have.
type field struct {
	expected string
	fits     func(json.RawMessage) bool
}

func isText(raw json.RawMessage) bool {
	_, ok := asText(raw)
	return ok
}

func isObject(raw json.RawMessage) bool {
	_, ok := asObject(raw)
	return ok
}

func isSchema(raw json.RawMessage) bool {
	return isBool(raw) || isObject(raw)
}

func isObjectSchema(raw json.RawMessage) bool {
	schema, ok := asObject(raw)
	if !ok {
		return false
	}
	if kind, _ := asText(schema.values["type"]); kind != "object" {
		return false
	}
	if schema.has("properties") {
		properties, ok := asObject(schema.values["properties"])
		if !ok {
			return false
		}
		for _, name := range properties.names {
			if !isSchema(properties.values[name]) {
				return false
			}
		}
	}
	if schema.has("required") {
		required, ok := asList(schema.values["required"])
		return ok && !slices.ContainsFunc(required, func(raw json.RawMessage) bool { return !isText(raw) })
	}
	return true
}

func textLike(pattern *regexp.Regexp) func(json.RawMessage) bool {
	return func(raw json.RawMessage) bool {
		text, ok := asText(raw)
		return ok && pattern.MatchString(text)
	}
}

const defaultValues = `"include" or "exclude"`

var (
	directoryFields = map[string]field{"tools": {"an object", isObject}}
	rootFields      = map[string]field{
		"default":      {defaultValues, textLike(regexp.MustCompile(`^(include|exclude)$`))},
		"name":         {"text", isText},
		"instructions": {"text", isText},
		"tools":        directoryFields["tools"],
	}
	entryFields = map[string]field{
		"name":        {"1 to 64 of A-Z a-z 0-9 _ -", textLike(toolNamePattern)},
		"title":       {"text", isText},
		"description": {"text", isText},
		"path":        {`a JSON Schema with "type": "object"`, isObjectSchema},
		"query": {`a JSON Schema with "type": "object", or false`, func(raw json.RawMessage) bool {
			return string(raw) == "false" || isObjectSchema(raw)
		}},
		"headers":     {`a JSON Schema with "type": "object"`, isObjectSchema},
		"body":        {"a JSON Schema, true or false", isSchema},
		"contentType": {"a content type", textLike(headerValuePattern)},
		"method": {"an HTTP method", func(raw json.RawMessage) bool {
			method, _ := asText(raw)
			return httpMethods[method]
		}},
		"annotations": {"an object", isObject},
	}
)

func checkFields(o *object, fields map[string]field, where string) error {
	for _, name := range o.names {
		f, known := fields[name]
		if !known {
			return fmt.Errorf(`%sunknown field "%s"`, where, name)
		}
		if !f.fits(o.values[name]) {
			return fmt.Errorf(`%s"%s" must be %s`, where, name, f.expected)
		}
	}
	return nil
}

func isMethodFile(path string) bool {
	return httpMethods[strings.ToUpper(filepath.Base(path))]
}

// paramsOf lists the parameter names in a pattern.
func paramsOf(pattern string) []string {
	var names []string
	for _, seg := range splitSegments(pattern) {
		if name, ok := strings.CutPrefix(seg, ":"); ok && !slices.Contains(names, name) {
			names = append(names, name)
		}
	}
	return names
}

// propertiesOf returns the properties of the schema that entry has in a field.
func propertiesOf(entry *object, name string) *object {
	if schema, ok := asObject(entry.values[name]); ok {
		if properties, ok := asObject(schema.values["properties"]); ok {
			return properties
		}
	}
	return newObject()
}

// definitionAt returns the definition file directly in directory, or "". An
// executable one is a handler (§2.1).
func definitionAt(directory string) string {
	path := filepath.Join(directory, definitionName)
	info, err := os.Stat(path)
	if errors.Is(err, fs.ErrNotExist) || err == nil && (!info.Mode().IsRegular() || info.Mode()&0111 != 0) {
		return ""
	}
	return path
}

// readDefinition returns what the file says, or why it is invalid (§5.1).
func (s *server) readDefinition(path string, routes []route) (*object, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	data = bytes.TrimPrefix(data, []byte("\xef\xbb\xbf"))
	if !utf8.Valid(data) {
		return nil, errors.New("it is not valid UTF-8")
	}
	var raw json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil, err
	}
	content, ok := asObject(raw)
	if !ok {
		return nil, errors.New("it must hold one JSON object")
	}

	directory := filepath.Dir(path)
	fields := directoryFields
	if directory == s.routeDir {
		fields = rootFields
		if !content.has("default") {
			return nil, fmt.Errorf(`"default" must be %s`, defaultValues)
		}
	}
	if err := checkFields(content, fields, ""); err != nil || !content.has("tools") {
		return content, err
	}
	files, err := os.ReadDir(directory)
	if err != nil {
		return nil, err
	}
	tools, _ := asObject(content.values["tools"])
	for _, key := range tools.names {
		if err := s.checkEntry(directory, key, tools.values[key], files, routes); err != nil {
			return nil, err
		}
	}
	return content, nil
}

func (s *server) checkEntry(directory, key string, raw json.RawMessage, files []fs.DirEntry, routes []route) error {
	where := fmt.Sprintf(`tools: "%s": `, key)
	if !slices.ContainsFunc(files, func(file fs.DirEntry) bool { return file.Name() == key }) {
		return errors.New(where + "there is no such file here")
	}
	path := filepath.Join(directory, key)
	info, err := os.Stat(path)
	if err != nil {
		return fmt.Errorf("%s%w", where, err)
	}
	if !info.Mode().IsRegular() || !isMethodFile(path) && info.Mode()&0111 == 0 {
		return errors.New(where + "this is not a handler")
	}
	if isBool(raw) {
		return nil
	}
	entry, ok := asObject(raw)
	if !ok {
		return errors.New(where + "must be true, false or an object")
	}
	if err := checkFields(entry, entryFields, where); err != nil {
		return err
	}
	if entry.has("method") && isMethodFile(path) {
		return errors.New(where + `"method" is only for a handler of all methods`)
	}
	// A handler added since startup has no route yet.
	pattern, _ := filepath.Rel(s.routeDir, path)
	pattern = filepath.ToSlash(pattern)
	if i := slices.IndexFunc(routes, func(r route) bool { return r.path == path }); i >= 0 {
		pattern = routes[i].pattern
	}
	for _, name := range propertiesOf(entry, "path").names {
		if !slices.Contains(paramsOf(pattern), name) {
			return fmt.Errorf(`%s"path" has "%s", which is no parameter of %s`, where, name, pattern)
		}
	}
	for _, name := range propertiesOf(entry, "headers").names {
		if contentHeader.MatchString(name) {
			return fmt.Errorf(`%s"headers" cannot have %s`, where, name)
		}
	}
	return nil
}

// tool is a route as MCP offers it. Its method is "" when a call may choose it.
type tool struct {
	route
	name        string
	label       string
	contentType string
	groups      []string // the arguments offered, and those required
	required    []string
	definition  *object
}

// toolName derives a name from the route (§3).
func toolName(r route) string {
	var parts []string
	if r.method != "*" {
		parts = append(parts, strings.ToLower(r.method))
	}
	for _, seg := range splitSegments(r.pattern) {
		if name, ok := strings.CutPrefix(seg, ":"); ok {
			seg = "by_" + name
		}
		parts = append(parts, seg)
	}
	return notInToolName.ReplaceAllString(strings.Join(parts, "_"), "_")
}

// newTool describes a route; entry has what its definition file says about it (§3, §4.1).
func newTool(r route, entry *object) *tool {
	t := &tool{route: r, name: toolName(r), label: r.method + " " + r.pattern}
	description := t.label
	if r.method == "*" {
		description = r.pattern
		t.method, _ = asText(entry.values["method"])
	}
	if name, ok := asText(entry.values["name"]); ok {
		t.name = name
	}
	if text, ok := asText(entry.values["description"]); ok {
		description = text
	}
	t.contentType, _ = asText(entry.values["contentType"])

	properties := newObject()
	offer := func(group string, schema any, required bool) {
		properties.set(group, schema)
		t.groups = append(t.groups, group)
		if required {
			t.required = append(t.required, group)
		}
	}
	// A group with a schema of its own is required when something in it is.
	offerWritten := func(group string) {
		schema, _ := asObject(entry.values[group])
		required, _ := asList(schema.values["required"])
		offer(group, schema, len(required) > 0)
	}

	if params := paramsOf(r.pattern); len(params) > 0 {
		schema, ok := asObject(entry.values["path"])
		if !ok {
			schema = newObject()
			schema.set("type", "object")
		}
		written := propertiesOf(entry, "path")
		all := newObject()
		for _, name := range params {
			all.set(name, map[string]string{"type": "string"})
			if written.has(name) {
				all.set(name, written.values[name])
			}
		}
		schema.set("properties", all)
		schema.set("required", params)
		schema.set("additionalProperties", false)
		offer("path", schema, true)
	}
	if !entry.has("query") {
		offer("query", map[string]string{"type": "object"}, false)
	} else if isObject(entry.values["query"]) {
		offerWritten("query")
	}
	if entry.has("headers") {
		offerWritten("headers")
	}
	body := string(entry.values["body"])
	switch {
	case body == "true" || body == "" && (t.method == "" || slices.Contains(bodyMethods, t.method)):
		offer("body", map[string]string{
			"description": "The request body. Text is sent as it is, and any other value as JSON.",
		}, false)
	case body != "" && body != "false":
		offer("body", entry.values["body"], true)
	}
	if t.method == "" {
		offer("method", map[string]any{
			"type": "string", "enum": callMethods, "description": "Default: POST with a body, and GET without.",
		}, false)
	}

	input := newObject()
	input.set("type", "object")
	input.set("properties", properties)
	if len(t.required) > 0 {
		input.set("required", t.required)
	}
	input.set("additionalProperties", false)

	t.definition = newObject()
	t.definition.set("name", t.name)
	if entry.has("title") {
		t.definition.set("title", entry.values["title"])
	}
	t.definition.set("description", description)
	t.definition.set("inputSchema", input)
	if entry.has("annotations") {
		t.definition.set("annotations", entry.values["annotations"])
	}
	return t
}

// toolSet has the tools as the definition files describe them. Its root is nil
// when MCP is off or the root file is invalid, and only then rootProblem is set.
type toolSet struct {
	root        *object
	rootProblem string
	tools       []*tool
	invalid     []string // a line for each invalid file
	leftOut     []string // a line for each name that does not work
}

func (s *server) loadTools() *toolSet {
	type loaded struct {
		content *object
		tools   *object
		problem string
	}
	routes := s.root.routes()
	set := &toolSet{}
	files := map[string]loaded{}
	load := func(directory string) loaded {
		found, ok := files[directory]
		if ok {
			return found
		}
		found.tools = newObject()
		if path := definitionAt(directory); path != "" {
			content, err := s.readDefinition(path, routes)
			if err != nil {
				found.problem = fmt.Sprintf("%s: %v", path, err)
				set.invalid = append(set.invalid, found.problem)
			} else {
				found.content = content
				if tools, ok := asObject(content.values["tools"]); ok {
					found.tools = tools
				}
			}
		}
		files[directory] = found
		return found
	}

	root := load(s.routeDir)
	set.root, set.rootProblem = root.content, root.problem
	if root.content == nil && root.problem == "" {
		return set
	}
	named := map[string][]*tool{}
	var names []string
	for _, r := range routes {
		found := load(filepath.Dir(r.path))
		if found.problem != "" || set.root == nil {
			continue
		}
		entry := newObject()
		written := found.tools.values[filepath.Base(r.path)]
		if written == nil {
			fallback, _ := asText(set.root.values["default"])
			if fallback != "include" || r.method == "HEAD" || r.method == "OPTIONS" {
				continue
			}
		} else if string(written) == "false" {
			continue
		} else if isObject(written) {
			entry, _ = asObject(written)
		}
		t := newTool(r, entry)
		set.tools = append(set.tools, t)
		if named[t.name] == nil {
			names = append(names, t.name)
		}
		named[t.name] = append(named[t.name], t)
	}
	for _, name := range names {
		why := ""
		if !toolNamePattern.MatchString(name) {
			why = "is too long"
		} else if len(named[name]) > 1 {
			why = "is not unique"
		} else {
			continue
		}
		var labels []string
		for _, t := range named[name] {
			labels = append(labels, t.label)
		}
		set.leftOut = append(set.leftOut,
			fmt.Sprintf("tool name %s %s, so MCP leaves out: %s", name, why, strings.Join(labels, ", ")))
		set.tools = slices.DeleteFunc(set.tools, func(t *tool) bool { return t.name == name })
	}
	return set
}

// currentTools is loadTools, with each problem logged when it appears.
func (s *server) currentTools() *toolSet {
	s.mcpMu.Lock()
	defer s.mcpMu.Unlock()
	set := s.loadTools()
	problems := slices.Concat(set.invalid, set.leftOut)
	for _, problem := range problems {
		if !slices.Contains(s.mcpProblems, problem) {
			log.Printf("mcp: %s", problem)
		}
	}
	s.mcpProblems = problems
	return set
}

// startMcp logs the tools, and reports whether MCP is on (§5.2).
func (s *server) startMcp() (bool, error) {
	set := s.currentTools()
	if len(set.invalid) > 0 {
		return false, fmt.Errorf("invalid MCP definitions, listed above: %d", len(set.invalid))
	}
	for _, t := range set.tools {
		// Not log.Print: the specification has the whole line.
		fmt.Fprintf(os.Stderr, "MCP  %s  →  %s\n", t.name, t.label)
	}
	return set.root != nil, nil
}

// ---------------------------------------------------------------------------
// MCP calls (spec/MCP.md §4)
// ---------------------------------------------------------------------------

// captured takes what a handler or file answers, in place of an HTTP response.
type captured struct {
	header   http.Header
	status   int
	body     bytes.Buffer
	headOnly bool
}

func (c *captured) Header() http.Header { return c.header }

func (c *captured) WriteHeader(status int) {
	if c.status == 0 {
		c.status = status
	}
}

func (c *captured) Write(data []byte) (int, error) {
	c.WriteHeader(200)
	if c.headOnly {
		return len(data), nil
	}
	return c.body.Write(data)
}

// equivalentRequest builds the request that a call stands for (§4.2), or says
// which argument does not fit (§4.3). The carrier is the request that brought the
// MCP message; over stdio it is empty.
func equivalentRequest(t *tool, given *object, carrier *http.Request) (*http.Request, error) {
	for _, name := range given.names {
		if !slices.Contains(t.groups, name) {
			return nil, fmt.Errorf("unknown argument %s; expected one of: %s", name, strings.Join(t.groups, ", "))
		}
	}
	groups := map[string]*object{}
	for _, name := range []string{"path", "query", "headers"} {
		groups[name] = newObject()
		if given.has(name) {
			group, ok := asObject(given.values[name])
			if !ok {
				return nil, fmt.Errorf("%s must be an object", name)
			}
			groups[name] = group
		}
	}

	params := paramsOf(t.pattern)
	for _, name := range groups["path"].names {
		if !slices.Contains(params, name) {
			return nil, fmt.Errorf("unknown parameter path.%s", name)
		}
	}
	target := ""
	for _, seg := range splitSegments(t.pattern) {
		if name, ok := strings.CutPrefix(seg, ":"); ok {
			if !groups["path"].has(name) {
				return nil, fmt.Errorf("path.%s is required", name)
			}
			if seg, ok = asScalar(groups["path"].values[name]); !ok {
				return nil, fmt.Errorf("path.%s must be text, a number or a boolean", name)
			}
			if _, ok := requestSegments(url.PathEscape(seg)); !ok || seg == "" || seg == "." {
				return nil, fmt.Errorf("path.%s is not a usable path segment", name)
			}
		}
		target += "/" + url.PathEscape(seg)
	}
	if target == "" {
		target = "/"
	}
	for _, name := range t.required {
		if !given.has(name) {
			return nil, fmt.Errorf("%s is required", name)
		}
	}

	separator := "?"
	for _, name := range groups["query"].names {
		values, ok := asList(groups["query"].values[name])
		if !ok {
			values = []json.RawMessage{groups["query"].values[name]}
		}
		for _, raw := range values {
			value, ok := asScalar(raw)
			if !ok {
				return nil, fmt.Errorf("query.%s must be text, a number, a boolean or an array of these", name)
			}
			target += separator + queryEscape(name) + "=" + queryEscape(value)
			separator = "&"
		}
	}

	header := http.Header{}
	for _, name := range groups["headers"].names {
		if !headerNamePattern.MatchString(name) || contentHeader.MatchString(name) {
			return nil, fmt.Errorf("headers.%s is not allowed", name)
		}
		value, ok := asScalar(groups["headers"].values[name])
		if !ok || !headerValuePattern.MatchString(value) {
			return nil, fmt.Errorf("headers.%s must be one line of text, a number or a boolean", name)
		}
		header.Set(name, value)
	}

	var body []byte
	method := "GET"
	if given.has("body") {
		method = "POST"
		body = given.values["body"]
		contentType := "application/json"
		if text, ok := asText(body); ok {
			body = []byte(text)
			contentType = "text/plain; charset=utf-8"
		}
		if t.contentType != "" {
			contentType = t.contentType
		}
		header.Set("Content-Type", contentType)
		header.Set("Content-Length", strconv.Itoa(len(body)))
	}
	if given.has("method") {
		method, _ = asText(given.values["method"])
		if !slices.Contains(callMethods, method) {
			return nil, fmt.Errorf("method must be one of %s", strings.Join(callMethods, ", "))
		}
	}
	if t.method != "" {
		method = t.method
	}

	r, err := http.NewRequestWithContext(carrier.Context(), method, target, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	r.RequestURI = target
	r.Header = header
	r.Host = carrier.Host
	r.RemoteAddr = carrier.RemoteAddr
	return r, nil
}

func queryEscape(text string) string {
	return strings.ReplaceAll(url.QueryEscape(text), "+", "%20")
}

// contentOf is the one content item of a result (§4.4).
func contentOf(response *captured, path string) map[string]any {
	body := response.body.Bytes()
	if utf8.Valid(body) {
		return map[string]any{"type": "text", "text": string(body)}
	}
	mimeType, _, _ := strings.Cut(response.header.Get("Content-Type"), ";")
	kind, _, _ := strings.Cut(mimeType, "/")
	if kind == "image" || kind == "audio" {
		return map[string]any{"type": kind, "data": body, "mimeType": mimeType}
	}
	// Handler output is labelled JSON whatever it is, and JSON would have been text.
	if mimeType == "application/json" {
		mimeType = "application/octet-stream"
	}
	return map[string]any{
		"type":     "resource",
		"resource": map[string]any{"uri": "fsrouter:" + path, "mimeType": mimeType, "blob": body},
	}
}

// callTool runs the tool's handler as its equivalent request would.
func (s *server) callTool(t *tool, given *object, carrier *http.Request) map[string]any {
	start := time.Now()
	r, err := equivalentRequest(t, given, carrier)
	if err != nil {
		text := toJSON(map[string]string{"error": "invalid_arguments", "message": err.Error()})
		return map[string]any{
			"content": []any{map[string]any{"type": "text", "text": string(text)}},
			"isError": true,
		}
	}
	w := &captured{header: http.Header{}, headOnly: r.Method == "HEAD"}
	segs, _ := requestSegments(r.URL.EscapedPath())
	nd, params := s.root.match(segs)
	// A literal segment can win over the tool's parameter; then this is another handler's URL.
	if nd == nil || nd.handler(r.Method) != t.path {
		w.WriteHeader(404)
		w.Write(toJSON(map[string]string{"error": "not_found", "path": r.URL.Path}))
	} else {
		s.handle(w, r, t.path, params)
	}
	w.WriteHeader(200) // for a file that is empty
	log.Printf("mcp: %s %s → %d (%v)", r.Method, r.URL.Path, w.status, time.Since(start))
	return map[string]any{
		"content": []any{contentOf(w, r.URL.EscapedPath())},
		"isError": w.status >= 400,
		"_meta":   map[string]any{"fsrouter/status": w.status},
	}
}

// ---------------------------------------------------------------------------
// MCP messages (spec/MCP.md §6)
// ---------------------------------------------------------------------------

const (
	mcpVersion = "1.0.0"
	revision   = "2026-07-28"
	metaPrefix = "io.modelcontextprotocol/"
)

var (
	earlierRevisions = []string{"2025-11-25", "2025-06-18"}
	revisions        = append([]string{revision}, earlierRevisions...)
)

// rpcError is an error to answer with: code is JSON-RPC's, status HTTP's.
type rpcError struct {
	code    int
	message string
	status  int
	data    any
}

// rpcMessage is a request, or a notification when its id is nil.
type rpcMessage struct {
	id     any // string or json.Number
	method string
	params *object
}

func parseMessage(data []byte) (rpcMessage, *rpcError) {
	if !utf8.Valid(data) || !json.Valid(data) {
		return rpcMessage{}, &rpcError{-32700, "Parse error", 400, nil}
	}
	invalid := &rpcError{-32600, "Invalid request: expected one JSON-RPC request or notification", 400, nil}
	o, ok := asObject(data)
	if !ok {
		return rpcMessage{}, invalid
	}
	message := rpcMessage{params: newObject()}
	version, _ := asText(o.values["jsonrpc"])
	message.method, ok = asText(o.values["method"])
	if version != "2.0" || !ok {
		return rpcMessage{}, invalid
	}
	if o.has("params") {
		if message.params, ok = asObject(o.values["params"]); !ok {
			return rpcMessage{}, invalid
		}
	}
	if o.has("id") {
		if message.id = asID(o.values["id"]); message.id == nil {
			return rpcMessage{}, invalid
		}
	}
	return message, nil
}

// asID returns a string or an integer, or nil for anything else.
func asID(raw json.RawMessage) any {
	if text, ok := asText(raw); ok {
		return text
	}
	var number json.Number
	if json.Unmarshal(raw, &number) == nil {
		if value, err := number.Float64(); err == nil && value == math.Trunc(value) {
			return number
		}
	}
	return nil
}

func (m rpcMessage) reply(result any, failed *rpcError) json.RawMessage {
	answer := map[string]any{"jsonrpc": "2.0"}
	if m.id != nil {
		answer["id"] = m.id
	}
	if failed == nil {
		answer["result"] = result
	} else {
		report := map[string]any{"code": failed.code, "message": failed.message}
		if failed.data != nil {
			report["data"] = failed.data
		}
		answer["error"] = report
	}
	return toJSON(answer)
}

// meta returns a value from the message's metadata, or nil.
func (m rpcMessage) meta(name string) json.RawMessage {
	if meta, ok := asObject(m.params.values["_meta"]); ok {
		return meta.values[metaPrefix+name]
	}
	return nil
}

func unsupported(version any) *rpcError {
	return &rpcError{-32022, "Unsupported protocol version", 400,
		map[string]any{"supported": revisions, "requested": version}}
}

// checkMeta looks for the metadata that revision 2026-07-28 wants in each request.
func (m rpcMessage) checkMeta() *rpcError {
	version := m.meta("protocolVersion")
	if version == nil {
		return &rpcError{-32602, fmt.Sprintf("Missing _meta %sprotocolVersion. Supported: %s",
			metaPrefix, strings.Join(revisions, ", ")), 400, nil}
	}
	if text, _ := asText(version); !slices.Contains(revisions, text) {
		return unsupported(version)
	}
	if !isObject(m.meta("clientCapabilities")) {
		return &rpcError{-32602, "Missing _meta " + metaPrefix + "clientCapabilities", 400, nil}
	}
	return nil
}

// checkHeaders compares the headers that revision 2026-07-28 wants with the message.
func (m rpcMessage) checkHeaders(header http.Header) *rpcError {
	expected := []struct {
		name  string
		value json.RawMessage
	}{
		{"MCP-Protocol-Version", m.meta("protocolVersion")},
		{"Mcp-Method", toJSON(m.method)},
		{"Mcp-Name", m.params.values["name"]},
	}
	for _, each := range expected {
		if each.name == "Mcp-Name" && m.method != "tools/call" {
			continue
		}
		if len(header.Values(each.name)) == 0 {
			return &rpcError{-32020, "Header mismatch: " + each.name + " is missing", 400, nil}
		}
		given := header.Get(each.name)
		if value, ok := asText(each.value); each.value != nil && (!ok || unwrapHeader(given) != value) {
			return &rpcError{-32020, fmt.Sprintf("Header mismatch: %s '%s' does not match the body", each.name, given), 400, nil}
		}
	}
	return nil
}

// unwrapHeader decodes a value that a header can hold only when it is encoded.
func unwrapHeader(value string) string {
	if encoded, ok := strings.CutPrefix(value, "=?base64?"); ok {
		if encoded, ok = strings.CutSuffix(encoded, "?="); ok {
			if decoded, err := base64.StdEncoding.DecodeString(encoded); err == nil {
				return string(decoded)
			}
		}
	}
	return value
}

// answer gives the result for one request. earlier is for a client that opened
// with initialize.
func (s *server) answer(m rpcMessage, earlier bool, carrier *http.Request) (any, *rpcError) {
	set := s.currentTools()
	name, instructions := "fsrouter", singleUser
	if set.root != nil {
		if text, ok := asText(set.root.values["name"]); ok {
			name = text
		}
		if text, _ := asText(set.root.values["instructions"]); text != "" {
			instructions += "\n\n" + text
		}
	}
	serverInfo := map[string]string{"name": name, "version": mcpVersion}
	capabilities := map[string]any{"tools": map[string]any{}}
	complete := func(result map[string]any) map[string]any {
		meta, ok := result["_meta"].(map[string]any)
		if !ok {
			meta = map[string]any{}
			result["_meta"] = meta
		}
		meta[metaPrefix+"serverInfo"] = serverInfo
		result["resultType"] = "complete"
		return result
	}

	switch {
	case m.method == "server/discover":
		return complete(map[string]any{
			"supportedVersions": revisions, "capabilities": capabilities, "instructions": instructions,
			"ttlMs": 0, "cacheScope": "private",
		}), nil
	case earlier && m.method == "initialize":
		version, _ := asText(m.params.values["protocolVersion"])
		if !slices.Contains(earlierRevisions, version) {
			version = earlierRevisions[0]
		}
		return map[string]any{
			"protocolVersion": version, "capabilities": capabilities,
			"serverInfo": serverInfo, "instructions": instructions,
		}, nil
	case earlier && m.method == "ping":
		return map[string]any{}, nil
	case m.method != "tools/list" && m.method != "tools/call":
		status := 404
		if earlier {
			status = 200
		}
		return nil, &rpcError{-32601, "Method not found: " + m.method, status, nil}
	case set.rootProblem != "":
		return nil, &rpcError{-32603, set.rootProblem, 200, nil}
	case set.root == nil:
		return nil, &rpcError{-32603, "there is no " + filepath.Join(s.routeDir, definitionName), 200, nil}
	case m.method == "tools/list":
		definitions := []*object{}
		for _, t := range set.tools {
			definitions = append(definitions, t.definition)
		}
		return complete(map[string]any{"tools": definitions, "ttlMs": 0, "cacheScope": "private"}), nil
	}

	called, ok := asText(m.params.values["name"])
	if !ok {
		return nil, &rpcError{-32602, "Invalid params: name must be text", 200, nil}
	}
	given := newObject()
	if m.params.has("arguments") {
		if given, ok = asObject(m.params.values["arguments"]); !ok {
			return nil, &rpcError{-32602, "Invalid params: arguments must be an object", 200, nil}
		}
	}
	i := slices.IndexFunc(set.tools, func(t *tool) bool { return t.name == called })
	if i < 0 {
		return nil, &rpcError{-32602, "Unknown tool: " + called, 200, nil}
	}
	return complete(s.callTool(set.tools[i], given, carrier)), nil
}

// ---------------------------------------------------------------------------
// MCP transports (spec/MCP.md §7)
// ---------------------------------------------------------------------------

// serveMcp answers a request for /mcp.json. It returns 0, and writes nothing,
// for one to handle as without MCP.
func (s *server) serveMcp(w http.ResponseWriter, r *http.Request) int {
	if definitionAt(s.routeDir) == "" {
		return 0
	}
	stream := strings.Contains(strings.ToLower(r.Header.Get("Accept")), "text/event-stream")
	switch {
	case r.Method == "POST":
		return s.servePost(w, r)
	case r.Method == "DELETE" || r.Method == "GET" && stream:
		w.Header().Set("Allow", "GET, POST")
		writeJSON(w, 405, `{"error":"method_not_allowed","allow":["GET","POST"]}`)
		return 405
	}
	return 0
}

func (s *server) servePost(w http.ResponseWriter, r *http.Request) int {
	var m rpcMessage
	var result any
	failed := func() *rpcError {
		if origin := r.Header.Values("Origin"); len(origin) > 0 && !localOrigin(origin[0]) {
			return &rpcError{-32600, "Origin is not on this computer", 403, nil}
		}
		data, err := io.ReadAll(r.Body)
		if err != nil {
			return &rpcError{-32700, "The request could not be read", 400, nil}
		}
		var failed *rpcError
		if m, failed = parseMessage(data); failed != nil || m.id == nil {
			return failed
		}
		version := r.Header.Get("MCP-Protocol-Version")
		modern := m.meta("protocolVersion") != nil
		earlier := !modern && (m.method == "initialize" || slices.Contains(earlierRevisions, version))
		carrier := r
		if earlier {
			// For these clients a lost connection does not mean that the call is cancelled.
			carrier = r.WithContext(context.WithoutCancel(r.Context()))
		} else {
			if !modern && version != "" && !slices.Contains(revisions, version) {
				return unsupported(version)
			}
			if failed := m.checkHeaders(r.Header); failed != nil {
				return failed
			}
			if failed := m.checkMeta(); failed != nil {
				return failed
			}
		}
		result, failed = s.answer(m, earlier, carrier)
		return failed
	}()

	status := 200
	if failed != nil {
		status = failed.status
	} else if m.id == nil {
		w.WriteHeader(202)
		return 202
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(m.reply(result, failed))
	return status
}

// localOrigin reports whether a page at this Origin is on this computer.
func localOrigin(origin string) bool {
	u, err := url.Parse(origin)
	if err != nil {
		return false
	}
	host := strings.ToLower(u.Hostname())
	return host == "localhost" || net.ParseIP(host).IsLoopback()
}

// serveStdio speaks MCP on in and out until in ends or a signal comes.
func (s *server) serveStdio(in io.Reader, out io.Writer) {
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)
	// The client may leave before it has read everything, which would end this
	// process and leave its handlers running.
	signal.Notify(make(chan os.Signal, 1), syscall.SIGPIPE)

	lines := make(chan []byte)
	go func() {
		defer close(lines)
		reader := bufio.NewReader(in)
		for {
			line, err := reader.ReadBytes('\n')
			if len(bytes.TrimSpace(line)) > 0 {
				lines <- line
			}
			if err != nil {
				if err != io.EOF {
					log.Printf("error: mcp: %v", err)
				}
				return
			}
		}
	}()

	var writing sync.Mutex
	write := func(message json.RawMessage) {
		writing.Lock()
		defer writing.Unlock()
		out.Write(append(message, '\n'))
	}

	all, killAll := context.WithCancel(context.Background())
	defer killAll()
	var calls sync.WaitGroup
	var running sync.Map // request id → *context.CancelFunc
	opened := false
	handle := func(line []byte) {
		m, failed := parseMessage(line)
		if failed != nil {
			write(m.reply(nil, failed))
			return
		}
		if m.id == nil {
			if m.method == "notifications/cancelled" {
				if cancel, ok := running.Load(asID(m.params.values["requestId"])); ok {
					(*cancel.(*context.CancelFunc))()
				}
			}
			return
		}
		opened = opened || m.method == "initialize"
		earlier := opened && m.meta("protocolVersion") == nil
		ctx, cancel := context.WithCancel(all)
		running.Store(m.id, &cancel)
		calls.Add(1)
		go func() {
			defer calls.Done()
			defer cancel()
			defer running.CompareAndDelete(m.id, &cancel)
			var result any
			var failed *rpcError
			if !earlier {
				failed = m.checkMeta()
			}
			if failed == nil {
				result, failed = s.answer(m, earlier, (&http.Request{}).WithContext(ctx))
			}
			if ctx.Err() == nil {
				write(m.reply(result, failed))
			}
		}()
	}

	for open := true; open; {
		select {
		case line, ok := <-lines:
			if open = ok; ok {
				handle(line)
			}
		case <-stop:
			open = false
		}
	}

	log.Println("shutting down...")
	done := make(chan struct{})
	go func() {
		calls.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		killAll()
		// Not for long: a client that does not read can hold up an answer.
		select {
		case <-done:
		case <-time.After(time.Second):
		}
	}
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

func main() {
	routeDir := envOr("ROUTE_DIR", "./routes")
	addr := envOr("LISTEN_ADDR", "127.0.0.1:8080")
	timeoutSec, _ := strconv.Atoi(envOr("COMMAND_TIMEOUT", "30"))
	if timeoutSec <= 0 {
		timeoutSec = 30
	}

	stdio := os.Getenv("MCP_STDIO")
	if stdio != "" && stdio != "0" && stdio != "1" {
		log.Fatalf("invalid MCP_STDIO: %s", stdio)
	}

	root := newNode()
	if err := buildTree(root, routeDir); err != nil {
		log.Fatalf("failed to scan %s: %v", routeDir, err)
	}

	log.Printf("routes from %s:", routeDir)
	printRoutes(root.routes())

	handler := &server{
		root:     root,
		timeout:  time.Duration(timeoutSec) * time.Second,
		routeDir: func() string { abs, _ := filepath.Abs(routeDir); return abs }(),
	}
	mcpOn, err := handler.startMcp()
	if err != nil {
		log.Fatal(err)
	}

	if stdio == "1" {
		if !mcpOn {
			log.Fatalf("MCP_STDIO needs %s", filepath.Join(handler.routeDir, definitionName))
		}
		log.Print("speaking MCP on stdin and stdout")
		log.Print(singleUser)
		handler.serveStdio(os.Stdin, os.Stdout)
		return
	}

	srv := &http.Server{
		Addr:         addr,
		Handler:      handler,
		ReadTimeout:  10 * time.Second,
		WriteTimeout: time.Duration(timeoutSec+5) * time.Second,
	}

	// Graceful shutdown on SIGINT/SIGTERM.
	done := make(chan os.Signal, 1)
	signal.Notify(done, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-done
		log.Println("shutting down...")
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		srv.Shutdown(ctx)
	}()

	log.Printf("listening on %s (timeout %ds)", addr, timeoutSec)
	log.Print(singleUser)
	if !strings.HasPrefix(addr, "127.") && !strings.HasPrefix(addr, "localhost:") && !strings.HasPrefix(addr, "[::1]:") {
		log.Printf("LISTEN_ADDR=%s also lets other computers in, which fsrouter is not meant for. Use 127.0.0.1.", addr)
	}
	if err := srv.ListenAndServe(); err != http.ErrServerClosed {
		log.Fatal(err)
	}
}
