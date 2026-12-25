#!/usr/bin/env ruby
require 'json'
require 'find'
require 'open3'
require 'timeout'
require 'uri'
require 'webrick'

# File names, definition files and logs are UTF-8 whatever the locale is.
Encoding.default_external = Encoding::UTF_8

HTTP_METHODS = %w[GET HEAD POST PUT DELETE PATCH OPTIONS].freeze

class Node
  attr_accessor :literal, :param, :param_name, :handlers, :implicit_handler

  def initialize(param_name = '')
    @literal = {}
    @param = nil
    @param_name = param_name
    @handlers = {}
    @implicit_handler = nil
  end

  def match(segs)
    params = {}
    cur = self
    segs.each do |seg|
      if cur.literal.key?(seg)
        cur = cur.literal[seg]
      elsif cur.param
        params[cur.param.param_name] = seg
        cur = cur.param
      else
        return [nil, nil]
      end
    end
    [cur, params]
  end
end

def normalize_request_path(path)
  collapsed = path.gsub(%r{/+}, '/')
  collapsed = '/' if collapsed.empty?
  trimmed = collapsed == '/' ? collapsed : collapsed.sub(%r{/$}, '')
  segs = []
  trimmed.split('/').each do |segment|
    next if segment.empty?
    decoded = URI::DEFAULT_PARSER.unescape(segment).dup.force_encoding(Encoding::UTF_8)
    # An encoded separator can hide a ".." inside one segment.
    raise ArgumentError, 'invalid path' if decoded.include?("\0") || decoded.split(%r{[/\\]}).include?('..')
    segs << decoded
  end
  segs
end

def handler_of(node, method)
  return nil if node.nil?

  node.handlers[method] || (node.handlers['GET'] if method == 'HEAD') || node.implicit_handler
end

def is_executable(path)
  File.file?(path) && File.executable?(path)
end

def join_prefix(prefix, seg)
  prefix.empty? ? seg : "#{prefix}/#{seg}"
end

def build_tree(route_dir)
  abs_dir = File.realpath(route_dir)
  root = Node.new

  Find.find(abs_dir) do |path|
    next if File.directory?(path)

    method = File.basename(path).upcase
    if HTTP_METHODS.include?(method)
      rel_dir = File.dirname(path).delete_prefix(abs_dir)
      segs = rel_dir.split('/').reject(&:empty?)
      cur = root
      segs.each do |seg|
        if seg.start_with?(':')
          cur.param ||= Node.new(seg[1..-1])
          cur = cur.param
        else
          cur.literal[seg] ||= Node.new
          cur = cur.literal[seg]
        end
      end
      cur.handlers[method] = path
    elsif is_executable(path)
      rel = path.delete_prefix(abs_dir).split('/').reject(&:empty?)
      cur = root
      rel.each do |seg|
        if seg.start_with?(':')
          cur.param ||= Node.new(seg[1..-1])
          cur = cur.param
        else
          cur.literal[seg] ||= Node.new
          cur = cur.literal[seg]
        end
      end
      cur.implicit_handler = path
    end
  end

  root
end

def collect_routes(node, prefix, items)
  route = prefix.empty? ? '/' : "/#{prefix}"
  node.handlers.each do |method, path|
    tag = begin
      is_executable(path) ? 'exec' : 'static'
    rescue StandardError
      'unknown'
    end
    items << [route, method, path, tag]
  end
  if node.implicit_handler
    items << [route, '*', node.implicit_handler, 'exec']
  end
  node.literal.keys.sort.each do |seg|
    collect_routes(node.literal[seg], join_prefix(prefix, seg), items)
  end
  collect_routes(node.param, join_prefix(prefix, ":#{node.param.param_name}"), items) if node.param
end

def print_routes(root, route_dir)
  $stderr.puts("routes from #{route_dir}:")
  items = []
  collect_routes(root, '', items)
  items.sort_by { |item| [item[0], item[1]] }.each do |route, method, path, tag|
    $stderr.puts(format('  %-7s %-45s → %s [%s]', method, route, path, tag))
  end
  $stderr.flush
end

def env_key(value)
  value.upcase.tr('-', '_')
end

def split_host_port(value)
  return ['', ''] if value.nil? || value.empty?

  if value.start_with?('[') && value.include?(']')
    close = value.index(']')
    host = value[1...close]
    rest = value[(close + 1)..]
    return [host, rest.start_with?(':') ? rest[1..-1] : '']
  end

  if value.count(':') == 1
    host, port = value.split(':', 2)
    return [host, port]
  end

  [value, '']
end

def build_env(req, server, params)
  env = ENV.to_h
  env['REQUEST_METHOD'] = req.request_method
  env['REQUEST_URI'] = req.unparsed_uri
  env['REQUEST_PATH'] = req.path
  env['QUERY_STRING'] = req.query_string.to_s
  env['CONTENT_TYPE'] = req['content-type'].to_s
  env['CONTENT_LENGTH'] = req['content-length'].to_s
  # An MCP call over stdio has no connection to describe.
  env['REMOTE_ADDR'] = req.peeraddr ? "#{req.peeraddr[3]}:#{req.peeraddr[1]}" : ''
  env['SERVER_NAME'] = req.peeraddr ? split_host_port(req.host || server[:listen_addr])[0] : ''
  env['SERVER_PORT'] = req.peeraddr ? parse_listen_addr(server[:listen_addr])[1].to_s : ''

  params.each do |key, value|
    env["PARAM_#{env_key(key)}"] = value
  end

  seen_query = {}
  URI.decode_www_form(req.query_string.to_s).each do |key, value|
    next if seen_query[key]
    seen_query[key] = true
    env["QUERY_#{env_key(key)}"] = value
  end

  seen_headers = {}
  req.each do |key, value|
    next if seen_headers[key] || CONTENT_HEADER.match?(key)
    seen_headers[key] = true
    env["HTTP_#{key.upcase.tr('-', '_')}"] = value.to_s
  end

  env
