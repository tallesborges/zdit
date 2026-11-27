package navcore

import "core:bytes"
import "core:encoding/json"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// The ZDX engine service's socket (zdx: crates/zdx-engine/src/orchestration/protocol.rs
// is the source of truth): one JSON request line per Unix socket connection, then
// newline-delimited JSON reply lines. Blocking calls: run them on worker threads.

@(private = "file")
SO_NOSIGPIPE :: 0x1022 // sys/socket.h: a write to a closed peer fails with EPIPE, no SIGPIPE

// $ZDX_HOME/run/engine.sock, else ~/.zdx/run/engine.sock (as zdx's config.rs).
engine_socket_path :: proc(allocator := context.allocator) -> string {
	if home, ok := os.lookup_env("ZDX_HOME", context.temp_allocator); ok && len(home) > 0 {
		return strings.concatenate({home, "/run/engine.sock"}, allocator)
	}
	home, _ := os.lookup_env("HOME", context.temp_allocator)
	return strings.concatenate({home, "/.zdx/run/engine.sock"}, allocator)
}

// Connects to the socket at `path`. `timeout_s` > 0 bounds each read. On failure fd is
// -1 and why says it (a temp string).
engine_connect :: proc(path: string, timeout_s: int) -> (fd: posix.FD, why: string) {
	addr: posix.sockaddr_un
	if len(path) >= len(addr.sun_path) {
		return -1, "the engine socket path is too long"
	}
	fd = posix.socket(.UNIX, .STREAM)
	if fd < 0 {
		return -1, "cannot make a socket"
	}
	one: i32 = 1
	posix.setsockopt(fd, posix.SOL_SOCKET, posix.Sock_Option(SO_NOSIGPIPE), &one, size_of(one))
	if timeout_s > 0 {
		tv := posix.timeval{tv_sec = posix.time_t(timeout_s)}
		posix.setsockopt(fd, posix.SOL_SOCKET, .RCVTIMEO, &tv, size_of(tv))
	}
	addr.sun_family = .UNIX
	copy(addr.sun_path[:], path)
	if posix.connect(fd, (^posix.sockaddr)(&addr), size_of(addr)) != .OK {
		err := posix.errno()
		posix.close(fd)
		if err == .ENOENT || err == .ECONNREFUSED {
			return -1, "the ZDX engine service is not running (start it with `zdx service start engine`)"
		}
		return -1, strings.clone(string(posix.strerror(err)), context.temp_allocator)
	}
	return fd, ""
}

// Writes `line` and a newline.
engine_write_line :: proc(fd: posix.FD, line: string) -> bool {
	data := transmute([]u8)line
	for len(data) > 0 {
		n := posix.write(fd, raw_data(data), uint(len(data)))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		data = data[n:]
	}
	nl := [1]u8{'\n'}
	for {
		n := posix.write(fd, &nl[0], 1)
		if n == 1 {
			return true
		}
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		return false
	}
}

// Reads one line at a time from a socket.
Line_Reader :: struct {
	fd:  posix.FD,
	buf: [dynamic]u8,
}

// The next line without its newline, cloned with `allocator`; ok is false at the end
// of the stream, on an error, or on a read timeout.
line_read :: proc(r: ^Line_Reader, allocator := context.allocator) -> (line: string, ok: bool) {
	chunk: [64 * 1024]u8
	scanned := 0 // bytes of buf already known to hold no newline
	for {
		if i := bytes.index_byte(r.buf[scanned:], '\n'); i >= 0 {
			end := scanned + i
			line = strings.clone(string(r.buf[:end]), allocator)
			remove_range(&r.buf, 0, end + 1)
			return line, true
		}
		scanned = len(r.buf)
		n := posix.read(r.fd, &chunk[0], len(chunk))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n <= 0 {
			return "", false
		}
		append(&r.buf, ..chunk[:n])
	}
}

line_reader_destroy :: proc(r: ^Line_Reader) {
	delete(r.buf)
}

// Writes `s` as a JSON string.
json_quote :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch c {
		case '"':
			strings.write_string(b, `\"`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case:
			if c < 0x20 {
				HEX := "0123456789abcdef"
				strings.write_string(b, `\u00`)
				strings.write_byte(b, HEX[c >> 4])
				strings.write_byte(b, HEX[c & 15])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

// One request line: `{"op":OP, FIELDS...}` (temp allocator); each field value is raw JSON.
engine_request :: proc(op: string, fields: ..[2]string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"op":`)
	json_quote(&b, op)
	for f in fields {
		strings.write_byte(&b, ',')
		json_quote(&b, f[0])
		strings.write_byte(&b, ':')
		strings.write_string(&b, f[1])
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// `s` as a JSON string value (temp allocator).
jq :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	json_quote(&b, s)
	return strings.to_string(b)
}

// ---------------------------------------------------------------- reading replies

// Parses one reply line; free the result with json.destroy_value (same allocator).
json_line :: proc(line: string, allocator := context.allocator) -> (json.Value, bool) {
	v, err := json.parse_string(line, .JSON, true, allocator)
	if err != .None {
		json.destroy_value(v, allocator)
		return nil, false
	}
	return v, true
}

jget :: proc(v: json.Value, key: string) -> json.Value {
	if o, ok := v.(json.Object); ok {
		return o[key]
	}
	return nil
}

jstr :: proc(v: json.Value, key: string) -> string {
	s, _ := jget(v, key).(json.String)
	return s
}

jint :: proc(v: json.Value, key: string) -> i64 {
	#partial switch n in jget(v, key) {
	case json.Integer:
		return n
	case json.Float:
		return i64(n)
	}
	return 0
}

jbool :: proc(v: json.Value, key: string) -> bool {
	b, _ := jget(v, key).(json.Boolean)
	return b
}

jarr :: proc(v: json.Value, key: string) -> json.Array {
	a, _ := jget(v, key).(json.Array)
	return a
}

// A short one-line text of a JSON value (a tool input field), for labels.
json_brief :: proc(v: json.Value, allocator := context.temp_allocator) -> string {
	#partial switch x in v {
	case json.String:
		return x
	case json.Integer:
		buf: [32]u8
		return strings.clone(strconv.write_int(buf[:], x, 10), allocator)
	case json.Boolean:
		return "true" if x else "false"
	}
	return ""
}
