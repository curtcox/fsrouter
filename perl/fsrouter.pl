#!/usr/bin/env perl
use strict;
use warnings;
use B ();
use Cwd qw(abs_path getcwd);
use Encode qw(decode encode);
use Errno qw(EAGAIN EINTR EINVAL);
use File::Find;
use File::Spec;
use IO::Handle;
use IO::Select;
use IO::Socket::INET;
use JSON::PP ();
use MIME::Base64 qw(decode_base64 encode_base64);
use POSIX qw(:sys_wait_h WNOHANG _exit setpgid setsid strftime dup2);
use Socket qw(MSG_PEEK SOL_SOCKET SO_REUSEADDR);
use Time::HiRes qw(time sleep);

my %HTTP_METHODS = map { $_ => 1 } qw(GET HEAD POST PUT DELETE PATCH OPTIONS);
my %MIME_TYPES = (
    '.json' => 'application/json',
    '.txt'  => 'text/plain',
    '.html' => 'text/html',
    '.js'   => 'application/javascript',
    '.css'  => 'text/css',
    '.xml'  => 'application/xml',
    '.png'  => 'image/png',
    '.jpg'  => 'image/jpeg',
    '.jpeg' => 'image/jpeg',
    '.gif'  => 'image/gif',
    '.svg'  => 'image/svg+xml',
);

sub env_or {
    my ($key, $fallback) = @_;
    my $value = $ENV{$key};
    return defined($value) && $value ne '' ? $value : $fallback;
}

sub uri_unescape {
    my ($value) = @_;
    $value = '' if !defined $value;
    $value =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
    return $value;
}

sub parse_timeout {
    my ($value) = @_;
    return 30 if !defined($value) || $value !~ /^\d+$/ || $value <= 0;
    return int($value);
}

sub normalize_request_path {
    my ($path) = @_;
    $path =~ s{/+}{/}g;
    $path = '/' if $path eq '';
    $path =~ s{/$}{} if $path ne '/';
    my @segs;
    for my $segment (split m{/}, $path) {
        next if $segment eq '';
        my $decoded = uri_unescape($segment);
        # An encoded separator can hide a ".." inside one segment.
        die "invalid_path\n" if $decoded =~ /\0/ || grep { $_ eq '..' } split m{[/\\]}, $decoded;
        push @segs, $decoded;
    }
    return \@segs;
}

sub new_node {
    my ($param_name) = @_;
    return {
        literal => {},
        param => undef,
        param_name => defined($param_name) ? $param_name : '',
        handlers => {},
        implicit_handler => undef,
    };
}

sub build_tree {
    my ($route_dir) = @_;
    my $abs_dir = abs_path($route_dir);
    die "route_dir_not_found\n" if !defined $abs_dir || !-d $abs_dir;

    my $root = new_node();
    find(
        {
            follow => 1,
            no_chdir => 1,
            wanted => sub {
                return if !-f $_;
                my $full = $File::Find::name;
                my ($filename) = $full =~ m{([^/]+)$};
                my $method = uc($filename // '');

                if ($HTTP_METHODS{$method}) {
                    my $parent = $full;
                    $parent =~ s{[^/]+$}{};
                    $parent =~ s{/$}{};
                    my $rel = File::Spec->abs2rel($parent, $abs_dir);
                    my @parts = grep { $_ ne '' && $_ ne '.' } File::Spec->splitdir($rel);
                    my $cur = $root;
                    for my $seg (@parts) {
                        if ($seg =~ /^:(.+)$/) {
                            if (!defined $cur->{param}) {
                                $cur->{param} = new_node($1);
                            }
                            $cur = $cur->{param};
                        } else {
                            $cur->{literal}{$seg} ||= new_node();
                            $cur = $cur->{literal}{$seg};
                        }
                    }
                    $cur->{handlers}{$method} = $full;
                } elsif (is_executable($full)) {
                    my $rel = File::Spec->abs2rel($full, $abs_dir);
                    my @parts = grep { $_ ne '' && $_ ne '.' } File::Spec->splitdir($rel);
                    my $cur = $root;
                    for my $seg (@parts) {
                        if ($seg =~ /^:(.+)$/) {
                            if (!defined $cur->{param}) {
                                $cur->{param} = new_node($1);
                            }
                            $cur = $cur->{param};
                        } else {
                            $cur->{literal}{$seg} ||= new_node();
                            $cur = $cur->{literal}{$seg};
                        }
                    }
                    $cur->{implicit_handler} = $full;
                }
            },
        },
        $abs_dir,
    );
    return ($root, $abs_dir);
}

sub match_node {
    my ($root, $segs) = @_;
    my %params;
    my $cur = $root;
    for my $seg (@{$segs}) {
        if (exists $cur->{literal}{$seg}) {
            $cur = $cur->{literal}{$seg};
        } elsif (defined $cur->{param}) {
            $params{$cur->{param}{param_name}} = $seg;
            $cur = $cur->{param};
        } else {
            return;
        }
    }
    return ($cur, \%params);
}

sub handler_of {
    my ($node, $method) = @_;
    return undef if !defined $node;
    my $handler_path = $node->{handlers}{$method};
    $handler_path = $node->{handlers}{GET} if !defined $handler_path && $method eq 'HEAD';
    return $handler_path // $node->{implicit_handler};
}

sub join_prefix {
    my ($prefix, $seg) = @_;
    return $prefix eq '' ? $seg : "$prefix/$seg";
}

sub is_executable {
    my ($path) = @_;
    my @st = stat($path);
    return 0 if !@st;
    return ($st[2] & 0111) ? 1 : 0;
}

sub collect_routes {
    my ($node, $prefix, $items) = @_;
    my $route = $prefix eq '' ? '/' : "/$prefix";
    for my $method (sort keys %{ $node->{handlers} }) {
        my $path = $node->{handlers}{$method};
        my $tag = eval { is_executable($path) ? 'exec' : 'static' } || 'unknown';
        push @{$items}, [$route, $method, $path, $tag];
    }
    if (defined $node->{implicit_handler}) {
        push @{$items}, [$route, '*', $node->{implicit_handler}, 'exec'];
    }
    for my $seg (sort keys %{ $node->{literal} }) {
        collect_routes($node->{literal}{$seg}, join_prefix($prefix, $seg), $items);
    }
    if (defined $node->{param}) {
        collect_routes($node->{param}, join_prefix($prefix, ':' . $node->{param}{param_name}), $items);
    }
}

sub print_routes {
    my ($root, $route_dir) = @_;
    print STDERR "routes from $route_dir:\n";
    my @items;
    collect_routes($root, '', \@items);
    @items = sort {
        $a->[0] cmp $b->[0] || $a->[1] cmp $b->[1]
    } @items;
    for my $item (@items) {
        printf STDERR "  %-7s %-45s → %s [%s]\n", $item->[1], $item->[0], $item->[2], $item->[3];
    }
    STDERR->flush();
}

sub split_host_port {
    my ($value) = @_;
    return ('', '') if !defined($value) || $value eq '';
    if ($value =~ /^\[([^\]]+)\](?::(.+))?$/) {
        return ($1, defined($2) ? $2 : '');
    }
    if ($value =~ /^(.*):([^:]+)$/ && $value !~ /:.*:/) {
        return ($1, $2);
    }
    return ($value, '');
}

sub env_key {
    my ($value) = @_;
    $value =~ tr/-/_/;
    return uc($value);
}