end

def to_utf8(text)
  text.dup.force_encoding(Encoding::UTF_8).scrub
end

def exit_to_status(code)
  return 200 if code == 0
  return 400 if code == 1

  500
end

def json_response(res, req, status, payload)
  body = JSON.generate(payload, JSON_DEPTH)
  res.status = status
  res['Content-Type'] = 'application/json'
  res['Content-Length'] = body.bytesize.to_s
  res.body = req.request_method == 'HEAD' ? '' : body
end

def serve_static(req, res, handler_path)
  data = File.binread(handler_path)
  res.status = 200
  res['Content-Type'] = WEBrick::HTTPUtils.mime_type(handler_path, WEBrick::HTTPUtils::DefaultMimeTypes)
  res['Content-Length'] = data.bytesize.to_s
  res.body = req.request_method == 'HEAD' ? '' : data
  200
rescue StandardError => e
  json_response(res, req, 500, { error: 'static_read_failed', message: e.message })
  500
end

def serve_fallback_file(req, res, server_config, path)
  return execute_handler(req, res, server_config, path, {}) if is_executable(path)

  serve_static(req, res, path)
rescue StandardError => e
  json_response(res, req, 500, { error: 'handler_stat_failed', message: e.message })
  500
end

def execute_handler(req, res, server, handler_path, params)
  env = build_env(req, server, params)
  body = req.body || ''
  stdout = ''
  stderr = ''
  status = nil
  wait_thr = nil
  pid = nil

  begin
    # As a pair, because a path with a space in it would otherwise go through a shell.
    Open3.popen3(env, [handler_path, handler_path], chdir: File.dirname(handler_path)) do |stdin, out, err, thr|
      wait_thr = thr
      pid = thr.pid
      server[:cancel]&.started(thr)
      stdin.binmode
      out.binmode
      err.binmode
      # Not before reading: a handler may answer while it still reads.
      Thread.new do
        stdin.write(body)
        stdin.close
      rescue Errno::EPIPE, IOError
        # A handler may exit without reading its input.
      end
      begin
        Timeout.timeout(server[:command_timeout]) do
          stdout_reader = Thread.new { out.read }
          stderr_reader = Thread.new { err.read }
          status = thr.value
          stdout = stdout_reader.value
          stderr = stderr_reader.value
        end
      rescue Timeout::Error
        begin
          Process.kill('TERM', pid)
        rescue StandardError
        end
        begin
          Timeout.timeout(1) { thr.value }
        rescue StandardError
          begin
            Process.kill('KILL', pid)
          rescue StandardError
          end
        end
        json_response(res, req, 504, { error: 'handler_timeout', timeout_seconds: server[:command_timeout] })
        return 504
      end
    end
  rescue Errno::ENOENT, Errno::EACCES => e
    json_response(res, req, 502, { error: 'exec_failed', message: e.message })
    return 502
  end

  unless stderr.empty?
    $stderr.puts("  [handler stderr] #{to_utf8(stderr).rstrip}")
    $stderr.flush
  end

  # A handler that a signal ended has no exit status.
  exit_code = status.exitstatus || 128 + status.termsig
  body_out = stdout
  body_out = stderr if body_out.empty? && exit_code != 0 && !stderr.empty?

  res.status = exit_to_status(exit_code)
  res['Content-Type'] = 'application/json'
  res['Content-Length'] = body_out.bytesize.to_s
  res.body = req.request_method == 'HEAD' ? '' : body_out
  res.status
end

def handle_handler(req, res, server, handler_path, params)
  return serve_static(req, res, handler_path) unless is_executable(handler_path)

  execute_handler(req, res, server, handler_path, params)
rescue StandardError => e
  json_response(res, req, 500, { error: 'handler_stat_failed', message: e.message })
  500
end

def serve_filesystem_fallback(req, res, segs, route_dir_abs, server_config)
  if segs.any? { |seg| seg.include?('/') }
    json_response(res, req, 404, { error: 'not_found', path: req.path })
    return 404
  end
  fallback = File.join(route_dir_abs, *segs)
  if File.file?(fallback)
    return serve_fallback_file(req, res, server_config, fallback)
  elsif File.directory?(fallback)
    preferred = find_directory_index(fallback)
    if preferred
      return serve_fallback_file(req, res, server_config, preferred)
    end
    return serve_dir_listing(req, res, fallback, req.path)
  end
  json_response(res, req, 404, { error: 'not_found', path: req.path })
  404
end

def find_directory_index(dir_path)
  %w[index.html index.htm].each do |name|
    path = File.join(dir_path, name)
    return path if File.file?(path)
  end
  executable = Dir.children(dir_path)
                  .select { |name| name.start_with?('index.') }
                  .sort
                  .map { |name| File.join(dir_path, name) }
                  .find { |path| File.file?(path) && is_executable(path) }
  executable || nil
rescue StandardError
  nil
end

SINGLE_USER = 'fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in.'

