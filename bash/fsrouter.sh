#!/usr/bin/env bash
set -u

HTTP_METHODS="GET HEAD POST PUT DELETE PATCH OPTIONS"
ROUTE_TABLE=""
ROUTE_DIR_ABS=""
NC_PID=""
SERVER_TMPDIR=""
SCRATCH_DIR=""

# While SCRATCH_DIR is set, temporary files go there, for a caller that removes them all.
mktemp() {
  if [[ -n "$SCRATCH_DIR" ]]; then
    command mktemp "$SCRATCH_DIR/XXXXXXXX"
  else
    command mktemp "$@"
  fi
}

contains_method() {
  local needle="$1"
  local method
  for method in $HTTP_METHODS; do
    if [[ "$method" == "$needle" ]]; then
      return 0
    fi
  done
  return 1
}

env_or() {
  local key="$1"
  local fallback="$2"
  local value="${!key-}"
  if [[ -n "$value" ]]; then
    printf '%s' "$value"
  else
    printf '%s' "$fallback"
  fi
}

parse_timeout() {
  local value="$1"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( value > 0 )); then
    printf '%s' "$value"
  else
    printf '30'
  fi
}

json_escape() {
  local value="$1"
  value=${value//\\/\\\\}
  value=${value//"/\\"}
  value=${value//$'\n'/\\n}
  value=${value//$'\r'/\\r}
  value=${value//$'\t'/\\t}
  printf '%s' "$value"
}

json_string() {
  printf '"%s"' "$(json_escape "$1")"
}

url_decode() {
  local value="${1//+/ }"
  value="${value//\\/\\\\}"
  printf '%b' "${value//%/\\x}"
}

normalize_request_path() {
  local path="$1"
  local collapsed
  collapsed=$(printf '%s' "$path" | sed -E 's:/+:/:g')
  if [[ -z "$collapsed" ]]; then
    collapsed='/'
  fi
  if [[ "$collapsed" != "/" ]]; then
    collapsed="${collapsed%/}"
  fi
  local IFS='/'
  read -r -a raw_parts <<< "$collapsed"
  local part
  local out=()
  for part in "${raw_parts[@]}"; do
    [[ -z "$part" ]] && continue
    # Bash drops null bytes, and segments are passed on one to a line.
    [[ "$part" == *%00* || "$part" == *%0[aA]* ]] && return 1
    part=$(url_decode "$part")
    # An encoded separator can hide a ".." inside one segment.
    if [[ "/${part//\\//}/" == */../* ]]; then
      return 1
    fi
    out+=("$part")
  done
  # The root has no segments, and an empty array is an error under "set -u" in older versions of Bash.
  (( ${#out[@]} == 0 )) || printf '%s\n' "${out[@]}"
}

join_by() {
  local sep="$1"
  shift
  local first=1
  local item
  for item in "$@"; do
    if (( first )); then
      printf '%s' "$item"
      first=0
    else
      printf '%s%s' "$sep" "$item"
    fi
  done
}

build_route_table() {
  local route_dir="$1"
  ROUTE_DIR_ABS=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$route_dir") || return 1
  [[ -d "$ROUTE_DIR_ABS" ]] || return 1
  ROUTE_TABLE=$(mktemp)
  while IFS= read -r path; do
    local filename method rel dir route kind
    filename=$(basename "$path")
    method=$(printf '%s' "$filename" | tr '[:lower:]' '[:upper:]')
    contains_method "$method" || continue
    dir=$(dirname "$path")
    rel=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$dir" "$ROUTE_DIR_ABS") || continue
    if [[ "$rel" == "." ]]; then
      route='/'
    else
      route="/$rel"
    fi
    if [[ -x "$path" ]]; then
      kind='exec'
    else
      kind='static'
    fi
    printf '%s\t%s\t%s\t%s\n' "$route" "$method" "$path" "$kind" >> "$ROUTE_TABLE"
  done < <(find "$ROUTE_DIR_ABS" -type f | sort)
  # Register implicit handlers (executable non-method files)
  while IFS= read -r path; do
    local filename method rel route kind
    filename=$(basename "$path")
    method=$(printf '%s' "$filename" | tr '[:lower:]' '[:upper:]')
    contains_method "$method" && continue
    [[ -x "$path" ]] || continue
    rel=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$path" "$ROUTE_DIR_ABS") || continue
    if [[ "$rel" == "." ]]; then
      route='/'
    else
      route="/$rel"
    fi
    kind='exec'
    printf '%s\t%s\t%s\t%s\n' "$route" "*" "$path" "$kind" >> "$ROUTE_TABLE"
  done < <(find "$ROUTE_DIR_ABS" -type f | sort)
}

print_routes() {
  local route_dir="$1"
  printf 'routes from %s:\n' "$route_dir" >&2
  while IFS=$'\t' read -r route method path kind; do
    printf '  %-7s %-45s → %s [%s]\n' "$method" "$route" "$path" "$kind" >&2
  done < "$ROUTE_TABLE"
}

split_host_port() {
  local value="$1"
  if [[ -z "$value" ]]; then
    printf '\t\n'
  elif [[ "$value" =~ ^\[([^]]+)\]:(.+)$ ]]; then
    printf '%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  elif [[ "$value" =~ ^([^:]+):(.*)$ ]]; then
    printf '%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  else
    printf '%s\t\n' "$value"
  fi
}

env_key() {
  local value="$1"
  value=${value//-/_}
  printf '%s' "$(printf '%s' "$value" | tr '[:lower:]' '[:upper:]')"
}

status_reason() {
  case "$1" in
    200) printf 'OK' ;;
    202) printf 'Accepted' ;;
    400) printf 'Bad Request' ;;
    403) printf 'Forbidden' ;;
    404) printf 'Not Found' ;;
    405) printf 'Method Not Allowed' ;;
    500) printf 'Internal Server Error' ;;
    502) printf 'Bad Gateway' ;;
    504) printf 'Gateway Timeout' ;;
    *) printf 'OK' ;;
  esac
}

exit_to_status() {
  case "$1" in
    0) printf '200' ;;
    1) printf '400' ;;
    *) printf '500' ;;
  esac
}

content_type_for() {
  local path="$1"
  case "$path" in
    *.json) printf 'application/json' ;;
    *.txt) printf 'text/plain' ;;
    *.html) printf 'text/html' ;;
    *.js) printf 'application/javascript' ;;
    *.css) printf 'text/css' ;;
    *.xml) printf 'application/xml' ;;
    *.png) printf 'image/png' ;;
    *.jpg|*.jpeg) printf 'image/jpeg' ;;
    *.gif) printf 'image/gif' ;;
    *.svg) printf 'image/svg+xml' ;;
    *) printf 'application/octet-stream' ;;
  esac
}

log_result() {
  local method="$1"
  local path="$2"
  local status="$3"
  local started="$4"
  python3 -c 'import sys,time; start=float(sys.argv[4]); sys.stderr.write(f"{sys.argv[1]} {sys.argv[2]} → {sys.argv[3]} ({time.time()-start:.6f}s)\\n")' "$method" "$path" "$status" "$started" >&2
}

write_response_file() {
  local file="$1"
  local method="$2"
  local status="$3"
  local content_type="$4"
  local body_file="$5"
  local extra_headers_file="$6"
  local body_len
  body_len=$(wc -c < "$body_file" | tr -d ' ')
  {
    printf 'HTTP/1.1 %s %s\r\n' "$status" "$(status_reason "$status")"
    printf 'Content-Length: %s\r\n' "$body_len"
    printf 'Connection: close\r\n'
    if [[ -n "$content_type" ]]; then
      printf 'Content-Type: %s\r\n' "$content_type"
    fi
    if [[ -f "$extra_headers_file" ]]; then
      while IFS= read -r line; do
        [[ -n "$line" ]] && printf '%s\r\n' "$line"
      done < "$extra_headers_file"
    fi
    printf '\r\n'
    if [[ "$method" != 'HEAD' ]]; then
      cat "$body_file"
    fi
  } > "$file"
}

write_json_response_file() {
  local file="$1"
  local method="$2"
  local status="$3"
  local json="$4"
  local body_file extra_headers
  body_file=$(mktemp)
  extra_headers=$(mktemp)
  printf '%s' "$json" > "$body_file"
  : > "$extra_headers"
  write_response_file "$file" "$method" "$status" 'application/json' "$body_file" "$extra_headers"
  rm -f "$body_file" "$extra_headers"
}

write_method_not_allowed_file() {
  local file="$1"
  local method="$2"
  local allow="$3"
  local body_file extra_headers separator='","'
  body_file=$(mktemp)
  extra_headers=$(mktemp)
  printf '{"error":"method_not_allowed","allow":["%s"]}' "${allow//, /$separator}" > "$body_file"
  printf 'Allow: %s\n' "$allow" > "$extra_headers"
  write_response_file "$file" "$method" 405 'application/json' "$body_file" "$extra_headers"
  rm -f "$body_file" "$extra_headers"
}

match_route() {
  local path="$1"
  MATCH_FOUND=0
  MATCH_ROUTE=''
  MATCH_ALLOW=''
  MATCH_HANDLER=''
  MATCH_KIND=''
  MATCH_PARAMS_FILE=$(mktemp)
  local normalized
  normalized=$(normalize_request_path "$path") || return 2
  local req_parts=()
  if [[ -n "$normalized" ]]; then
    while IFS= read -r line; do
      [[ -n "$line" ]] && req_parts+=("$line")
    done <<< "$normalized"
  fi
  local req_count=${#req_parts[@]}
  local best_score=-1
  local line route method handler kind
  while IFS=$'\t' read -r route method handler kind; do
    local route_trimmed="${route#/}"
    local route_parts=()
    if [[ "$route" != '/' ]]; then
      local seg
      IFS='/' read -r -a route_parts <<< "$route_trimmed"
      local filtered=()
      for seg in "${route_parts[@]}"; do
        [[ -n "$seg" ]] && filtered+=("$seg")
      done
      route_parts=("${filtered[@]}")
    fi
    (( ${#route_parts[@]} == req_count )) || continue
    local i literal_score=0 ok=1
    local tmp_params
    tmp_params=$(mktemp)
    for ((i=0; i<req_count; i++)); do
      local rseg="${route_parts[$i]}"
      local qseg="${req_parts[$i]}"
      if [[ "$rseg" == :* ]]; then
        printf '%s\t%s\n' "${rseg#:}" "$qseg" >> "$tmp_params"
      elif [[ "$rseg" == "$qseg" ]]; then
        literal_score=$((literal_score + 1))
      else
        ok=0
        break
      fi
    done
    if (( ok )) && (( literal_score > best_score )); then
      best_score=$literal_score
      MATCH_FOUND=1
      MATCH_ROUTE="$route"
      cp "$tmp_params" "$MATCH_PARAMS_FILE"
    fi
    rm -f "$tmp_params"
  done < "$ROUTE_TABLE"
  if (( MATCH_FOUND == 0 )); then
    return 1
  fi
  local methods=()
  while IFS=$'\t' read -r route method handler kind; do
    if [[ "$route" == "$MATCH_ROUTE" ]]; then
      methods+=("$method")
    fi
  done < "$ROUTE_TABLE"
  MATCH_ALLOW=$(join_by ', ' "${methods[@]}")
  return 0
}

find_handler_for_method() {
  local route="$1"
  local method="$2"
  local line r m handler kind
  local implicit_handler="" implicit_kind=""
  while IFS=$'\t' read -r r m handler kind; do
    if [[ "$r" == "$route" && "$m" == "$method" ]]; then
      MATCH_HANDLER="$handler"
      MATCH_KIND="$kind"
      return 0
    fi
    if [[ "$r" == "$route" && "$m" == "*" ]]; then
      implicit_handler="$handler"
      implicit_kind="$kind"
    fi
  done < "$ROUTE_TABLE"
  if [[ -n "$implicit_handler" ]]; then
    MATCH_HANDLER="$implicit_handler"
    MATCH_KIND="$implicit_kind"
    return 0
  fi
  return 1
}

# The handler's own variables, each ended by a null byte.
build_env_file() {
  local file="$1"
  local request_method="$2"
  local request_target="$3"
  local request_path="$4"
  local query_string="$5"
  local content_type="$6"
  local content_length="$7"
  local remote_addr="$8"
  local host_header="$9"
  local listen_addr="${10}"
  {
    printf 'REQUEST_METHOD=%s\0' "$request_method"
    printf 'REQUEST_URI=%s\0' "$request_target"
    printf 'REQUEST_PATH=%s\0' "$request_path"
    printf 'QUERY_STRING=%s\0' "$query_string"
    printf 'CONTENT_TYPE=%s\0' "$content_type"
    printf 'CONTENT_LENGTH=%s\0' "$content_length"
    printf 'REMOTE_ADDR=%s\0' "$remote_addr"
    local host_port_parts server_name server_port
    host_port_parts=$(split_host_port "${host_header:-$listen_addr}")
    server_name=${host_port_parts%%$'\t'*}
    server_port=${host_port_parts#*$'\t'}
    printf 'SERVER_NAME=%s\0' "$server_name"
    if [[ -n "$server_port" || -z "$server_name" ]]; then
      printf 'SERVER_PORT=%s\0' "$server_port"
    fi
    local line
    while IFS= read -r line; do
      printf 'PARAM_%s=%s\0' "$(env_key "${line%%$'\t'*}")" "${line#*$'\t'}"
    done < "$MATCH_PARAMS_FILE"
    local pair seen_queries
    seen_queries=$(mktemp)
    if [[ -n "$query_string" ]]; then
      IFS='&' read -r -a pairs <<< "$query_string"
      for pair in "${pairs[@]}"; do
        local k v k_decoded v_decoded envname
        k=${pair%%=*}
        if [[ "$pair" == *=* ]]; then
          v=${pair#*=}
        else
          v=''
        fi
        k_decoded=$(url_decode "$k")
        v_decoded=$(url_decode "$v")
        envname="QUERY_$(env_key "$k_decoded")"
        if ! grep -qxF "$envname" "$seen_queries" 2>/dev/null; then
          printf '%s\n' "$envname" >> "$seen_queries"
          printf '%s=%s\0' "$envname" "$v_decoded"
        fi
      done
    fi
    rm -f "$seen_queries"
    local seen_headers
    seen_headers=$(mktemp)
    while IFS=$'\t' read -r key value; do
      [[ -z "$key" || "$key" == 'content-type' || "$key" == 'content-length' ]] && continue
      local envname="HTTP_$(env_key "$key")"
      if ! grep -qxF "$envname" "$seen_headers" 2>/dev/null; then
        printf '%s\n' "$envname" >> "$seen_headers"
        printf '%s=%s\0' "$envname" "$value"
      fi
    done < "$REQUEST_HEADERS_FILE"
    rm -f "$seen_headers"
  } > "$file"
}

# Runs the handler in place of itself, with the variables of a file added to its environment, so that no shell
# sees any of the request. Says in another file why the handler did not start.
LAUNCHER='
my ($seconds, $env, $failed, $cwd, $path) = @ARGV;
open my $in, "<", $env or die "$env: $!";
{ local $/ = "\0"; while (<$in>) { chomp; my ($key, $value) = split /=/, $_, 2; $ENV{$key} = $value } }
if (chdir $cwd) { alarm $seconds; exec { $path } $path }
my $why = "$!";
open my $out, ">", $failed or die "$failed: $!";
print $out $why;
exit 127;
'

run_handler() {
  local handler_path="$1"
  local request_body_file="$2"
  local request_method="$3"
  local request_target="$4"
  local request_path="$5"
  local query_string="$6"
  local content_type="$7"
  local content_length="$8"
  local remote_addr="$9"
  local host_header="${10}"
  local listen_addr="${11}"
  local timeout_seconds="${12}"
  local body_out stderr_out env_file failed_file
  body_out=$(mktemp)
  stderr_out=$(mktemp)
  env_file=$(mktemp)
  failed_file=$(mktemp)
  build_env_file "$env_file" "$request_method" "$request_target" "$request_path" "$query_string" "$content_type" "$content_length" "$remote_addr" "$host_header" "$listen_addr"
  perl -e "$LAUNCHER" "$timeout_seconds" "$env_file" "$failed_file" "$(dirname "$handler_path")" "$handler_path" < "$request_body_file" > "$body_out" 2> "$stderr_out"
  HANDLER_EXIT_CODE=$?
  HANDLER_EXEC_ERROR=$(cat "$failed_file")
  HANDLER_STDOUT_FILE="$body_out"
  HANDLER_STDERR_FILE="$stderr_out"
  rm -f "$env_file" "$failed_file"
}

serve_static() {
  local response_file="$1"
  local method="$2"
  local handler_path="$3"
  local extra_headers
  extra_headers=$(mktemp)
  : > "$extra_headers"
  write_response_file "$response_file" "$method" 200 "$(content_type_for "$handler_path")" "$handler_path" "$extra_headers"
  rm -f "$extra_headers"
  printf '200'
}

find_directory_index() {
  local dir_path="$1"
  DIRECTORY_INDEX_KIND=''
  DIRECTORY_INDEX_PATH=''
  local candidate
  for candidate in "$dir_path/index.html" "$dir_path/index.htm"; do
    if [[ -f "$candidate" ]]; then
      DIRECTORY_INDEX_KIND='static'
      DIRECTORY_INDEX_PATH="$candidate"
      return 0
    fi
  done
  local name
  while IFS= read -r name; do
    [[ "$name" == index.* ]] || continue
    candidate="$dir_path/$name"
    if [[ -f "$candidate" && -x "$candidate" ]]; then
      DIRECTORY_INDEX_KIND='exec'
      DIRECTORY_INDEX_PATH="$candidate"
      return 0
    fi
  done < <(ls -1 "$dir_path" 2>/dev/null | sort)
  return 1
}

serve_executable_fallback() {
  local response_file="$1"
  local handler_path="$2"
  local request_body_file="$3"
  local request_method="$4"
  local request_target="$5"
  local request_path="$6"
  local query_string="$7"
  local content_type="$8"
  local content_length="$9"
  local peer="${10}"
  local host_header="${11}"
  local listen_addr="${12}"
  local timeout_seconds="${13}"
  run_handler "$handler_path" "$request_body_file" "$request_method" "$request_target" "$request_path" "$query_string" "$content_type" "$content_length" "$peer" "$host_header" "$listen_addr" "$timeout_seconds"
  if (( HANDLER_EXIT_CODE == 142 || HANDLER_EXIT_CODE == 124 )); then
    write_json_response_file "$response_file" "$request_method" 504 "{\"error\":\"handler_timeout\",\"timeout_seconds\":$timeout_seconds}"
    rm -f "$HANDLER_STDOUT_FILE" "$HANDLER_STDERR_FILE"
    printf '504'
    return
  fi
  if [[ -n "$HANDLER_EXEC_ERROR" ]]; then
    printf '  exec failed: %s: %s\n' "$handler_path" "$HANDLER_EXEC_ERROR" >&2
    write_json_response_file "$response_file" "$request_method" 502 "{\"error\":\"exec_failed\",\"message\":$(json_string "$HANDLER_EXEC_ERROR")}"
    rm -f "$HANDLER_STDOUT_FILE" "$HANDLER_STDERR_FILE"
    printf '502'
    return
  fi
  local status body_file extra_headers
  status=$(exit_to_status "$HANDLER_EXIT_CODE")
  body_file="$HANDLER_STDOUT_FILE"
  if [[ ! -s "$body_file" && "$HANDLER_EXIT_CODE" != '0' && -s "$HANDLER_STDERR_FILE" ]]; then
    body_file="$HANDLER_STDERR_FILE"
  fi
  extra_headers=$(mktemp)
  : > "$extra_headers"
  write_response_file "$response_file" "$request_method" "$status" 'application/json' "$body_file" "$extra_headers"
  if [[ -s "$HANDLER_STDERR_FILE" ]]; then
    local stderr_text
    stderr_text=$(tr -d '\r' < "$HANDLER_STDERR_FILE" | tr '\n' ' ')
    printf '  [handler stderr] %s\n' "$stderr_text" >&2
  fi
  rm -f "$extra_headers" "$HANDLER_STDOUT_FILE" "$HANDLER_STDERR_FILE"
  printf '%s' "$status"
}

SINGLE_USER='fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in.'

serve_dir_listing() {
  local response_file="$1"
  local method="$2"
  local dir_path="$3"
  local request_path="$4"
  local title="Index of $request_path"
  local body_file
  body_file=$(mktemp)
  printf '<!DOCTYPE html><html><head><title>%s</title></head><body><h1>%s</h1><ul>' "$title" "$title" > "$body_file"
  if [[ "$request_path" != '/' ]]; then
    printf '<li><a href="../">../</a></li>' >> "$body_file"
  fi
  local name
  while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    if [[ -d "$dir_path/$name" ]]; then
      printf '<li><a href="%s/">%s/</a></li>' "$name" "$name" >> "$body_file"
    else
      printf '<li><a href="%s">%s</a></li>' "$name" "$name" >> "$body_file"
    fi
  done < <(ls -1 "$dir_path" 2>/dev/null | sort)
  printf '</ul><footer><p>%s</p></footer></body></html>' "$SINGLE_USER" >> "$body_file"
  local extra_headers
  extra_headers=$(mktemp)
  : > "$extra_headers"
  write_response_file "$response_file" "$method" 200 'text/html; charset=utf-8' "$body_file" "$extra_headers"
  rm -f "$body_file" "$extra_headers"
  printf '200'
}

serve_filesystem_fallback() {
  local response_file="$1"
  local method="$2"
  local request_path="$3"
  local normalized="$4"
  local request_body_file="$5"
  local request_target="$6"
  local query_string="$7"
  local content_type="$8"
  local content_length="$9"
  local peer="${10}"
  local host_header="${11}"
  local listen_addr="${12}"
  local timeout_seconds="${13}"
  local route_dir_abs="$ROUTE_DIR_ABS"
  local fallback="$route_dir_abs"
  local seg
  if [[ -n "$normalized" ]]; then
    while IFS= read -r seg; do
      if [[ "$seg" == */* ]]; then
        write_json_response_file "$response_file" "$method" 404 "{\"error\":\"not_found\",\"path\":\"$(json_escape "$request_path")\"}"
        printf '404'
        return
      fi
      [[ -n "$seg" ]] && fallback="$fallback/$seg"
    done <<< "$normalized"
  fi
  if [[ -d "$fallback" ]]; then
    if find_directory_index "$fallback"; then
      if [[ -x "$DIRECTORY_INDEX_PATH" ]]; then
        serve_executable_fallback "$response_file" "$DIRECTORY_INDEX_PATH" "$request_body_file" "$method" "$request_target" "$request_path" "$query_string" "$content_type" "$content_length" "$peer" "$host_header" "$listen_addr" "$timeout_seconds"
        return
      fi
      if [[ "$DIRECTORY_INDEX_KIND" == 'static' ]]; then
        serve_static "$response_file" "$method" "$DIRECTORY_INDEX_PATH"
        return
      fi
      serve_executable_fallback "$response_file" "$DIRECTORY_INDEX_PATH" "$request_body_file" "$method" "$request_target" "$request_path" "$query_string" "$content_type" "$content_length" "$peer" "$host_header" "$listen_addr" "$timeout_seconds"
      return
    fi
    serve_dir_listing "$response_file" "$method" "$fallback" "$request_path"
    return
  fi
  if [[ -f "$fallback" ]]; then
    if [[ -x "$fallback" ]]; then
      serve_executable_fallback "$response_file" "$fallback" "$request_body_file" "$method" "$request_target" "$request_path" "$query_string" "$content_type" "$content_length" "$peer" "$host_header" "$listen_addr" "$timeout_seconds"
      return
    fi
    serve_static "$response_file" "$method" "$fallback"
    return
  fi
  local escaped_path
  escaped_path=$(json_escape "$request_path")
  write_json_response_file "$response_file" "$method" 404 "{\"error\":\"not_found\",\"path\":\"$escaped_path\"}"
  printf '404'
}

# Finds the handler for a method at a matched route, which for HEAD can be that of GET.
find_handler() {
  local route="$1"
  local method="$2"
  find_handler_for_method "$route" "$method" || { [[ "$method" == 'HEAD' ]] && find_handler_for_method "$route" 'GET'; }
}

# Runs or serves what find_handler found. The arguments are those of serve_executable_fallback without the handler.
answer_with_handler() {
  if [[ "$MATCH_KIND" == 'static' ]]; then
    serve_static "$1" "$3" "$MATCH_HANDLER"
  else
    serve_executable_fallback "$1" "$MATCH_HANDLER" "${@:2}"
  fi
}

# MCP (spec/MCP.md; section numbers below refer to it). Bash has no JSON, so this program reads the definition
# files, builds the equivalent request of a call and speaks the protocol. For the handler it calls this script
# again: see mcp_call. It is given what run_mcp passes, and runs in one of three modes:
#   start  checks the definition files and logs the tools
#   http   answers one message, given the files with its body and headers and the one for the answer
#   stdio  speaks MCP on stdin and stdout until its input ends
mcp_program() {
  cat <<'PYTHON'
import base64, collections, json, os, re, shutil, signal, subprocess, sys, tempfile, threading, time
from urllib.parse import quote, urlsplit

(MODE, TEMP, ROUTE_DIR, TIMEOUT, LISTEN_ADDR, SINGLE_USER, BASH, SCRIPT) = sys.argv[1:9]
ROUTE_TABLE = os.path.join(TEMP, "routes")
PROBLEMS = os.path.join(TEMP, "mcp-problems")
DEFINITION = "mcp.json"
HTTP_METHODS = ["GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"]
BODY_METHODS = ["POST", "PUT", "PATCH"]
CALL_METHODS = ["GET", *BODY_METHODS, "DELETE"]


def log(text):
    os.write(2, (text + "\n").encode("utf-8", "replace"))


def to_json(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8", "replace")


def from_json(data):
    """The value in some UTF-8 bytes, or a ValueError. Python alone would accept NaN, and numbers too big to keep."""
    def refuse(text):
        raise ValueError(f"{text} is not JSON")

    def number(text):
        value = float(text)
        return value if abs(value) != float("inf") else refuse(text)

    try:
        return json.loads(data.decode("utf-8"), parse_constant=refuse, parse_float=number)
    except RecursionError:
        raise ValueError("it is nested too deeply")


# Definition files (§2, §3, §5)

def is_object(value):
    return isinstance(value, dict)


def is_text(value):
    return isinstance(value, str)


def is_schema(value):
    return isinstance(value, (dict, bool))


def is_object_schema(value):
    if not is_object(value) or value.get("type") != "object":
        return False
    properties, required = value.get("properties", {}), value.get("required", [])
    return (is_object(properties) and all(map(is_schema, properties.values()))
            and isinstance(required, list) and all(map(is_text, required)))


def is_content_header(name):
    return name.lower() in ("content-type", "content-length")


FILE_FIELDS = {"tools": ("an object", is_object)}
ROOT_FIELDS = {
    "default": ('"include" or "exclude"', lambda value: value in ("include", "exclude")),
    "name": ("text", is_text),
    "instructions": ("text", is_text),
    **FILE_FIELDS,
}
ENTRY_FIELDS = {
    "name": ("1 to 64 of A-Z a-z 0-9 _ -", lambda value: is_text(value) and re.fullmatch("[A-Za-z0-9_-]{1,64}", value)),
    "title": ("text", is_text),
    "description": ("text", is_text),
    "path": ('a JSON Schema with "type": "object"', is_object_schema),
    "query": ('a JSON Schema with "type": "object", or false', lambda value: value is False or is_object_schema(value)),
    "headers": ('a JSON Schema with "type": "object"', is_object_schema),
    "body": ("a JSON Schema, true or false", is_schema),
    "contentType": ("a content type", lambda value: is_text(value) and not re.search("[\0\r\n]", value)),
    "method": ("an HTTP method", lambda value: value in HTTP_METHODS),
    "annotations": ("an object", is_object),
}

Route = collections.namedtuple("Route", "pattern method path")
Tool = collections.namedtuple("Tool", "name label route method content_type definition")


def check_fields(content, fields, where):
    for name, value in content.items():
        if name not in fields:
            raise ValueError(f'{where}unknown field "{name}"')
        expected, fits = fields[name]
        if not fits(value):
            raise ValueError(f'{where}"{name}" must be {expected}')


def read_routes():
    """The route table that the script wrote, by pattern and then method."""
    routes = {}
    with open(ROUTE_TABLE, "rb") as table:
        for line in table.read().decode("utf-8", "surrogateescape").split("\n")[:-1]:
            pattern, method, path, _ = line.split("\t")
            routes.setdefault((pattern, method), Route(pattern, method, path))
    return [routes[key] for key in sorted(routes)]


def is_executable(path):
    return os.stat(path).st_mode & 0o111 != 0


def is_method_file(path):
    return os.path.basename(path).upper() in HTTP_METHODS


def params_of(pattern):
    return list(dict.fromkeys(segment[1:] for segment in pattern.split("/") if segment.startswith(":")))


def definition_at(directory):
    """The definition file directly in the directory, or None. An executable one is a handler (§2.1)."""
    path = os.path.join(directory, DEFINITION)
    return path if os.path.isfile(path) and not is_executable(path) else None


def read_definition(path, routes):
    """What the file says, or an error that says why it is invalid (§5.1)."""
    directory = os.path.dirname(path)
    at_root = directory == ROUTE_DIR
    with open(path, "rb") as file:
        data = file.read()
    content = from_json(data[3:] if data.startswith(b"\xef\xbb\xbf") else data)
    if not is_object(content):
        raise ValueError("it must hold one JSON object")
    check_fields(content, ROOT_FIELDS if at_root else FILE_FIELDS, "")
    if at_root and "default" not in content:
        raise ValueError(f'"default" must be {ROOT_FIELDS["default"][0]}')
    names = os.listdir(directory)
    for key, entry in content.get("tools", {}).items():
        where = f'tools: "{key}": '
        handler = os.path.join(directory, key)
        if key not in names:
            raise ValueError(f"{where}there is no such file here")
        if not os.path.isfile(handler) or not (is_method_file(handler) or is_executable(handler)):
            raise ValueError(f"{where}this is not a handler")
        if isinstance(entry, bool):
            continue
        if not is_object(entry):
            raise ValueError(f"{where}must be true, false or an object")
        check_fields(entry, ENTRY_FIELDS, where)
        if "method" in entry and is_method_file(handler):
            raise ValueError(f'{where}"method" is only for a handler of all methods')
        # A handler added since startup has no route yet.
        pattern = next((route.pattern for route in routes if route.path == handler), handler[len(ROUTE_DIR):])
        for name in entry.get("path", {}).get("properties", {}):
            if name not in params_of(pattern):
                raise ValueError(f'{where}"path" has "{name}", which is no parameter of {pattern}')
        for name in entry.get("headers", {}).get("properties", {}):
            if is_content_header(name):
                raise ValueError(f'{where}"headers" cannot have {name}')
    return content


def tool_name(method, pattern):
    """§3."""
    segments = [re.sub("^:", "by_", segment) for segment in pattern.split("/") if segment]
    return re.sub("[^A-Za-z0-9_-]", "_", "_".join(([] if method == "*" else [method.lower()]) + segments))


def tool_of(route, entry):
    """The tool for a route; `entry` has what its definition file says about it (§3, §4.1)."""
    fixed = entry.get("method") if route.method == "*" else route.method
    params = params_of(route.pattern)
    properties, required = {}, []

    def offer(name, schema, needed):
        properties[name] = schema
        if needed:
            required.append(name)

    if params:
        written = entry.get("path", {})
        every = {**{name: {"type": "string"} for name in params}, **written.get("properties", {})}
        offer("path", {"type": "object", **written, "properties": every, "required": params, "additionalProperties": False}, True)
    query = entry.get("query", {"type": "object"})
    if query is not False:
        offer("query", query, bool(query.get("required")))
    if "headers" in entry:
        offer("headers", entry["headers"], bool(entry["headers"].get("required")))
    body = entry.get("body", fixed is None or fixed in BODY_METHODS)
    if body is True:
        offer("body", {"description": "The request body. Text is sent as it is, and any other value as JSON."}, False)
    elif body is not False:
        offer("body", body, True)
    if fixed is None:
        offer("method", {"type": "string", "enum": CALL_METHODS, "description": "Default: POST with a body, and GET without."}, False)
    label = f"{route.method} {route.pattern}"
    name = entry.get("name") or tool_name(route.method, route.pattern)
    definition = {
        "name": name,
        **{key: entry[key] for key in ("title",) if key in entry},
        "description": entry.get("description", route.pattern if route.method == "*" else label),
        "inputSchema": {
            "type": "object",
            "properties": properties,
            **({"required": required} if required else {}),
            "additionalProperties": False,
        },
        **{key: entry[key] for key in ("annotations",) if key in entry},
    }
    return Tool(name, label, route, fixed, entry.get("contentType"), definition)


class Loaded:
    """What the definition files say now (§5.3). `root` is None when MCP is off or `root_problem` is set."""

    def __init__(self):
        self.routes = read_routes()
        self.invalid = []
        self.left_out = []
        self.tools = []
        self.files = {}
        self.root, self.root_problem = self.file(ROUTE_DIR)
        if self.root is None and self.root_problem is None:
            return
        named = {}
        for route in self.routes:
            content, problem = self.file(os.path.dirname(route.path))
            if problem or self.root_problem:
                continue
            derived = self.root["default"] == "include" and route.method not in ("HEAD", "OPTIONS")
            entry = (content or {}).get("tools", {}).get(os.path.basename(route.path), derived)
            if entry is not False:
                tool = tool_of(route, {} if entry is True else entry)
                named.setdefault(tool.name, []).append(tool)
                self.tools.append(tool)
        for name, same in named.items():
            why = "is too long" if len(name) > 64 else "is not unique" if len(same) > 1 else None
            if why:
                self.left_out.append(f"tool name {name} {why}, so MCP leaves out: {', '.join(tool.label for tool in same)}")
                self.tools = [tool for tool in self.tools if tool.name != name]

    def file(self, directory):
        """The content and the problem of the definition file there."""
        if directory not in self.files:
            content = problem = None
            try:
                path = definition_at(directory)
                content = path and read_definition(path, self.routes)
            except (OSError, ValueError) as error:
                problem = f"{os.path.join(directory, DEFINITION)}: {error}"
                self.invalid.append(problem)
            self.files[directory] = (content, problem)
        return self.files[directory]


loading = threading.Lock()


def current_tools():
    """What the files say, with each problem logged when it appears. Over HTTP every request has a process of its
    own, so the known problems are in a file."""
    with loading:
        loaded = Loaded()
        problems = loaded.invalid + loaded.left_out
        known = []
        if os.path.exists(PROBLEMS):
            with open(PROBLEMS, "rb") as file:
                known = json.loads(file.read())
        for problem in problems:
            if problem not in known:
                log(f"mcp: {problem}")
        if problems != known:
            with open(PROBLEMS, "wb") as file:
                file.write(json.dumps(problems).encode())
        return loaded


def start():
    """§5.2. Says whether MCP is on."""
    loaded = current_tools()
    if loaded.invalid:
        log("fsrouter: not started, because of an invalid MCP definition: see above")
        sys.exit(1)
    for tool in loaded.tools:
        log(f"MCP  {tool.name}  →  {tool.label}")
    return loaded.root is not None


# Calls (§4)

class ArgumentProblem(Exception):
    pass


class Cancelled(Exception):
    pass


Request = collections.namedtuple("Request", "method target path headers content_type body")


def equivalent_request(tool, given):
    """§4.2, or an ArgumentProblem (§4.3)."""
    offered = tool.definition["inputSchema"]
    for name in given:
        if name not in offered["properties"]:
            raise ArgumentProblem(f"unknown argument {name}; expected {', '.join(offered['properties']) or 'none'}")

    def group(name):
        value = given.get(name, {})
        if not is_object(value):
            raise ArgumentProblem(f"{name} must be an object")
        return value

    def scalar(value, problem):
        if is_text(value):
            return value
        if isinstance(value, (bool, int, float)):
            return json.dumps(value)
        raise ArgumentProblem(problem)

    def encode(value, where):
        try:
            return quote(value.encode("utf-8"), safe="")
        except UnicodeEncodeError:
            raise ArgumentProblem(f"{where} is not valid Unicode")

    params = params_of(tool.route.pattern)
    values = group("path")
    for name in values:
        if name not in params:
            raise ArgumentProblem(f"unknown parameter path.{name}")
    segments = []
    for segment in filter(None, tool.route.pattern.split("/")):
        if not segment.startswith(":"):
            segments.append(quote(os.fsencode(segment), safe=""))
            continue
        name, where = segment[1:], f"path.{segment[1:]}"
        if name not in values:
            raise ArgumentProblem(f"{where} is required")
        value = scalar(values[name], f"{where} must be text, a number or a boolean")
        # The script refuses a path with a line break, over HTTP too.
        if value in ("", ".") or re.search("[\0\n]", value) or ".." in re.split(r"[\\/]", value):
            raise ArgumentProblem(f"{where} is not a usable path segment")
        segments.append(encode(value, where))
    for name in offered.get("required", []):
        if name not in given:
            raise ArgumentProblem(f"{name} is required")

    query = []
    for name, value in group("query").items():
        for item in value if isinstance(value, list) else [value]:
            text = scalar(item, f"query.{name} must be text, a number, a boolean or an array of these")
            query.append(f"{encode(name, 'query')}={encode(text, f'query.{name}')}")

    headers = {}
    for name, value in group("headers").items():
        if not re.fullmatch(r"[A-Za-z0-9!#$%&'*+.^_`|~-]+", name) or is_content_header(name):
            raise ArgumentProblem(f"headers.{name} is not allowed")
        problem = f"headers.{name} must be one line of text, a number or a boolean"
        text = scalar(value, problem)
        if re.search("[\0\r\n]", text):
            raise ArgumentProblem(problem)
        headers[name.lower()] = text

    method = given.get("method")
    if "method" in given and method not in CALL_METHODS:
        raise ArgumentProblem(f"method must be one of {', '.join(CALL_METHODS)}")
    body, content_type = None, ""
    if "body" in given:
        text = is_text(given["body"])
        body = given["body"].encode("utf-8", "replace") if text else to_json(given["body"])
        content_type = tool.content_type
        if content_type is None:
            content_type = "text/plain; charset=utf-8" if text else "application/json"
    path = "/" + "/".join(segments)
    return Request(
        method=tool.method or method or ("GET" if body is None else "POST"),
        target=path + ("?" + "&".join(query) if query else ""),
        path=path,
        headers=headers,
        content_type=content_type,
        body=body,
    )


class Call:
    """One request of a client, which can be cancelled while its handler runs. `host` is the Host header of the
    connection that carried it."""

    def __init__(self, id=None, host="", listen_addr="", own_group=False):
        self.id, self.host, self.listen_addr, self.own_group = id, host, listen_addr, own_group
        self.lock = threading.Lock()
        self.cancelled = False
        self.child = None

    def cancel(self):
        with self.lock:
            self.cancelled = True
            if self.child and self.child.returncode is None:
                os.killpg(self.child.pid, signal.SIGKILL)

    def running(self):
        with self.lock:
            return self.child.poll() is None

    def run(self, tool, request):
        """Has the script run the handler, and returns the HTTP response it wrote."""
        scratch = tempfile.mkdtemp()
        try:
            headers = "".join(f"{name}\t{value}\n" for name, value in request.headers.items())
            for name, data in [("target", request.target), ("headers", headers), ("body", request.body or b"")]:
                with open(os.path.join(scratch, name), "wb") as file:
                    file.write(data if isinstance(data, bytes) else data.encode("utf-8", "replace"))
            length = "" if request.body is None else str(len(request.body))
            command = [BASH, SCRIPT, "--mcp-call", ROUTE_TABLE, scratch, tool.route.path, request.method,
                       request.content_type, length, self.host, self.listen_addr, TIMEOUT]
            with self.lock:
                if self.cancelled:
                    raise Cancelled
                self.child = subprocess.Popen(
                    command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, start_new_session=self.own_group
                )
            # Only with the lock, so that `cancel` cannot kill another process that got this id.
            while self.running():
                time.sleep(0.01)
            if self.cancelled:
                raise Cancelled
            with open(os.path.join(scratch, "response"), "rb") as file:
                return file.read()
        finally:
            shutil.rmtree(scratch, ignore_errors=True)


def text_content(text):
    return {"type": "text", "text": text}


def content_of(content_type, body, path):
    """§4.4."""
    try:
        return text_content(body.decode("utf-8"))
    except UnicodeDecodeError:
        pass
    mime_type = content_type.split(";")[0]
    data = base64.b64encode(body).decode()
    kind = mime_type.split("/")[0]
    if kind in ("image", "audio"):
        return {"type": kind, "data": data, "mimeType": mime_type}
    # Handler output is labelled JSON whatever it is, and JSON would have been text.
    if mime_type == "application/json":
        mime_type = "application/octet-stream"
    return {"type": "resource", "resource": {"uri": f"fsrouter:{path}", "mimeType": mime_type, "blob": data}}


def call_tool(tool, given, call):
    try:
        request = equivalent_request(tool, given)
    except ArgumentProblem as problem:
        report = to_json({"error": "invalid_arguments", "message": str(problem)}).decode()
        return {"content": [text_content(report)], "isError": True}
    started = time.monotonic()
    head, _, body = call.run(tool, request).partition(b"\r\n\r\n")
    first, *lines = head.decode().split("\r\n")
    status = int(first.split(" ")[1])
    content_type = dict(line.split(": ", 1) for line in lines)["Content-Type"]
    log(f"mcp: {request.method} {request.target} → {status} ({time.monotonic() - started:.6f}s)")
    return {
        "content": [content_of(content_type, body, request.path)],
        "isError": status >= 400,
        "_meta": {"fsrouter/status": status},
    }


# Messages (§6)

MCP_VERSION = "1.0.0"
REVISION = "2026-07-28"
EARLIER = ["2025-11-25", "2025-06-18"]
REVISIONS = [REVISION, *EARLIER]
META = "io.modelcontextprotocol/"


class RpcError(Exception):
    """An error to answer with: `code` is JSON-RPC's, `status` HTTP's."""

    def __init__(self, code, message, status=200, data=None):
        super().__init__(message)
        self.status = status
        self.content = {"code": code, "message": message, **({} if data is None else {"data": data})}


def reply(id, result):
    return {"jsonrpc": "2.0", "id": id, "result": result}


def error_reply(id, error):
    """The answer and its HTTP status. Any other error is a mistake in here, or a file that went away."""
    if not isinstance(error, RpcError):
        log(f"error: mcp: {error!r}")
        error = RpcError(-32603, "Internal error")
    return {"jsonrpc": "2.0", **({} if id is None else {"id": id}), "error": error.content}, error.status


def parse_message(data):
    try:
        message = from_json(data)
    except ValueError:
        raise RpcError(-32700, "Parse error", 400)
    if is_object(message):
        id = message.get("id", "")
        id_fits = is_text(id) or (isinstance(id, (int, float)) and not isinstance(id, bool) and id == int(id))
        if message.get("jsonrpc") == "2.0" and is_text(message.get("method")) and id_fits and is_object(message.get("params", {})):
            return message
    raise RpcError(-32600, "Invalid request: expected one JSON-RPC request or notification", 400)


def meta_of(message, name):
    meta = message.get("params", {}).get("_meta")
    return meta.get(META + name) if is_object(meta) else None


def unsupported_version(version):
    return RpcError(-32022, "Unsupported protocol version", 400, {"supported": REVISIONS, "requested": version})


def check_meta(message):
    """The metadata that revision 2026-07-28 wants in each request."""
    version = meta_of(message, "protocolVersion")
    if version is None:
        raise RpcError(-32602, f"Missing _meta {META}protocolVersion. Supported: {', '.join(REVISIONS)}", 400)
    if version not in REVISIONS:
        raise unsupported_version(version)
    if not is_object(meta_of(message, "clientCapabilities")):
        raise RpcError(-32602, f"Missing _meta {META}clientCapabilities", 400)


def check_headers(message, headers):
    """The headers that revision 2026-07-28 wants to match the message."""
    expected = {"MCP-Protocol-Version": meta_of(message, "protocolVersion"), "Mcp-Method": message["method"]}
    if message["method"] == "tools/call":
        expected["Mcp-Name"] = message.get("params", {}).get("name")
    for name, value in expected.items():
        header = headers.get(name.lower())
        if header is None:
            raise RpcError(-32020, f"Header mismatch: {name} is missing", 400)
        encoded = re.fullmatch(r"=\?base64\?(.*)\?=", header)
        try:
            given = base64.b64decode(encoded[1]).decode() if encoded else header
        except ValueError:
            given = None
        if value is not None and given != value:
            raise RpcError(-32020, f"Header mismatch: {name} '{header}' does not match the body", 400)


def result_of(message, call, earlier):
    """The result for one request. `earlier` is for a client that opened with `initialize`."""
    loaded = current_tools()
    root = loaded.root or {}
    method, params = message["method"], message.get("params", {})
    server_info = {"name": root.get("name", "fsrouter"), "version": MCP_VERSION}
    instructions = "\n\n".join(filter(None, [SINGLE_USER, root.get("instructions")]))
    capabilities = {"tools": {}}
    uncached = {"ttlMs": 0, "cacheScope": "private"}

    def complete(result):
        return {"resultType": "complete", **result, "_meta": {**result.get("_meta", {}), f"{META}serverInfo": server_info}}

    if method == "server/discover":
        return complete({"supportedVersions": REVISIONS, "capabilities": capabilities, "instructions": instructions, **uncached})
    if earlier and method == "initialize":
        asked = params.get("protocolVersion")
        version = asked if asked in EARLIER else EARLIER[0]
        return {"protocolVersion": version, "capabilities": capabilities, "serverInfo": server_info, "instructions": instructions}
    if earlier and method == "ping":
        return {}
    if method not in ("tools/list", "tools/call"):
        raise RpcError(-32601, f"Method not found: {method}", 200 if earlier else 404)
    if loaded.root is None:
        raise RpcError(-32603, loaded.root_problem or f"there is no {os.path.join(ROUTE_DIR, DEFINITION)}")
    if method == "tools/list":
        return complete({"tools": [tool.definition for tool in loaded.tools], **uncached})
    name, given = params.get("name"), params.get("arguments", {})
    if not is_text(name):
        raise RpcError(-32602, "Invalid params: name must be text")
    if not is_object(given):
        raise RpcError(-32602, "Invalid params: arguments must be an object")
    for tool in loaded.tools:
        if tool.name == name:
            return complete(call_tool(tool, given, call))
    raise RpcError(-32602, f"Unknown tool: {name}")


# HTTP (§7.1)

def origin_allowed(origin):
    """Whether a page at this `Origin` is on this computer."""
    if origin is None:
        return True
    try:
        host = urlsplit(origin).hostname or ""
    except ValueError:
        return False
    return host in ("localhost", "::1") or re.fullmatch(r"127\.\d+\.\d+\.\d+", host) is not None


def answer_http(body_path, headers_path, answer_path):
    """Answers one message: the JSON goes to a file, which stays empty when there is none, and the status to stdout."""
    headers = {}
    with open(headers_path, "rb") as file:
        for line in file.read().decode("utf-8", "replace").split("\n"):
            name, tab, value = line.partition("\t")
            if tab:
                headers.setdefault(name, value.strip())
    id = None
    try:
        if not origin_allowed(headers.get("origin")):
            raise RpcError(-32600, "Origin is not on this computer", 403)
        with open(body_path, "rb") as file:
            message = parse_message(file.read())
        id = message.get("id")
        if id is None:
            print(202)
            return
        version = headers.get("mcp-protocol-version")
        modern = meta_of(message, "protocolVersion") is not None
        earlier = not modern and (message["method"] == "initialize" or version in EARLIER)
        if not earlier:
            if not modern and version is not None and version not in REVISIONS:
                raise unsupported_version(version)
            check_headers(message, headers)
            check_meta(message)
        call = Call(id, headers.get("host", ""), LISTEN_ADDR)
        answer, status = reply(id, result_of(message, call, earlier)), 200
    except Exception as error:
        answer, status = error_reply(id, error)
    with open(answer_path, "wb") as file:
        file.write(to_json(answer))
    print(status)


# stdio (§7.2)

class Stop(Exception):
    pass


def serve_stdio():
    writing = threading.Lock()
    running = {}
    opened = False
    reading = True

    def write(message):
        with writing:
            try:
                sys.stdout.buffer.write(to_json(message) + b"\n")
                sys.stdout.buffer.flush()
            except BrokenPipeError:
                # The client may leave before it has read everything.
                pass

    def answer(call, message, earlier):
        try:
            if not earlier:
                check_meta(message)
            result = reply(call.id, result_of(message, call, earlier))
        except Exception as error:
            result = None if isinstance(error, Cancelled) else error_reply(call.id, error)[0]
        if result and not call.cancelled:
            write(result)
        running.pop(call, None)

    def stop(number, frame):
        if reading:
            raise Stop

    try:
        for number in (signal.SIGINT, signal.SIGTERM):
            signal.signal(number, stop)
        for line in sys.stdin.buffer:
            if not line.strip():
                continue
            try:
                message = parse_message(line)
            except RpcError as error:
                write(error_reply(None, error)[0])
                continue
            if "id" not in message:
                if message["method"] == "notifications/cancelled":
                    for call in list(running):
                        if call.id == message.get("params", {}).get("requestId"):
                            call.cancel()
                continue
            opened = opened or message["method"] == "initialize"
            call = Call(message["id"], own_group=True)
            earlier = opened and meta_of(message, "protocolVersion") is None
            running[call] = threading.Thread(target=answer, args=(call, message, earlier), daemon=True)
            running[call].start()
        reading = False
    except Stop:
        reading = False
    deadline = time.monotonic() + 5
    for thread in list(running.values()):
        thread.join(max(0, deadline - time.monotonic()))
    for call, thread in list(running.items()):
        call.cancel()
        thread.join(1)


if MODE == "start":
    start()
elif MODE == "http":
    answer_http(*sys.argv[9:])
else:
    try:
        if not start():
            log(f"fsrouter: MCP_STDIO needs {os.path.join(ROUTE_DIR, DEFINITION)}")
            sys.exit(1)
        log(f"speaking MCP on stdin and stdout\n{SINGLE_USER}")
        serve_stdio()
    finally:
        shutil.rmtree(TEMP, ignore_errors=True)
    # Not sys.exit: it would wait for a client that does not read.
    os._exit(0)
PYTHON
}

# Isolated, so that a json.py in the current directory is not used, and in UTF-8 whatever the locale is.
run_mcp() {
  local mode="$1"
  local listen_addr="$2"
  local timeout_seconds="$3"
  local run='command'
  [[ "$mode" == 'stdio' ]] && run='exec'
  "$run" python3 -I -X utf8 -c "$(mcp_program)" "$mode" "$SERVER_TMPDIR" "$ROUTE_DIR_ABS" "$timeout_seconds" "$listen_addr" "$SINGLE_USER" "$BASH" "${BASH_SOURCE[0]}" "${@:4}"
}

# An executable mcp.json is a handler (§2.1).
mcp_is_on() {
  [[ -f "$ROUTE_DIR_ABS/mcp.json" && ! -x "$ROUTE_DIR_ABS/mcp.json" ]]
}

# Whether MCP answers this method at /mcp.json (§7.1).
is_mcp_request() {
  mcp_is_on || return 1
  case "$1" in
    POST|DELETE) return 0 ;;
    GET) grep -qi '^accept'$'\t''.*text/event-stream' "$REQUEST_HEADERS_FILE" ;;
    *) return 1 ;;
  esac
}

answer_mcp() {
  local response_file="$1"
  local request_body_file="$2"
  local listen_addr="$3"
  local timeout_seconds="$4"
  local answer_file status content_type='application/json'
  answer_file=$(mktemp)
  status=$(run_mcp http "$listen_addr" "$timeout_seconds" "$request_body_file" "$REQUEST_HEADERS_FILE" "$answer_file") || status='500'
  [[ -s "$answer_file" ]] || content_type=''
  write_response_file "$response_file" 'POST' "$status" "$content_type" "$answer_file" ''
  rm -f "$answer_file"
  printf '%s' "$status"
}

# Answers the equivalent request of an MCP call (§4) as handle_request would, but only when it reaches the handler
# of the tool. The scratch directory has the target, headers and body, and gets the response.
mcp_call() {
  ROUTE_TABLE="$1"
  SCRATCH_DIR="$2"
  local handler="$3"
  local request_method="$4"
  local content_type="$5"
  local content_length="$6"
  local host_header="$7"
  local listen_addr="$8"
  local timeout_seconds="$9"
  local request_target request_path query_string=''
  IFS= read -r request_target < "$SCRATCH_DIR/target"
  request_path="${request_target%%\?*}"
  [[ "$request_target" == *\?* ]] && query_string="${request_target#*\?}"
  REQUEST_HEADERS_FILE="$SCRATCH_DIR/headers"
  if match_route "$request_path" && find_handler "$MATCH_ROUTE" "$request_method" && [[ "$MATCH_HANDLER" == "$handler" ]]; then
    answer_with_handler "$SCRATCH_DIR/response" "$SCRATCH_DIR/body" "$request_method" "$request_target" "$request_path" "$query_string" "$content_type" "$content_length" '' "$host_header" "$listen_addr" "$timeout_seconds"
  else
    write_json_response_file "$SCRATCH_DIR/response" "$request_method" 404 "{\"error\":\"not_found\",\"path\":$(json_string "$request_path")}"
  fi
}

handle_request() {
  local req_fifo="$1"
  local resp_fifo="$2"
  local peer="$3"
  local listen_addr="$4"
  local timeout_seconds="$5"
  local started
  started=$(python3 -c 'import time; print(time.time())')
  REQUEST_HEADERS_FILE=$(mktemp)
  # Set by match_route, which a refused path does not reach.
  MATCH_PARAMS_FILE=''
  local request_line
  if ! IFS= read -r -u 3 request_line; then
    rm -f "$REQUEST_HEADERS_FILE"
    return 0
  fi
  request_line=${request_line%$'\r'}
  local request_method request_target request_version
  if [[ ! "$request_line" =~ ^([^[:space:]]+)[[:space:]]+([^[:space:]]+)[[:space:]]+(HTTP/[0-9.]+)$ ]]; then
    local bad_request_file
    bad_request_file=$(mktemp)
    write_json_response_file "$bad_request_file" 'GET' 400 '{"error":"bad_request"}'
    cat "$bad_request_file" >&4
    rm -f "$bad_request_file"
    rm -f "$REQUEST_HEADERS_FILE"
    return 0
  fi
  request_method="${BASH_REMATCH[1]}"
  request_target="${BASH_REMATCH[2]}"
  request_version="${BASH_REMATCH[3]}"
  request_method=$(printf '%s' "$request_method" | tr '[:lower:]' '[:upper:]')
  local line
  while IFS= read -r -u 3 line; do
    line=${line%$'\r'}
    [[ -z "$line" ]] && break
    if [[ "$line" == *:* ]]; then
      local key="${line%%:*}"
      local value="${line#*:}"
      value="${value# }"
      printf '%s\t%s\n' "$(printf '%s' "$key" | tr '[:upper:]' '[:lower:]')" "$value" >> "$REQUEST_HEADERS_FILE"
    fi
  done
  local request_path="$request_target"
  local query_string=''
  if [[ "$request_target" == *\?* ]]; then
    request_path="${request_target%%\?*}"
    query_string="${request_target#*\?}"
  fi
  [[ -n "$request_path" ]] || request_path='/'
  local content_length='0'
  local content_type=''
  local host_header=''
  while IFS=$'\t' read -r key value; do
    [[ "$key" == 'content-length' ]] && content_length="$value"
    [[ "$key" == 'content-type' ]] && content_type="$value"
    [[ "$key" == 'host' ]] && host_header="$value"
  done < "$REQUEST_HEADERS_FILE"
  [[ "$content_length" =~ ^[0-9]+$ ]] || content_length='0'
  local request_body_file
  request_body_file=$(mktemp)
  if (( content_length > 0 )); then
    dd bs=1 count="$content_length" <&3 > "$request_body_file" 2>/dev/null
  else
    : > "$request_body_file"
  fi
  local response_tmp
  response_tmp=$(mktemp)
  local status='500'
  local normalized_segs
  if ! normalized_segs=$(normalize_request_path "$request_path"); then
    status='400'
    write_json_response_file "$response_tmp" "$request_method" 400 "{\"error\":\"invalid_path\",\"path\":\"$(json_escape "$request_path")\"}"
  elif [[ "$normalized_segs" == 'mcp.json' ]] && is_mcp_request "$request_method"; then
    if [[ "$request_method" == 'POST' ]]; then
      status=$(answer_mcp "$response_tmp" "$request_body_file" "$listen_addr" "$timeout_seconds")
    else
      status='405'
      write_method_not_allowed_file "$response_tmp" "$request_method" 'GET, POST'
    fi
  elif ! match_route "$request_path"; then
    status=$(serve_filesystem_fallback "$response_tmp" "$request_method" "$request_path" "$normalized_segs" "$request_body_file" "$request_target" "$query_string" "$content_type" "$content_length" "$peer" "$host_header" "$listen_addr" "$timeout_seconds")
  elif find_handler "$MATCH_ROUTE" "$request_method"; then
    status=$(answer_with_handler "$response_tmp" "$request_body_file" "$request_method" "$request_target" "$request_path" "$query_string" "$content_type" "$content_length" "$peer" "$host_header" "$listen_addr" "$timeout_seconds")
  else
    status='405'
    write_method_not_allowed_file "$response_tmp" "$request_method" "$MATCH_ALLOW"
  fi
  log_result "$request_method" "$request_path" "$status" "$started"
  cat "$response_tmp" >&4
  rm -f "$response_tmp" "$request_body_file" "$REQUEST_HEADERS_FILE" "$MATCH_PARAMS_FILE"
}

parse_listen_addr() {
  local addr="$1"
  if [[ "$addr" =~ ^:([0-9]+)$ ]]; then
    printf '0.0.0.0\t%s\n' "${BASH_REMATCH[1]}"
  elif [[ "$addr" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
    printf '%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  elif [[ "$addr" =~ ^([^:]+):([0-9]+)$ ]]; then
    printf '%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  else
    printf '%s\t8080\n' "$addr"
  fi
}

cleanup() {
  if [[ -n "${NC_PID:-}" ]]; then
    kill "$NC_PID" 2>/dev/null
    wait "$NC_PID" 2>/dev/null
    NC_PID=""
  fi
  exec 3>&- 2>/dev/null
  exec 4>&- 2>/dev/null
  [[ -n "${ROUTE_TABLE:-}" && -f "$ROUTE_TABLE" ]] && rm -f "$ROUTE_TABLE"
  [[ -n "${SERVER_TMPDIR:-}" && -d "$SERVER_TMPDIR" ]] && rm -rf "$SERVER_TMPDIR"
}

main() {
  local route_dir listen_addr timeout_seconds
  route_dir=$(env_or 'ROUTE_DIR' './routes')
  listen_addr=$(env_or 'LISTEN_ADDR' '127.0.0.1:8080')
  timeout_seconds=$(parse_timeout "$(env_or 'COMMAND_TIMEOUT' '30')")
  case "${MCP_STDIO:-0}" in
    0|1) ;;
    *) printf 'fsrouter: invalid MCP_STDIO: %s\n' "$MCP_STDIO" >&2; return 1 ;;
  esac
  if ! build_route_table "$route_dir"; then
    printf 'failed to scan %s\n' "$route_dir" >&2
    return 1
  fi
  print_routes "$route_dir"
  SERVER_TMPDIR=$(mktemp -d)
  mv "$ROUTE_TABLE" "$SERVER_TMPDIR/routes"
  ROUTE_TABLE="$SERVER_TMPDIR/routes"
  trap 'cleanup; exit 0' INT TERM
  trap 'cleanup' EXIT
  if [[ "${MCP_STDIO:-0}" == '1' ]]; then
    # In place of this shell, so that signals reach it. It removes SERVER_TMPDIR.
    run_mcp stdio '' "$timeout_seconds"
  fi
  if mcp_is_on; then
    run_mcp start "$listen_addr" "$timeout_seconds" || return 1
  fi
  local host_port host port
  host_port=$(parse_listen_addr "$listen_addr")
  host=${host_port%%$'\t'*}
  port=${host_port#*$'\t'}
  printf 'listening on %s (timeout %ss)\n%s\n' "$listen_addr" "$timeout_seconds" "$SINGLE_USER" >&2
  case "$listen_addr" in
    127.*|localhost:*|'[::1]:'*) ;;
    *) printf 'LISTEN_ADDR=%s also lets other computers in, which fsrouter is not meant for. Use 127.0.0.1.\n' "$listen_addr" >&2 ;;
  esac
  local req_fifo="$SERVER_TMPDIR/request.fifo"
  local resp_fifo="$SERVER_TMPDIR/response.fifo"
  rm -f "$req_fifo" "$resp_fifo"
  mkfifo "$req_fifo" "$resp_fifo"
  exec 3<> "$req_fifo"
  exec 4<> "$resp_fifo"
  nc -lk "$host" "$port" <&4 >&3 &
  NC_PID=$!
  while true; do
    handle_request "$req_fifo" "$resp_fifo" "" "$listen_addr" "$timeout_seconds"
  done
}

if [[ "${1-}" == '--mcp-call' ]]; then
  mcp_call "${@:2}" > /dev/null
else
  main "$@"
fi