sub parse_query_pairs {
    my ($raw_query) = @_;
    return [] if !defined($raw_query) || $raw_query eq '';
    my @pairs;
    for my $pair (split /&/, $raw_query) {
        my ($k, $v) = split /=/, $pair, 2;
        $k = '' if !defined $k;
        $v = '' if !defined $v;
        $k =~ s/\+/ /g;
        $v =~ s/\+/ /g;
        push @pairs, [uri_unescape($k), uri_unescape($v)];
    }
    return \@pairs;
}

sub server_addr {
    my ($request, $listen_addr) = @_;
    my $host = $request->{headers}{host} // '';
    return $host ne '' ? $host : $listen_addr;
}

sub build_env {
    my ($request, $params, $listen_addr) = @_;
    my %env = %ENV;
    $env{REQUEST_METHOD} = $request->{method};
    $env{REQUEST_URI} = $request->{target};
    $env{REQUEST_PATH} = $request->{path};
    $env{QUERY_STRING} = defined($request->{query}) ? $request->{query} : '';
    $env{CONTENT_TYPE} = $request->{headers}{'content-type'} // '';
    $env{CONTENT_LENGTH} = $request->{headers}{'content-length'} // '';
    $env{REMOTE_ADDR} = $request->{remote_addr} // '';

    # An MCP call has the address of the request that carried it, and an empty one over stdio.
    my $server_addr = $request->{server_addr} // server_addr($request, $listen_addr);
    my ($server_name, $server_port) = split_host_port($server_addr);
    $env{SERVER_NAME} = $server_name;
    $env{SERVER_PORT} = $server_port if $server_port ne '' || $server_addr eq '';

    for my $key (keys %{$params}) {
        $env{'PARAM_' . env_key($key)} = $params->{$key};
    }

    my %seen_query;
    for my $pair (@{ parse_query_pairs($request->{query}) }) {
        my ($key, $value) = @{$pair};
        next if $seen_query{$key}++;
        $env{'QUERY_' . env_key($key)} = $value;
    }

    my %seen_headers;
    for my $key (keys %{ $request->{headers} }) {
        my $lower = lc($key);
        next if $lower eq 'content-type' || $lower eq 'content-length';
        next if $seen_headers{$lower}++;
        $env{'HTTP_' . env_key($key)} = $request->{headers}{$key};
    }

    return \%env;
}

sub exit_to_status {
    my ($code) = @_;
    return 200 if $code == 0;
    return 400 if $code == 1;
    return 500;
}

sub content_type_for {
    my ($path) = @_;
    if ($path =~ /(\.[^.\/]+)$/) {
        return $MIME_TYPES{lc($1)} // 'application/octet-stream';
    }
    return 'application/octet-stream';
}

sub read_file {
    my ($path) = @_;
    open my $fh, '<:raw', $path or die "$!";
    local $/;
    my $data = <$fh>;
    close $fh;
    return defined($data) ? $data : '';
}

sub temp_file {
    my ($content) = @_;
    open my $fh, '+>:raw', undef or die "$!\n";
    print {$fh} $content;
    seek $fh, 0, 0 or die "$!\n";
    return $fh;
}

sub run_handler {
    my ($handler_path, $request_body, $env, $timeout_seconds) = @_;
    my ($stdin, $stdout, $stderr) = map { temp_file($_) } $request_body, '', '';
    # Closed when the handler starts, or else it brings the reason why it did not.
    pipe(my $failure, my $failure_writer) or die "$!\n";
    my $pid = fork();
    die "$!\n" if !defined $pid;
    if (!$pid) {
        $SIG{$_} = 'DEFAULT' for qw(ALRM INT PIPE TERM);
        dup2(fileno($stdin), 0);
        dup2(fileno($stdout), 1);
        dup2(fileno($stderr), 2);
        my ($cwd) = $handler_path =~ m{^(.*/)};
        if (grep { /\0/ } values %{$env}) {
            $! = EINVAL;
        } elsif (chdir $cwd) {
            %ENV = %{$env};
            no warnings 'exec';
            exec {$handler_path} $handler_path;
        }
        syswrite $failure_writer, "$!";
        _exit(127);
    }
    close $failure_writer;

    my $timed_out = 0;
    local $SIG{ALRM} = sub {
        $timed_out = 1;
        kill 'KILL', $pid;
    };
    alarm $timeout_seconds;
    my $reason = do { local $/; <$failure> } // '';
    waitpid $pid, 0;
    alarm 0;
    my $code = $? & 127 ? 128 + ($? & 127) : $? >> 8;
    seek $_, 0, 0 for $stdout, $stderr;
    return {
        exec_error => $reason,
        exit_code => $code,
        stdout => do { local $/; <$stdout> } // '',
        stderr => do { local $/; <$stderr> } // '',
        timed_out => $timed_out,
    };
}

sub status_reason {
    my ($status) = @_;
    my %map = (
        200 => 'OK',
        202 => 'Accepted',
        400 => 'Bad Request',
        403 => 'Forbidden',
        404 => 'Not Found',
        405 => 'Method Not Allowed',
        500 => 'Internal Server Error',
        502 => 'Bad Gateway',
        504 => 'Gateway Timeout',
    );
    return $map{$status} // 'OK';
}

sub send_response {
    my ($client, $method, $status, $headers, $body) = @_;
    if (ref($client) eq 'HASH') {
        # An MCP call, which turns the response into its result.
        @{$client}{qw(status headers body)} = ($status, $headers, $method eq 'HEAD' ? '' : $body);
        return;
    }
    $headers->{'Content-Length'} = length($body);
    $headers->{'Connection'} = 'close';
    print {$client} sprintf("HTTP/1.1 %d %s\r\n", $status, status_reason($status));
    for my $key (keys %{$headers}) {
        print {$client} "$key: $headers->{$key}\r\n";
    }
    print {$client} "\r\n";
    print {$client} $body if $method ne 'HEAD';
    $client->flush();
}

sub json_escape {
    my ($value) = @_;
    $value =~ s/\\/\\\\/g;
    $value =~ s/"/\\"/g;
    $value =~ s/\n/\\n/g;
    $value =~ s/\r/\\r/g;
    $value =~ s/\t/\\t/g;
    $value =~ s/\f/\\f/g;
    $value =~ s/([\x00-\x08\x0B\x0C\x0E-\x1F])/sprintf('\\u%04x', ord($1))/ge;
    return $value;
}


sub json_encode {
    my ($value) = @_;
    if (!defined $value) {
        return 'null';
    }
    if (!ref($value)) {
        return $value =~ /^-?\d+(?:\.\d+)?$/ ? $value : '"' . json_escape($value) . '"';
    }
    if (ref($value) eq 'ARRAY') {
        return '[' . join(',', map { json_encode($_) } @{$value}) . ']';
    }
    if (ref($value) eq 'HASH') {
        return '{' . join(',', map { json_encode($_) . ':' . json_encode($value->{$_}) } sort keys %{$value}) . '}';
    }
    die 'unsupported_json_type';
}

sub write_json {
    my ($client, $method, $status, $payload, $extra_headers) = @_;
    my $body = json_encode($payload);
    my %headers = %{ $extra_headers || {} };
    $headers{'Content-Type'} = 'application/json';
    send_response($client, $method, $status, \%headers, $body);
    return $status;
}

sub serve_static {
    my ($client, $method, $handler_path) = @_;
    my $data = eval { read_file($handler_path) };
    if ($@) {
        return write_json($client, $method, 500, { error => 'static_read_failed', message => "$@" });
    }
    send_response($client, $method, 200, { 'Content-Type' => content_type_for($handler_path) }, $data);
    return 200;
}