def serve_dir_listing(req, res, dir_path, request_path)
  begin
    entries = Dir.entries(dir_path).reject { |e| e == '.' || e == '..' }.sort
  rescue StandardError => e
    json_response(res, req, 500, { error: 'dir_listing_failed', message: e.message })
    return 500
  end
  title = "Index of #{request_path || '/'}"
  lines = ["<!DOCTYPE html><html><head><title>#{title}</title></head><body><h1>#{title}</h1><ul>"]
  lines << '<li><a href="../">../</a></li>' if request_path && request_path != '/'
  entries.each do |name|
    full = File.join(dir_path, name)
    if File.directory?(full)
      lines << "<li><a href=\"#{name}/\">#{name}/</a></li>"
    else
      lines << "<li><a href=\"#{name}\">#{name}</a></li>"
    end
  end
  lines << "</ul><footer><p>#{SINGLE_USER}</p></footer></body></html>"
  body = lines.join("\n").encode('UTF-8')
  res.status = 200
  res['Content-Type'] = 'text/html; charset=utf-8'
  res['Content-Length'] = body.bytesize.to_s
  res.body = req.request_method == 'HEAD' ? '' : body
  200
end

def parse_listen_addr(addr)
  return ['0.0.0.0', addr[1..].to_i] if addr.start_with?(':')
  if addr.start_with?('[') && addr.include?(']')
    host, port = split_host_port(addr)
    return [host, port.to_i]
  end
  if addr.count(':') == 1
    host, port = addr.split(':', 2)
    return [host, port.to_i]
  end
  [addr, 8080]
end

def env_or(key, fallback)
  value = ENV[key]
  value.nil? || value.empty? ? fallback : value.dup.force_encoding(Encoding::UTF_8)
end

def process_request(req, res, root, server_config)
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  status = 500

  begin
    segs = normalize_request_path(req.request_uri.path) # req.path is already decoded
    node, params = root.match(segs)
    if mcp_request?(req, segs, server_config)
      status = answer_mcp(req, res, server_config)
    elsif node.nil? || (node.handlers.empty? && node.implicit_handler.nil?)
      status = serve_filesystem_fallback(req, res, segs, server_config[:route_dir_abs], server_config)
    else
      handler_path = handler_of(node, req.request_method)
      if handler_path.nil?
        allowed = node.handlers.keys.sort
        json_response(res, req, 405, { error: 'method_not_allowed', allow: allowed })
        res['Allow'] = allowed.join(', ')
        status = 405
      else
        status = handle_handler(req, res, server_config, handler_path, params || {})
      end
    end
  rescue ArgumentError
    json_response(res, req, 400, { error: 'invalid_path', path: req.path })
    status = 400
  end

  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  $stderr.puts(format('%s %s → %d (%.6fs)', req.request_method, req.path, status, elapsed))
  $stderr.flush
end

# MCP definition files (spec/MCP.md sections 2, 3 and 5)

DEFINITION = 'mcp.json'
JSON_DEPTH = { max_nesting: 1000 }.freeze
TOOL_NAME = /\A[A-Za-z0-9_-]{1,64}\z/
HEADER_NAME = /\A[A-Za-z0-9!\#$%&'*+.^_`|~-]+\z/
HEADER_VALUE = /\A[^\0\r\n]*\z/
CONTENT_HEADER = /\Acontent-(type|length)\z/i
BODY_METHODS = %w[POST PUT PATCH].freeze
CALL_METHODS = ['GET', *BODY_METHODS, 'DELETE'].freeze

def bool?(value)
  value == true || value == false
end

def object_schema?(value)
  return false unless value.is_a?(Hash) && value['type'] == 'object'

  properties = value.fetch('properties', {})
  required = value.fetch('required', [])
  properties.is_a?(Hash) && properties.values.all? { |each| each.is_a?(Hash) || bool?(each) } &&
    required.is_a?(Array) && required.all?(String)
end

A_TEXT = ['text', ->(value) { value.is_a?(String) }].freeze
AN_OBJECT = ['an object', ->(value) { value.is_a?(Hash) }].freeze
AN_OBJECT_SCHEMA = ['a JSON Schema with "type": "object"', method(:object_schema?)].freeze
FILE_FIELDS = { 'tools' => AN_OBJECT }.freeze
ROOT_FIELDS = {
  'default' => ['"include" or "exclude"', ->(value) { %w[include exclude].include?(value) }],
  'name' => A_TEXT,
  'instructions' => A_TEXT,
  **FILE_FIELDS
}.freeze
ENTRY_FIELDS = {
  'name' => ['1 to 64 of A-Z a-z 0-9 _ -', ->(value) { value.is_a?(String) && TOOL_NAME.match?(value) }],
  'title' => A_TEXT,
  'description' => A_TEXT,
  'path' => AN_OBJECT_SCHEMA,
  'query' => ['a JSON Schema with "type": "object", or false', ->(value) { value == false || object_schema?(value) }],
  'headers' => AN_OBJECT_SCHEMA,
  'body' => ['a JSON Schema, true or false', ->(value) { value.is_a?(Hash) || bool?(value) }],
  'contentType' => ['a content type', ->(value) { value.is_a?(String) && HEADER_VALUE.match?(value) }],
  'method' => ['an HTTP method', ->(value) { HTTP_METHODS.include?(value) }],
  'annotations' => AN_OBJECT
}.freeze

def parse_json(bytes)
  text = bytes.dup.force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF")
  raise JSON::ParserError, 'it is not UTF-8' unless text.valid_encoding?
  # The parser takes comments, which are the only place for a slash outside a string.
  raise JSON::ParserError, 'it is not JSON' if text.gsub(/"(?:[^"\\]|\\.)*"/m, '').include?('/')

  JSON.parse(text, JSON_DEPTH)
end

def check_fields(value, fields, where)
  value.each do |name, content|
    expected, fits = fields[name]
    raise "#{where}unknown field \"#{name}\"" unless expected
    raise "#{where}\"#{name}\" must be #{expected}" unless fits.call(content)
  end
end

def method_file?(path)
  HTTP_METHODS.include?(File.basename(path).upcase)
end

def route_params(route)
  route.split('/').select { |seg| seg.start_with?(':') }.map { |seg| to_utf8(seg[1..]) }
end

# The definition file directly in dir, or nil. An executable one is a handler.
def definition_at(dir)
  path = File.join(dir, DEFINITION)
  File.file?(path) && !is_executable(path) ? path : nil
end

# What the file says, or an error that says why it is invalid.
def read_definition(server, path, routes)
  dir = File.dirname(path)
  at_root = dir == server[:route_dir_abs]
  content = parse_json(File.binread(path))
  raise 'it must hold one JSON object' unless content.is_a?(Hash)

  JSON.generate(content, JSON_DEPTH) # raises for a number that is too large to pass on
  check_fields(content, at_root ? ROOT_FIELDS : FILE_FIELDS, '')
  raise "\"default\" must be #{ROOT_FIELDS['default'][0]}" if at_root && !content.key?('default')

  names = Dir.children(dir)
  content.fetch('tools', {}).each do |key, entry|
    where = "tools: \"#{key}\": "
    raise "#{where}there is no such file here" unless names.include?(key)

    handler = File.join(dir, key)
    raise "#{where}this is not a handler" unless File.file?(handler) && (method_file?(handler) || is_executable(handler))
    next if bool?(entry)
    raise "#{where}must be true, false or an object" unless entry.is_a?(Hash)

    check_fields(entry, ENTRY_FIELDS, where)
    raise "#{where}\"method\" is only for a handler of all methods" if entry['method'] && method_file?(handler)

    # A handler added since startup has no route yet.
    route = (routes.find { |each| each[2] == handler } || [handler.delete_prefix(server[:route_dir_abs])])[0]
    extra = (entry.dig('path', 'properties') || {}).keys - route_params(route)
    raise "#{where}\"path\" has \"#{extra[0]}\", which is no parameter of #{route}" unless extra.empty?

    refused = (entry.dig('headers', 'properties') || {}).keys.grep(CONTENT_HEADER)
    raise "#{where}\"headers\" cannot have #{refused[0]}" unless refused.empty?
  end
  content
end

def tool_name(method, route)
  segs = route.split('/').reject(&:empty?).map { |seg| to_utf8(seg).sub(/\A:/, 'by_') }
  [*(method == '*' ? [] : [method.downcase]), *segs].join('_').gsub(/[^A-Za-z0-9_-]/, '_')
end

# The tool for a route. The entry has what its definition file says about it.
def tool_of(route, method, path, entry)
  fixed = method == '*' ? entry['method'] : method
  label = to_utf8("#{method} #{route}")
  properties = {}
  required = []

  params = route_params(route).uniq
  unless params.empty?
    known = params.to_h { |name| [name, { 'type' => 'string' }] }.merge(entry.dig('path', 'properties') || {})
    properties['path'] = {
      'type' => 'object', **(entry['path'] || {}),
      'properties' => known, 'required' => params, 'additionalProperties' => false
    }
    required << 'path'
  end
  query = entry.fetch('query', { 'type' => 'object' })
  { 'query' => query, 'headers' => entry['headers'] }.each do |name, schema|
    next unless schema

    properties[name] = schema
    required << name unless schema.fetch('required', []).empty?
  end
  body = entry.fetch('body') { fixed.nil? || BODY_METHODS.include?(fixed) }
  if body == true
    properties['body'] = { 'description' => 'The request body. Text is sent as it is, and any other value as JSON.' }
  elsif body
    properties['body'] = body
    required << 'body'
  end
  if fixed.nil?
    properties['method'] = {
      'type' => 'string', 'enum' => CALL_METHODS, 'description' => 'Default: POST with a body, and GET without.'
    }
  end

  schema = { 'type' => 'object', 'properties' => properties }
  schema['required'] = required unless required.empty?
  schema['additionalProperties'] = false
  definition = { 'name' => entry['name'] || tool_name(method, route) }
  definition['title'] = entry['title'] if entry['title']
  definition['description'] = entry['description'] || (method == '*' ? to_utf8(route) : label)
  definition['inputSchema'] = schema
  definition['annotations'] = entry['annotations'] if entry['annotations']
  { route: route, path: path, method: fixed, content_type: entry['contentType'], label: label, definition: definition }
end