sub execute_handler {
    my ($client, $request, $handler_path, $params, $timeout_seconds, $listen_addr) = @_;
    my $env = build_env($request, $params, $listen_addr);
    my $result = run_handler($handler_path, $request->{body}, $env, $timeout_seconds);
    if ($result->{timed_out}) {
        return write_json($client, $request->{method}, 504, { error => 'handler_timeout', timeout_seconds => $timeout_seconds });
    }
    if ($result->{exec_error} ne '') {
        return write_json($client, $request->{method}, 502, { error => 'exec_failed', message => $result->{exec_error} });
    }
    if ($result->{stderr} ne '') {
        my $stderr = $result->{stderr};
        $stderr =~ s/[\r\n]+$//;
        print STDERR "  [handler stderr] $stderr\n";
        STDERR->flush();
    }
    my $body = $result->{stdout};
    if ($body eq '' && $result->{exit_code} != 0 && $result->{stderr} ne '') {
        $body = $result->{stderr};
    }
    my $status = exit_to_status($result->{exit_code});
    send_response($client, $request->{method}, $status, { 'Content-Type' => 'application/json' }, $body);
    return $status;
}

my $SINGLE_USER;
BEGIN { $SINGLE_USER = 'fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in.'; }

sub serve_dir_listing {
    my ($client, $method, $dir_path, $request_path) = @_;
    opendir(my $dh, $dir_path) or do {
        return write_json($client, $method, 500, { error => 'dir_listing_failed', message => "$!" });
    };
    my @entries = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir($dh);
    my $title = 'Index of ' . ($request_path // '/');
    my @lines = ('<!DOCTYPE html><html><head><title>' . $title . '</title></head><body><h1>' . $title . '</h1><ul>');
    push @lines, '<li><a href="../">../</a></li>' if defined($request_path) && $request_path ne '/';
    for my $name (@entries) {
        my $full = $dir_path . '/' . $name;
        if (-d $full) {
            push @lines, '<li><a href="' . $name . '/">' . $name . '/</a></li>';
        } else {
            push @lines, '<li><a href="' . $name . '">' . $name . '</a></li>';
        }
    }
    push @lines, '</ul><footer><p>' . $SINGLE_USER . '</p></footer></body></html>';
    my $body = join("\n", @lines);
    send_response($client, $method, 200, { 'Content-Type' => 'text/html; charset=utf-8' }, $body);
    return 200;
}

sub find_directory_index {
    my ($dir_path) = @_;
    for my $name ('index.html', 'index.htm') {
        my $candidate = File::Spec->catfile($dir_path, $name);
        return ('static', $candidate) if -f $candidate;
    }

    opendir(my $dh, $dir_path) or return;
    my @entries = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir($dh);
    for my $name (@entries) {
        next if $name !~ /^index\./;
        my $candidate = File::Spec->catfile($dir_path, $name);
        return ('exec', $candidate) if -f $candidate && is_executable($candidate);
    }
    return;
}

sub serve_filesystem_fallback {
    my ($client, $request, $segs, $abs_route_dir, $timeout_seconds, $listen_addr) = @_;
    return write_json($client, $request->{method}, 404, { error => 'not_found', path => $request->{path} }) if grep { m{/} } @{$segs};
    my $fallback = File::Spec->catfile($abs_route_dir, @{$segs});
    $fallback = $abs_route_dir if !@{$segs};
    if (-d $fallback) {
        my ($kind, $candidate) = find_directory_index($fallback);
        return execute_handler($client, $request, $candidate, {}, $timeout_seconds, $listen_addr) if defined($kind) && is_executable($candidate);
        return serve_static($client, $request->{method}, $candidate) if defined($kind);
        return serve_dir_listing($client, $request->{method}, $fallback, $request->{path});
    }
    if (-f $fallback) {
        return execute_handler($client, $request, $fallback, {}, $timeout_seconds, $listen_addr) if is_executable($fallback);
        return serve_static($client, $request->{method}, $fallback);
    }
    return write_json($client, $request->{method}, 404, { error => 'not_found', path => $request->{path} });
}

sub parse_request {
    my ($client) = @_;
    my $request_line = <$client>;
    return if !defined $request_line;
    $request_line =~ s/\r?\n$//;
    my ($method, $target, $version) = $request_line =~ /^(\S+)\s+(\S+)\s+(HTTP\/\d+\.\d+)$/;
    return { error => 'bad_request' } if !defined $method;

    my %headers;
    while (defined(my $line = <$client>)) {
        $line =~ s/\r?\n$//;
        last if $line eq '';
        my ($key, $value) = $line =~ /^([^:]+):\s*(.*)$/;
        next if !defined $key;
        $headers{lc($key)} = $value;
    }

    my ($path, $query) = $target =~ /^([^?]*)(?:\?(.*))?$/;
    $path = '/' if !defined $path || $path eq '';
    $query = '' if !defined $query;
    my $length = $headers{'content-length'} // 0;
    $length = 0 if $length !~ /^\d+$/;
    my $body = '';
    if ($length > 0) {
        my $remaining = $length;
        while ($remaining > 0) {
            my $read = read($client, my $chunk, $remaining);
            last if !defined($read) || $read == 0;
            $body .= $chunk;
            $remaining -= $read;
        }
    }

    return {
        method => uc($method),
        target => $target,
        version => $version,
        headers => \%headers,
        path => $path,
        query => $query,
        body => $body,
    };
}

sub log_result {
    my ($method, $path, $status, $start) = @_;
    my $elapsed = time() - $start;
    printf STDERR "%s %s → %d (%.6fs)\n", $method, $path, $status, $elapsed;
    STDERR->flush();
}

sub handle_handler {
    my ($client, $request, $handler_path, $params, $timeout_seconds, $listen_addr) = @_;
    if (!is_executable($handler_path)) {
        return serve_static($client, $request->{method}, $handler_path);
    }
    return execute_handler($client, $request, $handler_path, $params, $timeout_seconds, $listen_addr);
}

# MCP definition files (spec/MCP.md sections 2, 3 and 5). What comes from JSON is held as characters, and
# file names and requests are bytes, as in the rest of this program.

my $DEFINITION = 'mcp.json';
my $JSON = JSON::PP->new->allow_nonref->allow_bignum->canonical;
my $TOOL_NAME = qr/\A[A-Za-z0-9_-]{1,64}\z/;
my $HEADER_NAME = qr/\A[A-Za-z0-9!#\$%&'*+.^_`|~-]+\z/;
my $HEADER_VALUE = qr/\A[^\0\r\n]*\z/;
my $CONTENT_HEADER = qr/\Acontent-(type|length)\z/i;
my %BODY_METHODS = map { $_ => 1 } qw(POST PUT PATCH);
my @CALL_METHODS = qw(GET POST PUT PATCH DELETE);
my $FALSE = JSON::PP::false;

sub to_text { return decode('UTF-8', $_[0]) }
sub to_bytes { return encode('UTF-8', $_[0]) }

sub log_line {
    my ($line) = @_;
    print STDERR "$line\n";
    STDERR->flush();
}

# An error message without the place in this program that Perl adds.
sub reason_of {
    my ($error) = @_;
    $error =~ s/ at \S+ line \d+\.?\n?\z//;
    chomp $error;
    return $error;
}

sub parse_json {
    my ($bytes) = @_;
    my $text = eval { decode('UTF-8', $bytes, Encode::FB_CROAK | Encode::LEAVE_SRC) };
    die "it is not UTF-8\n" if !defined $text;
    $text =~ s/\A\x{FEFF}//;
    return $JSON->decode($text);
}

sub to_json { return to_bytes($JSON->encode($_[0])) }

# Perl does not tell strings from numbers by itself. A string from JSON always has this flag, and a number
# gets it at the earliest when something uses it as a string.
sub is_text {
    my ($value) = @_;
    return defined($value) && !ref($value) && (B::svref_2object(\$value)->FLAGS & B::SVf_POK) ? 1 : 0;
}
sub is_object { return ref($_[0]) eq 'HASH' }
sub is_bool { return JSON::PP::is_bool($_[0]) }
sub is_false { return is_bool($_[0]) && !$_[0] }
sub is_number { return defined($_[0]) && (ref($_[0]) ? !!eval { $_[0]->isa('Math::BigInt') || $_[0]->isa('Math::BigFloat') } : !is_text($_[0])) }

sub is_object_schema {
    my ($value) = @_;
    return 0 if !is_object($value) || !is_text($value->{type}) || $value->{type} ne 'object';
    if (exists $value->{properties}) {
        return 0 if !is_object($value->{properties});
        return 0 if grep { !is_object($_) && !is_bool($_) } values %{ $value->{properties} };
    }
    if (exists $value->{required}) {
        return 0 if ref($value->{required}) ne 'ARRAY' || grep { !is_text($_) } @{ $value->{required} };
    }
    return 1;
}

my @TEXT = ('text', \&is_text);
my @OBJECT = ('an object', \&is_object);
my @OBJECT_SCHEMA = ('a JSON Schema with "type": "object"', \&is_object_schema);
my %FILE_FIELDS = (tools => [@OBJECT]);
my %ROOT_FIELDS = (
    %FILE_FIELDS,
    default => ['"include" or "exclude"', sub { is_text($_[0]) && $_[0] =~ /\A(?:include|exclude)\z/ }],
    name => [@TEXT],
    instructions => [@TEXT],
);
my %ENTRY_FIELDS = (
    name => ['1 to 64 of A-Z a-z 0-9 _ -', sub { is_text($_[0]) && $_[0] =~ $TOOL_NAME }],
    title => [@TEXT],
    description => [@TEXT],
    path => [@OBJECT_SCHEMA],
    query => ['a JSON Schema with "type": "object", or false', sub { is_false($_[0]) || is_object_schema($_[0]) }],
    headers => [@OBJECT_SCHEMA],
    body => ['a JSON Schema, true or false', sub { is_object($_[0]) || is_bool($_[0]) }],
    contentType => ['a content type', sub { is_text($_[0]) && $_[0] =~ $HEADER_VALUE }],
    method => ['an HTTP method', sub { is_text($_[0]) && $HTTP_METHODS{$_[0]} }],
    annotations => [@OBJECT],
);

sub check_fields {
    my ($value, $fields, $where) = @_;
    for my $name (sort keys %{$value}) {
        my $field = $fields->{$name} or die "${where}unknown field \"$name\"\n";
        my ($expected, $fits) = @{$field};
        die "${where}\"$name\" must be $expected\n" if !$fits->($value->{$name});
    }
}

sub split_path {
    my ($path) = @_;
    return $path =~ m{^(.*)/([^/]+)$};
}

sub is_method_file {
    my ($path) = @_;
    return $HTTP_METHODS{ uc((split_path($path))[1]) };
}

sub route_params {
    my ($route) = @_;
    return map { /^:(.+)$/ ? to_text($1) : () } split m{/}, $route;
}

# The definition file directly in a directory, if any. An executable one is a handler.
sub definition_at {
    my ($dir) = @_;
    my $path = "$dir/$DEFINITION";
    return -f $path && !is_executable($path) ? $path : undef;
}

# What the file says, or an error that says why it is invalid.
sub read_definition {
    my ($server, $path, $routes) = @_;
    my ($dir) = split_path($path);
    my $at_root = $dir eq $server->{route_dir};
    my $content = parse_json(read_file($path));
    die "it must hold one JSON object\n" if !is_object($content);
    check_fields($content, $at_root ? \%ROOT_FIELDS : \%FILE_FIELDS, '');
    die "\"default\" must be $ROOT_FIELDS{default}[0]\n" if $at_root && !exists $content->{default};

    opendir(my $dh, $dir) or die "$!\n";
    my %names = map { $_ => 1 } readdir($dh);
    closedir($dh);
    my $tools = $content->{tools} || {};
    for my $key (sort keys %{$tools}) {
        my $entry = $tools->{$key};
        my $where = "tools: \"$key\": ";
        my $handler = "$dir/" . to_bytes($key);
        die "${where}there is no such file here\n" if !$names{ to_bytes($key) };
        die "${where}this is not a handler\n" if !-f $handler || !(is_method_file($handler) || is_executable($handler));
        next if is_bool($entry);
        die "${where}must be true, false or an object\n" if !is_object($entry);
        check_fields($entry, \%ENTRY_FIELDS, $where);
        die "${where}\"method\" is only for a handler of all methods\n" if $entry->{method} && is_method_file($handler);
        # A handler added since startup has no route yet.
        my ($route) = map { $_->[0] } grep { $_->[2] eq $handler } @{$routes};
        $route = substr($handler, length $server->{route_dir}) if !defined $route;
        my %params = map { $_ => 1 } route_params($route);
        if (my ($extra) = grep { !$params{$_} } sort keys %{ ($entry->{path} || {})->{properties} || {} }) {
            die "${where}\"path\" has \"$extra\", which is no parameter of " . to_text($route) . "\n";
        }
        if (my ($refused) = grep { $_ =~ $CONTENT_HEADER } sort keys %{ ($entry->{headers} || {})->{properties} || {} }) {
            die "${where}\"headers\" cannot have $refused\n";
        }
    }
    return $content;
}

sub tool_name {
    my ($method, $route) = @_;
    my @parts = map { my $seg = to_text($_); $seg =~ s/^:(?=.)/by_/s; $seg } grep { $_ ne '' } split m{/}, $route;
    unshift @parts, lc($method) if $method ne '*';
    my $name = join '_', @parts;
    $name =~ s/[^A-Za-z0-9_-]/_/g;
    return $name;
}

# The tool for a route. The entry has what its definition file says about it.
sub tool_of {
    my ($route, $method, $path, $entry) = @_;
    my $fixed = $method eq '*' ? $entry->{method} : $method;
    my $label = to_text("$method $route");
    my (%properties, @required);

    my %seen;
    my @params = grep { !$seen{$_}++ } route_params($route);
    if (@params) {
        my $written = $entry->{path} || {};
        $properties{path} = {
            type => 'object',
            %{$written},
            properties => { (map { $_ => { type => 'string' } } @params), %{ $written->{properties} || {} } },
            required => \@params,
            additionalProperties => $FALSE,
        };
        push @required, 'path';
    }
    for my $part (['query', exists $entry->{query} ? $entry->{query} : { type => 'object' }], ['headers', $entry->{headers}]) {
        my ($name, $schema) = @{$part};
        next if !is_object($schema);
        $properties{$name} = $schema;
        push @required, $name if @{ $schema->{required} || [] };
    }
    my $body = exists $entry->{body} ? $entry->{body} : !defined($fixed) || $BODY_METHODS{$fixed};
    if (is_object($body)) {
        $properties{body} = $body;
        push @required, 'body';
    } elsif ($body) {
        $properties{body} = { description => 'The request body. Text is sent as it is, and any other value as JSON.' };
    }
    if (!defined $fixed) {
        $properties{method} = {
            type => 'string',
            enum => [@CALL_METHODS],
            description => 'Default: POST with a body, and GET without.',
        };
    }

    return {
        route => $route,
        path => $path,
        method => $fixed,
        content_type => $entry->{contentType},
        label => $label,
        params => \@params,
        definition => {
            name => $entry->{name} // tool_name($method, $route),
            (exists $entry->{title} ? (title => $entry->{title}) : ()),
            description => $entry->{description} // ($method eq '*' ? to_text($route) : $label),
            inputSchema => {
                type => 'object',
                properties => \%properties,
                (@required ? (required => \@required) : ()),
                additionalProperties => $FALSE,
            },
            (exists $entry->{annotations} ? (annotations => $entry->{annotations}) : ()),
        },
    };
}

# The tools as the definition files describe them now. There is no root when MCP is off or the root file is
# invalid, and then root_problem tells which. invalid has a line for each invalid file.
sub load_tools {
    my ($server) = @_;
    my @routes;
    collect_routes($server->{root}, '', \@routes);
    @routes = sort { $a->[0] cmp $b->[0] || $a->[1] cmp $b->[1] } @routes;

    my (@invalid, %files);
    my $load = sub {
        my ($dir) = @_;
        return $files{$dir} ||= do {
            my $found = {};
            my $path = definition_at($dir);
            if (defined $path && !eval { $found->{content} = read_definition($server, $path, \@routes); 1 }) {
                $found->{problem} = to_text($path) . ': ' . reason_of($@);
                push @invalid, $found->{problem};
            }
            $found;
        };
    };
    my $root = $load->($server->{route_dir});
    my $loaded = { root => $root->{content}, root_problem => $root->{problem}, tools => [], invalid => \@invalid, left_out => [] };
    return $loaded if !$root->{content} && !defined $root->{problem};

    my @tools;
    for my $item (@routes) {
        my ($route, $method, $path) = @{$item};
        my ($dir, $key) = split_path($path);
        my $file = $load->($dir);
        next if defined $file->{problem} || defined $root->{problem};
        my $entry = (($file->{content} || {})->{tools} || {})->{ to_text($key) };
        $entry = $root->{content}{default} eq 'include' && $method !~ /^(?:HEAD|OPTIONS)$/ if !defined $entry;
        push @tools, tool_of($route, $method, $path, is_object($entry) ? $entry : {}) if $entry;
    }
    my %named;
    push @{ $named{ $_->{definition}{name} } }, $_ for @tools;
    for my $name (sort keys %named) {
        my $why = $name !~ $TOOL_NAME ? 'is too long' : @{ $named{$name} } > 1 ? 'is not unique' : next;
        push @{ $loaded->{left_out} }, "tool name $name $why, so MCP leaves out: " . join(', ', map { $_->{label} } @{ $named{$name} });
        delete $named{$name};
    }
    $loaded->{tools} = [grep { $named{ $_->{definition}{name} } } @tools];
    return $loaded;
}

# load_tools, with each problem logged when it appears.
sub current_tools {
    my ($server) = @_;
    my $loaded = load_tools($server);
    my @problems = (@{ $loaded->{invalid} }, @{ $loaded->{left_out} });
    log_line(to_bytes("mcp: $_")) for grep { !$server->{mcp_problems}{$_} } @problems;
    $server->{mcp_problems} = { map { $_ => 1 } @problems };
    return $loaded;
}

# Whether MCP is on. Dies if a definition file is invalid.
sub start_mcp {
    my ($server) = @_;
    my $loaded = current_tools($server);
    my $count = @{ $loaded->{invalid} };
    die "invalid MCP definition: $count file(s), listed above\n" if $count;
    log_line(to_bytes("MCP  $_->{definition}{name}  \x{2192}  $_->{label}")) for @{ $loaded->{tools} };
    return $loaded->{root} ? 1 : 0;
}

# MCP calls (spec/MCP.md section 4)

sub percent_encode {
    my ($text) = @_;
    my $bytes = to_bytes($text);
    $bytes =~ s/([^A-Za-z0-9_.~-])/sprintf('%%%02X', ord($1))/ge;
    return $bytes;
}

# A string, number or boolean as text, or undef for another value.
sub scalar_text {
    my ($value) = @_;
    return $value ? 'true' : 'false' if is_bool($value);
    return is_text($value) || is_number($value) ? "$value" : undef;
}

# The equivalent request, or { argument => message } as the error.
sub equivalent_request {
    my ($tool, $given, $connection) = @_;
    my $wrong = sub { die { argument => $_[0] } };
    my $group = sub {
        my ($name) = @_;
        return {} if !exists $given->{$name};
        return is_object($given->{$name}) ? $given->{$name} : $wrong->("$name must be an object");
    };
    my $offered = $tool->{definition}{inputSchema};
    my @groups = sort keys %{ $offered->{properties} };
    for my $name (sort keys %{$given}) {
        $wrong->("unknown argument $name; expected " . (join(', ', @groups) || 'none')) if !$offered->{properties}{$name};
    }

    my $values = $group->('path');
    for my $name (sort keys %{$values}) {
        $wrong->("unknown parameter path.$name") if !grep { $_ eq $name } @{ $tool->{params} };
    }
    my @segs;
    for my $seg (grep { $_ ne '' } split m{/}, $tool->{route}) {
        if ($seg !~ /^:(.+)$/) {
            push @segs, percent_encode(to_text($seg));
            next;
        }
        my $name = to_text($1);
        $wrong->("path.$name is required") if !exists $values->{$name};
        my $text = scalar_text($values->{$name}) // $wrong->("path.$name must be text, a number or a boolean");
        my $value = percent_encode($text);
        $wrong->("path.$name is not a usable path segment")
            if $value eq '' || $value eq '.' || !eval { normalize_request_path($value) };
        push @segs, $value;
    }
    for my $name (@{ $offered->{required} || [] }) {
        $wrong->("$name is required") if !exists $given->{$name};
    }

    my @query;
    my $pairs = $group->('query');
    for my $name (sort keys %{$pairs}) {
        my $value = $pairs->{$name};
        for my $item (ref($value) eq 'ARRAY' ? @{$value} : ($value)) {
            my $text = scalar_text($item) // $wrong->("query.$name must be text, a number, a boolean or an array of these");
            push @query, percent_encode($name) . '=' . percent_encode($text);
        }
    }

    my %headers;
    my $lines = $group->('headers');
    for my $name (sort keys %{$lines}) {
        $wrong->("headers.$name is not allowed") if $name !~ $HEADER_NAME || $name =~ $CONTENT_HEADER;
        my $text = scalar_text($lines->{$name});
        $wrong->("headers.$name must be one line of text, a number or a boolean") if !defined $text || $text !~ $HEADER_VALUE;
        $headers{ lc($name) } = to_bytes($text);
    }

    my $method;
    if (exists $given->{method}) {
        ($method) = grep { is_text($given->{method}) && $given->{method} eq $_ } @CALL_METHODS;
        $wrong->('method must be one of ' . join(', ', @CALL_METHODS)) if !defined $method;
    }
    my $body = '';
    if (exists $given->{body}) {
        my $is_text = is_text($given->{body});
        $body = $is_text ? to_bytes($given->{body}) : to_json($given->{body});
        $headers{'content-type'} = to_bytes($tool->{content_type} // ($is_text ? 'text/plain; charset=utf-8' : 'application/json'));
        $headers{'content-length'} = length $body;
    }
    my $path = '/' . join('/', @segs);
    my $query = join '&', @query;
    return {
        method => $tool->{method} // $method // (exists $given->{body} ? 'POST' : 'GET'),
        target => $query eq '' ? $path : "$path?$query",
        path => $path,
        query => $query,
        headers => \%headers,
        body => $body,
        remote_addr => $connection->{remote_addr},
        server_addr => $connection->{server_addr},
    };
}

sub text_content {
    my ($text) = @_;
    return { type => 'text', text => $text };
}

sub content_of {
    my ($captured, $path) = @_;
    my $text = eval { decode('UTF-8', $captured->{body}, Encode::FB_CROAK | Encode::LEAVE_SRC) };
    return text_content($text) if defined $text;
    my ($type) = split /;/, $captured->{headers}{'Content-Type'};
    my $data = encode_base64($captured->{body}, '');
    my ($kind) = split m{/}, $type;
    return { type => $kind, data => $data, mimeType => $type } if $kind eq 'image' || $kind eq 'audio';
    # Handler output is labelled JSON whatever it is, and JSON would have been text.
    $type = 'application/octet-stream' if $type eq 'application/json';
    return { type => 'resource', resource => { uri => "fsrouter:$path", mimeType => $type, blob => $data } };
}

# Runs the tool's handler as its equivalent request would.
sub call_tool {
    my ($server, $tool, $given, $connection) = @_;
    my $request = eval { equivalent_request($tool, $given, $connection) };
    if (!$request) {
        my $error = $@;
        die $error if ref($error) ne 'HASH';
        my $report = $JSON->encode({ error => 'invalid_arguments', message => $error->{argument} });
        return { content => [text_content($report)], isError => JSON::PP::true };
    }

    my $start = time();
    my $captured = { captured => 1 };
    my ($node, $params) = match_node($server->{root}, normalize_request_path($request->{path}));
    # A literal segment can win over the tool's parameter; then this is another handler's URL.
    if ((handler_of($node, $request->{method}) // '') ne $tool->{path}) {
        write_json($captured, $request->{method}, 404, { error => 'not_found', path => $request->{path} });
    } else {
        eval {
            handle_handler($captured, $request, $tool->{path}, $params, $server->{timeout_seconds}, $server->{listen_addr});
            1;
        } or write_json($captured, $request->{method}, 500, { error => 'server_error', message => reason_of($@) });
    }
    log_result("mcp: $request->{method}", $request->{target}, $captured->{status}, $start);
    return {
        content => [content_of($captured, $request->{path})],
        isError => $captured->{status} >= 400 ? JSON::PP::true : $FALSE,
        _meta => { 'fsrouter/status' => $captured->{status} },
    };
}

# Calls run at the same time as others, so each has a process of its own, which is the leader of a process
# group with its handler. The process writes the answer to a pipe and the server delivers it.

# Runs $work, which answers the message $id, in a new process and later calls $done with the text that it returned, or undef if it failed.
# When the client, if any, closes its connection, the process and its handler are killed instead.
sub start_job {
    my ($server, $id, $work, $done, $client) = @_;
    pipe(my $reader, my $writer) or die "pipe: $!\n";
    my $pid = fork();
    die "fork: $!\n" if !defined $pid;
    if (!$pid) {
        setpgid(0, 0);
        # Copies of connections that the server closes must not keep them open.
        close $_ for grep { defined } $reader, $server->{listener}, $client, map { @{$_}{qw(reader client)} } values %{ $server->{jobs} };
        my $text = eval { $work->() };
        log_line('error: mcp: ' . to_bytes(reason_of($@))) if !defined $text;
        print {$writer} $text // '';
        close $writer;
        _exit(0);
    }
    setpgid($pid, $pid);
    close $writer;
    binmode $reader;
    $server->{jobs}{$pid} = { pid => $pid, id => $id, reader => $reader, output => '', done => $done, client => $client };
}

sub end_job {
    my ($server, $job, $answered) = @_;
    delete $server->{jobs}{ $job->{pid} };
    kill '-KILL', $job->{pid} if !$answered;
    close $job->{reader};
    waitpid $job->{pid}, 0;
    $job->{done}->($job->{output} ne '' ? $job->{output} : undef) if $answered;
}

# Waits up to $seconds for something to do, and does what the jobs need. Returns whether $handle can be read.
# Over stdio it also sends what is unsent, as far as the client reads it.
sub wait_for {
    my ($server, $seconds, $handle) = @_;
    my $select = IO::Select->new(grep { defined } $handle, map { @{$_}{qw(reader client)} } values %{ $server->{jobs} });
    my $output = IO::Select->new($server->{unsent} ne '' ? \*STDOUT : ());
    my ($readable, $writable) = IO::Select->select($select, $output, undef, $seconds);
    my %ready = map { fileno($_) => 1 } @{ $readable || [] };
    if (@{ $writable || [] }) {
        # A pipe that can be written takes this many bytes without waiting.
        my $size = syswrite STDOUT, $server->{unsent}, 4096;
        if (defined $size) {
            substr($server->{unsent}, 0, $size) = '';
        } elsif ($! != EINTR && $! != EAGAIN) {
            $server->{unsent} = ''; # The client may leave before it has read everything.
        }
    }
    my @jobs = values %{ $server->{jobs} };
    for my $job (@jobs) {
        if ($ready{ fileno $job->{reader} }) {
            my $size = sysread $job->{reader}, $job->{output}, 65536, length $job->{output};
            end_job($server, $job, 1) if defined $size && $size == 0;
        } elsif ($job->{client} && $ready{ fileno $job->{client} }) {
            my $got = recv $job->{client}, my $byte, 1, MSG_PEEK;
            if (defined $got && $byte ne '') {
                delete $job->{client};
            } else {
                log_line('mcp: stopped a call whose client has left');
                close $job->{client};
                end_job($server, $job, 0);
            }
        }
    }
    return defined $handle && $ready{ fileno $handle };
}

# Gives the running calls five seconds, and the client as long to read the answers.
sub finish_jobs {
    my ($server) = @_;
    my $deadline = time() + 5;
    while ((%{ $server->{jobs} } || $server->{unsent} ne '') && (my $left = $deadline - time()) > 0) {
        wait_for($server, $left);
    }
    my @late = values %{ $server->{jobs} };
    end_job($server, $_, 0) for @late;
}

# MCP messages (spec/MCP.md section 6)

my $MCP_VERSION = '1.0.0';
my @EARLIER = ('2025-11-25', '2025-06-18');
my @REVISIONS = ('2026-07-28', @EARLIER);
my $META = 'io.modelcontextprotocol/';

# An error to answer with. The code is JSON-RPC's and the status HTTP's.
sub rpc_error {
    my ($code, $message, $status, $data) = @_;
    die { code => $code, message => $message, status => $status // 200, data => $data };
}

# The answer to a message, whose id is JSON already so that it stays as the client wrote it.
sub rpc_reply {
    my ($id, $result) = @_;
    return '{"jsonrpc":"2.0","id":' . $id . ',"result":' . to_json($result) . '}';
}

# The HTTP status and the text for an error. One that is not from rpc_error is a mistake in here, or a file
# that went away.
sub rpc_failure {
    my ($id, $error) = @_;
    if (ref($error) ne 'HASH') {
        log_line('error: mcp: ' . to_bytes(reason_of($error)));
        $error = { code => -32603, message => 'Internal error', status => 200 };
    }
    my $content = { code => $error->{code}, message => $error->{message}, ($error->{data} ? (data => $error->{data}) : ()) };
    return ($error->{status}, '{"jsonrpc":"2.0",' . (defined $id ? "\"id\":$id," : '') . '"error":' . to_json($content) . '}');
}

sub parse_message {
    my ($bytes) = @_;
    my $message = eval { parse_json($bytes) } // ($@ ? rpc_error(-32700, 'Parse error', 400) : undef);
    my $fits = is_object($message)
        && is_text($message->{jsonrpc}) && $message->{jsonrpc} eq '2.0'
        && is_text($message->{method})
        && (!exists $message->{params} || is_object($message->{params}));
    if ($fits && exists $message->{id}) {
        my $id = $message->{id};
        $fits = is_text($id) || (is_number($id) && (!ref($id) || $id->is_int()));
    }
    rpc_error(-32600, 'Invalid request: expected one JSON-RPC request or notification', 400) if !$fits;
    return ($message, exists $message->{id} ? to_json($message->{id}) : undef);
}

sub meta_of {
    my ($message, $name) = @_;
    my $meta = ($message->{params} || {})->{_meta};
    return is_object($meta) ? $meta->{"$META$name"} : undef;
}

sub is_one_of {
    my ($value, @known) = @_;
    return is_text($value) && grep { $_ eq $value } @known;
}

sub unsupported_version {
    my ($version) = @_;
    rpc_error(-32022, 'Unsupported protocol version', 400, { supported => \@REVISIONS, requested => $version });
}

# The metadata that revision 2026-07-28 wants in each request.
sub check_meta {
    my ($message) = @_;
    my $version = meta_of($message, 'protocolVersion');
    rpc_error(-32602, "Missing _meta ${META}protocolVersion. Supported: " . join(', ', @REVISIONS), 400) if !defined $version;
    unsupported_version($version) if !is_one_of($version, @REVISIONS);
    rpc_error(-32602, "Missing _meta ${META}clientCapabilities", 400) if !is_object(meta_of($message, 'clientCapabilities'));
}

# The headers that revision 2026-07-28 wants to match the message.
sub check_headers {
    my ($message, $headers) = @_;
    my @expected = (['MCP-Protocol-Version', meta_of($message, 'protocolVersion')], ['Mcp-Method', $message->{method}]);
    push @expected, ['Mcp-Name', ($message->{params} || {})->{name}] if $message->{method} eq 'tools/call';
    for my $pair (@expected) {
        my ($name, $value) = @{$pair};
        my $header = $headers->{ lc($name) };
        rpc_error(-32020, "Header mismatch: $name is missing", 400) if !defined $header;
        my $given = to_text($header =~ /^=\?base64\?(.*)\?=$/ ? decode_base64($1) : $header);
        next if !defined $value || is_one_of($value, $given);
        rpc_error(-32020, "Header mismatch: $name '" . to_text($header) . "' does not match the body", 400);
    }
}

# Works out the result of a request and calls $done with the HTTP status and the text of the answer, which is
# later if a tool has to run. $earlier is for a client that opened with initialize. $client is for start_job.
sub answer_message {
    my ($server, $message, $id, $earlier, $connection, $done, $client) = @_;
    my $method = $message->{method};
    my $params = $message->{params} || {};
    my $loaded = current_tools($server);
    my $root = $loaded->{root} || {};
    my $server_info = { name => $root->{name} // 'fsrouter', version => $MCP_VERSION };
    my $instructions = join "\n\n", grep { defined && $_ ne '' } $SINGLE_USER, $root->{instructions};
    my %uncached = (ttlMs => 0, cacheScope => 'private');
    my $complete = sub {
        my ($result) = @_;
        my $meta = { %{ $result->{_meta} || {} }, "${META}serverInfo" => $server_info };
        return rpc_reply($id, { resultType => 'complete', %{$result}, _meta => $meta });
    };

    if ($method eq 'server/discover') {
        return $done->(200, $complete->({ supportedVersions => \@REVISIONS, capabilities => { tools => {} }, instructions => $instructions, %uncached }));
    }
    if ($earlier && $method eq 'initialize') {
        my $version = is_one_of($params->{protocolVersion}, @EARLIER) ? $params->{protocolVersion} : $EARLIER[0];
        return $done->(200, rpc_reply($id, {
            protocolVersion => $version,
            capabilities => { tools => {} },
            serverInfo => $server_info,
            instructions => $instructions,
        }));
    }
    return $done->(200, rpc_reply($id, {})) if $earlier && $method eq 'ping';

    rpc_error(-32601, "Method not found: $method", $earlier ? 200 : 404) if $method ne 'tools/list' && $method ne 'tools/call';
    if (!$loaded->{root}) {
        rpc_error(-32603, $loaded->{root_problem} // 'there is no ' . to_text("$server->{route_dir}/$DEFINITION"));
    }
    if ($method eq 'tools/list') {
        return $done->(200, $complete->({ tools => [map { $_->{definition} } @{ $loaded->{tools} }], %uncached }));
    }

    my $name = $params->{name};
    my $given = exists $params->{arguments} ? $params->{arguments} : {};
    rpc_error(-32602, 'Invalid params: name must be text') if !is_text($name);
    rpc_error(-32602, 'Invalid params: arguments must be an object') if !is_object($given);
    my ($tool) = grep { $_->{definition}{name} eq $name } @{ $loaded->{tools} };
    rpc_error(-32602, "Unknown tool: $name") if !$tool;
    return start_job(
        $server,
        $id,
        sub { $complete->(call_tool($server, $tool, $given, $connection)) },
        sub { $done->(defined $_[0] ? (200, $_[0]) : rpc_failure($id, 'a call ended without an answer')) },
        $client,
    );
}

# MCP over HTTP (spec/MCP.md section 7.1)

sub is_mcp_request {
    my ($server, $request, $segs) = @_;
    return 0 if @{$segs} != 1 || $segs->[0] ne $DEFINITION || !defined definition_at($server->{route_dir});
    return 1 if $request->{method} eq 'POST' || $request->{method} eq 'DELETE';
    return $request->{method} eq 'GET' && ($request->{headers}{accept} // '') =~ m{text/event-stream}i;
}

# Whether a page at this Origin is on this computer.
sub is_origin_allowed {
    my ($origin) = @_;
    return 1 if !defined $origin;
    my ($host) = $origin =~ m{\A[a-z][a-z0-9+.-]*://(\[[^\]]*\]|[^:/?#\@\\]*)(?::\d*)?/?\z}i;
    return lc($host // '') =~ /\A(?:localhost|\[::1\]|127\.\d+\.\d+\.\d+)\z/;
}

# Calls $done with the HTTP status and the text of the answer.
sub answer_mcp {
    my ($server, $client, $request, $done) = @_;
    my $id;
    eval {
        rpc_error(-32600, 'Origin is not on this computer', 403) if !is_origin_allowed($request->{headers}{origin});
        (my $message, $id) = parse_message($request->{body});
        return $done->(202, '') || 1 if !defined $id;
        my $version = $request->{headers}{'mcp-protocol-version'};
        my $modern = defined meta_of($message, 'protocolVersion');
        my $earlier = !$modern && ($message->{method} eq 'initialize' || is_one_of($version, @EARLIER));
        if (!$earlier) {
            unsupported_version(to_text($version)) if !$modern && defined $version && !is_one_of($version, @REVISIONS);
            check_headers($message, $request->{headers});
            check_meta($message);
        }
        # For earlier clients a lost connection does not mean that the call is cancelled.
        answer_message($server, $message, $id, $earlier, $request, $done, $earlier ? undef : $client);
        1;
    } or $done->(rpc_failure($id, $@));
}

# MCP over stdio (spec/MCP.md section 7.2)

sub serve_stdio {
    my ($server) = @_;
    binmode STDIN;
    binmode STDOUT;
    my $connection = { remote_addr => '', server_addr => '' };
    my $opened = 0;
    my $write = sub {
        my ($status, $text) = @_;
        $server->{unsent} .= "$text\n";
    };
    my $handle = sub {
        my ($line) = @_;
        return if $line !~ /\S/;
        my $id;
        eval {
            (my $message, $id) = parse_message($line);
            if (!defined $id) {
                my $params = $message->{params} || {};
                if ($message->{method} eq 'notifications/cancelled' && exists $params->{requestId}) {
                    my $cancelled = to_json($params->{requestId});
                    my @jobs = grep { $_->{id} eq $cancelled } values %{ $server->{jobs} };
                    end_job($server, $_, 0) for @jobs;
                }
                return 1;
            }
            $opened = 1 if $message->{method} eq 'initialize';
            my $earlier = $opened && !defined meta_of($message, 'protocolVersion');
            check_meta($message) if !$earlier;
            answer_message($server, $message, $id, $earlier, $connection, $write);
            1;
        } or $write->(rpc_failure($id, $@));
    };

    my $pending = '';
    while (!$server->{stopping}) {
        next if !wait_for($server, 1, \*STDIN);
        my $size = sysread STDIN, $pending, 65536, length $pending;
        next if !defined $size && $! == EINTR;
        last if !$size;
        while ((my $end = index $pending, "\n") >= 0) {
            $handle->(substr $pending, 0, $end + 1, '');
        }
    }
    $handle->($pending) if !$server->{stopping};
    finish_jobs($server);
}

sub parse_listen_addr {
    my ($addr) = @_;
    if ($addr =~ /^:(\d+)$/) {
        return ('0.0.0.0', int($1));
    }
    if ($addr =~ /^\[([^\]]+)\]:(\d+)$/) {
        return ($1, int($2));
    }
    if ($addr =~ /^(.*):(\d+)$/ && $addr !~ /:.*:/) {
        return ($1, int($2));
    }
    return ($addr, 8080);
}

sub main {
    my $route_dir = env_or('ROUTE_DIR', './routes');
    my $listen_addr = env_or('LISTEN_ADDR', '127.0.0.1:8080');
    my $timeout_seconds = parse_timeout(env_or('COMMAND_TIMEOUT', '30'));
    my $mcp_stdio = env_or('MCP_STDIO', '0');
    if ($mcp_stdio !~ /\A[01]\z/) {
        print STDERR "invalid MCP_STDIO: $mcp_stdio\n";
        return 1;
    }

    my ($root, $abs_route_dir);
    eval { ($root, $abs_route_dir) = build_tree($route_dir); 1 } or do {
        my $err = $@ || 'unknown error';
        chomp $err;
        print STDERR "failed to scan $route_dir: $err\n";
        STDERR->flush();
        return 1;
    };

    print_routes($root, $route_dir);
    my $state = {
        root => $root,
        route_dir => $abs_route_dir,
        listen_addr => $listen_addr,
        timeout_seconds => $timeout_seconds,
        mcp_problems => {},
        jobs => {},
        unsent => '',
        stopping => 0,
    };
    # A client that has left is no reason to stop.
    $SIG{PIPE} = 'IGNORE';
    my $mcp = eval { start_mcp($state) };
    if (!defined $mcp || ($mcp_stdio && !$mcp)) {
        print STDERR defined $mcp ? "MCP_STDIO needs $abs_route_dir/$DEFINITION\n" : to_bytes($@);
        return 1;
    }
    if ($mcp_stdio) {
        $SIG{TERM} = $SIG{INT} = sub { $state->{stopping} = 1 };
        print STDERR "speaking MCP on stdin and stdout (timeout ${timeout_seconds}s)\n$SINGLE_USER\n";
        serve_stdio($state);
        return 0;
    }

    my ($host, $port) = parse_listen_addr($listen_addr);
    my $server = IO::Socket::INET->new(
        LocalAddr => $host,
        LocalPort => $port,
        Proto => 'tcp',
        Listen => 16,
        ReuseAddr => 1,
    ) or die "unable to bind: $!\n";
    $state->{listener} = $server;

    my $reading = 0;
    $SIG{TERM} = $SIG{INT} = sub {
        print STDERR "shutting down...\n" if !$state->{stopping};
        STDERR->flush();
        $state->{stopping} = 1;
        die "stopping\n" if $reading;
    };

    print STDERR "listening on $listen_addr (timeout ${timeout_seconds}s)\n$SINGLE_USER\n";
    print STDERR "LISTEN_ADDR=$listen_addr also lets other computers in, which fsrouter is not meant for. Use 127.0.0.1.\n" if $listen_addr !~ /^(127\.|localhost:|\[::1\]:)/;
    STDERR->flush();

    while (!$state->{stopping}) {
        next if !wait_for($state, 1, $server);
        my $client = $server->accept() or next;
        $client->autoflush(1);
        my $peer_host = eval { $client->peerhost() } // '';
        my $peer_port = eval { $client->peerport() } // '';
        my $start = time();
        $reading = 1;
        my $request = eval { parse_request($client) };
        $reading = 0;
        if (!defined $request) {
            close $client;
            next;
        }
        if ($request->{error}) {
            write_json($client, 'GET', 400, { error => 'bad_request' });
            close $client;
            next;
        }
        $request->{remote_addr} = "$peer_host:$peer_port";
        $request->{server_addr} = server_addr($request, $listen_addr);

        my ($status, $later);
        eval {
            my $segs = normalize_request_path($request->{path});
            if (is_mcp_request($state, $request, $segs)) {
                if ($request->{method} ne 'POST') {
                    $status = write_json($client, $request->{method}, 405, { error => 'method_not_allowed', allow => ['GET', 'POST'] }, { Allow => 'GET, POST' });
                    return 1;
                }
                $later = 1;
                answer_mcp($state, $client, $request, sub {
                    my ($answer_status, $text) = @_;
                    send_response($client, 'POST', $answer_status, $text eq '' ? {} : { 'Content-Type' => 'application/json' }, $text);
                    log_result('POST', $request->{path}, $answer_status, $start);
                    close $client;
                });
                return 1;
            }
            my ($node, $params) = match_node($root, $segs);
            if (!defined $node || (!keys %{ $node->{handlers} } && !defined $node->{implicit_handler})) {
                $status = serve_filesystem_fallback($client, $request, $segs, $abs_route_dir, $timeout_seconds, $listen_addr);
                1;
            } else {
                my $handler_path = handler_of($node, $request->{method});
                if (!defined $handler_path) {
                    my @allow = sort keys %{ $node->{handlers} };
                    $status = write_json($client, $request->{method}, 405, { error => 'method_not_allowed', allow => \@allow }, { Allow => join(', ', @allow) });
                    1;
                } else {
                    $status = handle_handler($client, $request, $handler_path, $params || {}, $timeout_seconds, $listen_addr);
                    1;
                }
            }
        } or do {
            my $err = $@ || 'unknown error';
            if ($err =~ /invalid_path/) {
                $status = write_json($client, $request->{method}, 400, { error => 'invalid_path', path => $request->{path} });
            } else {
                chomp $err;
                $status = write_json($client, $request->{method}, 500, { error => 'server_error', message => $err });
            }
        };
        next if $later;
        log_result($request->{method}, $request->{path}, $status, $start);
        close $client;
    }

    close $server;
    finish_jobs($state);
    return 0;
}

exit(main());