# The tools as the definition files describe them now. The root is nil when MCP is off or the root file
# is invalid, and then root_problem tells which. invalid has a line for each invalid file.
def load_tools(server)
  routes = []
  collect_routes(server[:root], '', routes)
  routes.sort_by! { |route, method, _path, _tag| [route, method] }
  invalid = []
  files = Hash.new do |found, dir|
    found[dir] = begin
      path = definition_at(dir)
      { content: path && read_definition(server, path, routes) }
    rescue StandardError => e
      problem = "#{to_utf8(File.join(dir, DEFINITION))}: #{to_utf8(e.message)}"
      invalid << problem
      { problem: problem }
    end
  end
  root = files[server[:route_dir_abs]]
  loaded = { root: root[:content], root_problem: root[:problem], tools: [], invalid: invalid, left_out: [] }
  return loaded if root[:content].nil? && root[:problem].nil?

  tools = []
  routes.each do |route, method, path, _tag|
    file = files[File.dirname(path)]
    next if file[:problem] || root[:problem]

    entry = (file[:content] || {}).fetch('tools', {})[File.basename(path)]
    entry = root[:content]['default'] == 'include' && !%w[HEAD OPTIONS].include?(method) if entry.nil?
    tools << tool_of(route, method, path, entry == true ? {} : entry) if entry
  end
  tools.group_by { |tool| tool[:definition]['name'] }.each do |name, same|
    why = if !TOOL_NAME.match?(name) then 'is too long'
          elsif same.size > 1 then 'is not unique'
          end
    next unless why

    loaded[:left_out] << "tool name #{name} #{why}, so MCP leaves out: #{same.map { |tool| tool[:label] }.join(', ')}"
    tools -= same
  end
  loaded.merge(tools: tools)
end

# load_tools, with each problem logged when it appears.
def current_tools(server)
  loaded = load_tools(server)
  problems = loaded[:invalid] + loaded[:left_out]
  server[:mcp_lock].synchronize do
    (problems - server[:mcp_problems]).each { |problem| $stderr.puts("mcp: #{problem}") }
    server[:mcp_problems].replace(problems)
  end
  $stderr.flush
  loaded
end

# Whether MCP is on. Raises if a definition file is invalid.
def start_mcp(server)
  loaded = current_tools(server)
  raise "invalid MCP definition: #{loaded[:invalid].size} file(s), listed above" unless loaded[:invalid].empty?

  loaded[:tools].each { |tool| $stderr.puts("MCP  #{tool[:definition]['name']}  →  #{tool[:label]}") }
  !loaded[:root].nil?
end

# MCP calls (spec/MCP.md section 4)

class ArgumentsError < StandardError; end

# The request that a call stands for, with the parts of a WEBrick request that handlers need.
class EquivalentRequest
  attr_reader :request_method, :unparsed_uri, :raw_path, :path, :query_string, :body, :peeraddr, :host

  # The connection is the request that carried the MCP message, or nil over stdio.
  def initialize(method, raw_path, query_string, headers, body, connection)
    @request_method = method
    @raw_path = raw_path
    @path = to_utf8(WEBrick::HTTPUtils.normalize_path(WEBrick::HTTPUtils.unescape(raw_path)))
    @query_string = query_string
    @unparsed_uri = query_string.empty? ? raw_path : "#{raw_path}?#{query_string}"
    @headers = headers
    @body = body
    @peeraddr = connection&.peeraddr
    @host = connection&.host
  end

  def [](name)
    @headers[name]
  end

  def each(&block)
    @headers.each(&block)
  end
end

# Kills the handler of a call, now or as soon as it starts.
class Cancel
  def initialize
    @lock = Mutex.new
    @cancelled = false
  end

  def cancelled?
    @cancelled
  end

  def cancel
    @lock.synchronize do
      @cancelled = true
      kill
    end
  end

  def started(process)
    @lock.synchronize do
      @process = process
      kill if @cancelled
    end
  end

  private

  def kill
    Process.kill('KILL', @process.pid) if @process&.alive?
  rescue Errno::ESRCH
    nil
  end
end

def percent_encode(text, where)
  raise ArgumentsError, "#{where} is not valid Unicode" unless text.valid_encoding?

  text.b.gsub(/[^A-Za-z0-9_.~-]/n) { |byte| format('%%%02X', byte.ord) }.force_encoding(Encoding::UTF_8)
end

# A string, number or boolean as text, or nil for another value.
def scalar_text(value)
  case value
  when String then value
  when Numeric, true, false then JSON.generate(value)
  end
end

# A group of arguments, empty if it was not given.
def argument_group(given, name)
  group = given.fetch(name, {})
  raise ArgumentsError, "#{name} must be an object" unless group.is_a?(Hash)

  group
end

def equivalent_request(tool, given, connection)
  wrong = ->(message) { raise ArgumentsError, message }
  offered = tool[:definition]['inputSchema']
  groups = offered['properties'].keys
  unknown = given.keys - groups
  wrong.call("unknown argument #{unknown[0]}; expected #{groups.empty? ? 'none' : groups.join(', ')}") unless unknown.empty?

  values = argument_group(given, 'path')
  unknown = values.keys - route_params(tool[:route])
  wrong.call("unknown parameter path.#{unknown[0]}") unless unknown.empty?
  segs = tool[:route].split('/').reject(&:empty?).map do |seg|
    next percent_encode(seg, tool[:route]) unless seg.start_with?(':')

    name = to_utf8(seg[1..])
    wrong.call("path.#{name} is required") unless values.key?(name)
    text = scalar_text(values[name]) || wrong.call("path.#{name} must be text, a number or a boolean")
    value = percent_encode(text, "path.#{name}")
    begin
      normalize_request_path(value)
    rescue ArgumentError
      value = ''
    end
    wrong.call("path.#{name} is not a usable path segment") if ['', '.'].include?(value)
    value
  end
  offered.fetch('required', []).each { |name| wrong.call("#{name} is required") unless given.key?(name) }

  query = argument_group(given, 'query').flat_map do |name, value|
    (value.is_a?(Array) ? value : [value]).map do |item|
      text = scalar_text(item) || wrong.call("query.#{name} must be text, a number, a boolean or an array of these")
      "#{percent_encode(name, 'query')}=#{percent_encode(text, "query.#{name}")}"
    end
  end

  headers = argument_group(given, 'headers').to_h do |name, value|
    wrong.call("headers.#{name} is not allowed") if !HEADER_NAME.match?(name) || CONTENT_HEADER.match?(name)
    text = scalar_text(value)
    wrong.call("headers.#{name} must be one line of text, a number or a boolean") unless text && HEADER_VALUE.match?(text)
    [name.downcase, text]
  end

  method = given['method']
  wrong.call("method must be one of #{CALL_METHODS.join(', ')}") if given.key?('method') && !CALL_METHODS.include?(method)
  if given.key?('body')
    text = given['body'].is_a?(String)
    body = (text ? given['body'] : JSON.generate(given['body'], JSON_DEPTH)).b
    headers['content-type'] = tool[:content_type] || (text ? 'text/plain; charset=utf-8' : 'application/json')
    headers['content-length'] = body.bytesize.to_s
  end
  method = tool[:method] || method || (body ? 'POST' : 'GET')
  EquivalentRequest.new(method, "/#{segs.join('/')}", query.join('&'), headers, body, connection)
end

def text_content(text)
  { 'type' => 'text', 'text' => text }
end

def content_of(res, path)
  text = res.body.dup.force_encoding(Encoding::UTF_8)
  return text_content(text) if text.valid_encoding?

  type = res['Content-Type'].split(';')[0]
  data = [res.body].pack('m0')
  kind = type.split('/')[0]
  return { 'type' => kind, 'data' => data, 'mimeType' => type } if %w[image audio].include?(kind)

  # Handler output is labelled JSON whatever it is, and JSON would have been text.
  type = 'application/octet-stream' if type == 'application/json'
  { 'type' => 'resource', 'resource' => { 'uri' => "fsrouter:#{path}", 'mimeType' => type, 'blob' => data } }
end

# Runs the tool's handler as its equivalent request would.
def call_tool(server, tool, given, connection, cancel)
  begin
    req = equivalent_request(tool, given, connection)
  rescue ArgumentsError => e
    report = JSON.generate({ error: 'invalid_arguments', message: e.message })
    return { 'content' => [text_content(report)], 'isError' => true }
  end

  start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  res = WEBrick::HTTPResponse.new(WEBrick::Config::HTTP)
  node, params = server[:root].match(normalize_request_path(req.raw_path))
  # A literal segment can win over the tool's parameter; then this is another handler's URL.
  if handler_of(node, req.request_method) == tool[:path]
    handle_handler(req, res, server.merge(cancel: cancel), tool[:path], params)
  else
    json_response(res, req, 404, { error: 'not_found', path: req.path })
  end
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  $stderr.puts(format('mcp: %s %s → %d (%.6fs)', req.request_method, req.unparsed_uri, res.status, elapsed))
  $stderr.flush
  {
    'content' => [content_of(res, req.raw_path)],
    'isError' => res.status >= 400,
    '_meta' => { 'fsrouter/status' => res.status }
  }
end

# MCP messages (spec/MCP.md section 6)

MCP_VERSION = '1.0.0'
MCP_EARLIER = %w[2025-11-25 2025-06-18].freeze
MCP_REVISIONS = ['2026-07-28', *MCP_EARLIER].freeze
MCP_META = 'io.modelcontextprotocol/'

# An error to answer with. The code is JSON-RPC's and the status HTTP's.
class RpcError < StandardError
  attr_reader :code, :status, :data

  def initialize(code, message, status = 200, data = nil)
    super(message)
    @code = code
    @status = status
    @data = data
  end
end

def rpc_reply(id, result)
  { 'jsonrpc' => '2.0', 'id' => id, 'result' => result }
end

def rpc_error_reply(id, error)
  reply = { 'jsonrpc' => '2.0' }
  reply['id'] = id unless id.nil?
  reply['error'] = { 'code' => error.code, 'message' => error.message }
  reply['error']['data'] = error.data if error.data
  reply
end

# Any other error is a mistake in here, or a file that went away.
def to_rpc_error(error)
  return error if error.is_a?(RpcError)

  $stderr.puts("error: mcp: #{to_utf8(error.message)}")
  $stderr.flush
  RpcError.new(-32603, 'Internal error')
end

def parse_message(bytes)
  begin
    message = parse_json(bytes)
  rescue JSON::ParserError
    raise RpcError.new(-32700, 'Parse error', 400)
  end
  fits = message.is_a?(Hash) && message['jsonrpc'] == '2.0' && message['method'].is_a?(String) &&
         message.fetch('params', {}).is_a?(Hash)
  id = fits && message.key?('id') ? message['id'] : 0
  fits &&= id.is_a?(String) || (id.is_a?(Numeric) && id.finite? && id == id.floor)
  raise RpcError.new(-32600, 'Invalid request: expected one JSON-RPC request or notification', 400) unless fits

  message
end

def meta_of(message, name)
  meta = message.fetch('params', {})['_meta']
  meta.is_a?(Hash) ? meta["#{MCP_META}#{name}"] : nil
end

def unsupported_version(version)
  RpcError.new(-32022, 'Unsupported protocol version', 400, { 'supported' => MCP_REVISIONS, 'requested' => version })
end

# The metadata that revision 2026-07-28 wants in each request.
def check_meta(message)
  version = meta_of(message, 'protocolVersion')
  if version.nil?
    raise RpcError.new(-32602, "Missing _meta #{MCP_META}protocolVersion. Supported: #{MCP_REVISIONS.join(', ')}", 400)
  end
  raise unsupported_version(version) unless MCP_REVISIONS.include?(version)
  return if meta_of(message, 'clientCapabilities').is_a?(Hash)

  raise RpcError.new(-32602, "Missing _meta #{MCP_META}clientCapabilities", 400)
end

# The headers that revision 2026-07-28 wants to match the message.
def check_headers(message, req)
  expected = { 'MCP-Protocol-Version' => meta_of(message, 'protocolVersion'), 'Mcp-Method' => message['method'] }
  expected['Mcp-Name'] = message.fetch('params', {})['name'] if message['method'] == 'tools/call'
  expected.each do |name, value|
    header = req[name]
    raise RpcError.new(-32020, "Header mismatch: #{name} is missing", 400) if header.nil?

    encoded = header[/\A=\?base64\?(.*)\?=\z/, 1]
    given = to_utf8(encoded ? encoded.unpack1('m') : header)
    next if value.nil? || given == value

    raise RpcError.new(-32020, "Header mismatch: #{name} '#{to_utf8(header)}' does not match the body", 400)
  end
end

# The result for one request. earlier is for a client that opened with initialize.
def mcp_result(server, message, earlier, connection, cancel)
  method = message['method']
  params = message.fetch('params', {})
  loaded = current_tools(server)
  root = loaded[:root] || {}
  server_info = { 'name' => root['name'] || 'fsrouter', 'version' => MCP_VERSION }
  instructions = [SINGLE_USER, root['instructions'].to_s].reject(&:empty?).join("\n\n")
  capabilities = { 'tools' => {} }
  uncached = { 'ttlMs' => 0, 'cacheScope' => 'private' }
  complete = lambda do |result|
    meta = { **result.fetch('_meta', {}), "#{MCP_META}serverInfo" => server_info }
    { 'resultType' => 'complete', **result, '_meta' => meta }
  end

  if method == 'server/discover'
    return complete.call(
      { 'supportedVersions' => MCP_REVISIONS, 'capabilities' => capabilities, 'instructions' => instructions, **uncached }
    )
  end
  if earlier && method == 'initialize'
    version = MCP_EARLIER.include?(params['protocolVersion']) ? params['protocolVersion'] : MCP_EARLIER[0]
    return {
      'protocolVersion' => version, 'capabilities' => capabilities,
      'serverInfo' => server_info, 'instructions' => instructions
    }
  end
  return {} if earlier && method == 'ping'

  unless %w[tools/list tools/call].include?(method)
    raise RpcError.new(-32601, "Method not found: #{method}", earlier ? 200 : 404)
  end
  if loaded[:root].nil?
    raise RpcError.new(-32603, loaded[:root_problem] || "there is no #{File.join(server[:route_dir_abs], DEFINITION)}")
  end
  if method == 'tools/list'
    return complete.call({ 'tools' => loaded[:tools].map { |tool| tool[:definition] }, **uncached })
  end

  name = params['name']
  given = params.fetch('arguments', {})
  raise RpcError.new(-32602, 'Invalid params: name must be text') unless name.is_a?(String)
  raise RpcError.new(-32602, 'Invalid params: arguments must be an object') unless given.is_a?(Hash)

  tool = loaded[:tools].find { |each| each[:definition]['name'] == name }
  raise RpcError.new(-32602, "Unknown tool: #{name}") unless tool

  complete.call(call_tool(server, tool, given, connection, cancel))
end

# MCP over HTTP (spec/MCP.md section 7.1)

def mcp_request?(req, segs, server)
  return false unless segs == [DEFINITION] && definition_at(server[:route_dir_abs])

  %w[POST DELETE].include?(req.request_method) || (req.request_method == 'GET' && /text\/event-stream/i.match?(req['accept']))
end

# Whether a page at this Origin is on this computer.
def origin_allowed?(origin)
  return true if origin.nil?

  host = origin[%r{\A[a-z][a-z0-9+.-]*://(\[[^\]]*\]|[^:/?\#@\\]*)(?::\d*)?/?\z}i, 1].to_s.downcase
  host == 'localhost' || host == '[::1]' || /\A127\.\d+\.\d+\.\d+\z/.match?(host)
end

# Cancels when the client closes its connection.
def watch_client(cancel)
  sock = Thread.current[:WEBrickSocket]
  Thread.new do
    sock.wait_readable
    cancel.cancel if sock.recv(1, Socket::MSG_PEEK).to_s.empty?
  rescue SystemCallError
    cancel.cancel
  rescue IOError
    nil
  end
end

def answer_mcp(req, res, server)
  if req.request_method != 'POST'
    allowed = %w[GET POST]
    json_response(res, req, 405, { error: 'method_not_allowed', allow: allowed })
    res['Allow'] = allowed.join(', ')
    return 405
  end

  id = nil
  watcher = nil
  begin
    raise RpcError.new(-32600, 'Origin is not on this computer', 403) unless origin_allowed?(req['origin'])

    message = parse_message(req.body.to_s)
    id = message['id']
    return res.status = 202 if id.nil?

    modern = !meta_of(message, 'protocolVersion').nil?
    version = req['mcp-protocol-version']
    earlier = !modern && (message['method'] == 'initialize' || MCP_EARLIER.include?(version))
    cancel = Cancel.new
    unless earlier
      raise unsupported_version(version) if !modern && version && !MCP_REVISIONS.include?(version)

      check_headers(message, req)
      check_meta(message)
      # For earlier clients a lost connection does not mean that the call is cancelled.
      watcher = watch_client(cancel)
    end
    json_response(res, req, 200, rpc_reply(id, mcp_result(server, message, earlier, req, cancel)))
    200
  rescue WEBrick::HTTPStatus::Status
    raise
  rescue StandardError => e
    error = to_rpc_error(e)
    json_response(res, req, error.status, rpc_error_reply(id, error))
    error.status
  ensure
    watcher&.kill
  end
end

# MCP over stdio (spec/MCP.md section 7.2)

SHUTDOWN_SECONDS = 5

def serve_stdio(server)
  lines = Queue.new
  %w[INT TERM].each { |signal| trap(signal) { lines << nil } }
  $stdin.binmode
  $stdout.binmode
  $stdout.sync = true
  Thread.new do
    $stdin.each_line("\n") { |line| lines << line }
  rescue IOError, SystemCallError
    nil
  ensure
    lines << nil
  end

  output = Mutex.new
  write = lambda do |message|
    text = "#{JSON.generate(message, JSON_DEPTH)}\n"
    output.synchronize { $stdout.write(text) }
  rescue Errno::EPIPE
    nil # The client may leave before it has read everything.
  end

  running = {}
  opened = false
  while (line = lines.pop)
    next if line.strip.empty?

    begin
      message = parse_message(line)
    rescue RpcError => e
      write.call(rpc_error_reply(nil, e))
      next
    end
    id = message['id']
    running.select! { |_id, call| call[:thread].alive? }
    if id.nil?
      call = running.delete(message.fetch('params', {})['requestId']) if message['method'] == 'notifications/cancelled'
      call[:cancel].cancel if call
      next
    end

    opened ||= message['method'] == 'initialize'
    earlier = opened && meta_of(message, 'protocolVersion').nil?
    cancel = Cancel.new
    thread = Thread.new(message, id, cancel, earlier) do |request, request_id, call_cancel, from_earlier|
      answer = begin
        check_meta(request) unless from_earlier
        rpc_reply(request_id, mcp_result(server, request, from_earlier, nil, call_cancel))
      rescue StandardError => e
        rpc_error_reply(request_id, to_rpc_error(e))
      end
      write.call(answer) unless call_cancel.cancelled?
    end
    running[id] = { cancel: cancel, thread: thread }
  end

  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SHUTDOWN_SECONDS
  running.each_value do |call|
    call[:thread].join([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max)
  end
  running.each_value { |call| call[:cancel].cancel }
end

class FsrouterServlet < WEBrick::HTTPServlet::AbstractServlet
  def initialize(server, root, server_config)
    super(server)
    @root = root
    @server_config = server_config
  end

  def do_GET(req, res)
    process_request(req, res)
  end

  def do_HEAD(req, res)
    process_request(req, res)
  end

  def do_POST(req, res)
    process_request(req, res)
  end

  def do_PUT(req, res)
    process_request(req, res)
  end

  def do_DELETE(req, res)
    process_request(req, res)
  end

  def do_PATCH(req, res)
    process_request(req, res)
  end

  def do_OPTIONS(req, res)
    process_request(req, res)
  end

  private

  def process_request(req, res)
    Object.new.send(:process_request, req, res, @root, @server_config)
  end
end

route_dir = env_or('ROUTE_DIR', './routes')
listen_addr = env_or('LISTEN_ADDR', '127.0.0.1:8080')
timeout_seconds = Integer(env_or('COMMAND_TIMEOUT', '30'), exception: false) || 30
timeout_seconds = 30 if timeout_seconds <= 0
mcp_stdio = env_or('MCP_STDIO', '0')
unless %w[0 1].include?(mcp_stdio)
  $stderr.puts("invalid MCP_STDIO: #{mcp_stdio}")
  exit 1
end

begin
  root = build_tree(route_dir)
rescue StandardError => e
  $stderr.puts("failed to scan #{route_dir}: #{e.message}")
  $stderr.flush
  exit 1
end

print_routes(root, route_dir)
host, port = parse_listen_addr(listen_addr)
route_dir_abs = File.realpath(route_dir)
server_config = {
  root: root, command_timeout: timeout_seconds, listen_addr: listen_addr, route_dir_abs: route_dir_abs,
  mcp_problems: [], mcp_lock: Mutex.new
}

begin
  mcp_on = start_mcp(server_config)
  raise "MCP_STDIO needs #{File.join(route_dir_abs, DEFINITION)}" if mcp_stdio == '1' && !mcp_on
rescue StandardError => e
  $stderr.puts(e.message)
  $stderr.flush
  exit 1
end

if mcp_stdio == '1'
  $stderr.puts("speaking MCP on stdin and stdout (timeout #{timeout_seconds}s)")
  $stderr.puts(SINGLE_USER)
  $stderr.flush
  serve_stdio(server_config)
  exit 0
end

server = WEBrick::HTTPServer.new(
  BindAddress: host,
  Port: port,
  AccessLog: [],
  Logger: WEBrick::Log.new($stderr, WEBrick::Log::WARN)
)

trap('INT') { server.shutdown }
trap('TERM') { server.shutdown }

server.mount('/', FsrouterServlet, root, server_config)

$stderr.puts("listening on #{listen_addr} (timeout #{timeout_seconds}s)")
$stderr.puts(SINGLE_USER)
$stderr.puts("LISTEN_ADDR=#{listen_addr} also lets other computers in, which fsrouter is not meant for. Use 127.0.0.1.") unless listen_addr.start_with?('127.', 'localhost:', '[::1]:')
$stderr.flush
server.start
