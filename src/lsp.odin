package studio

// Minimal LSP client: spawns the language server (`kun lsp`, see lsp_command) over stdio, frames JSON-RPC messages,
// and hands parsed messages to the UI thread through a mutex-guarded inbox.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"

Lsp :: struct {
	process:  os.Process,
	stdin_w:  ^os.File,
	stdout_r: ^os.File,
	reader:   ^thread.Thread,
	mu:       sync.Mutex,
	inbox:    [dynamic]json.Value,
	next_id:  int,
	pending:  map[int]string, // request id -> method
	alive:    bool,
	ready:    bool,
	name:     string,
}

lsp_start :: proc(l: ^Lsp, cmd: []string, root: string) -> bool {
	if len(cmd) == 0 do return false
	in_r, in_w, e1 := os.pipe()
	if e1 != nil do return false
	out_r, out_w, e2 := os.pipe()
	if e2 != nil do return false
	p, err := os.process_start({command = cmd, working_dir = root, stdin = in_r, stdout = out_w})
	os.close(in_r)
	os.close(out_w)
	if err != nil {
		os.close(in_w)
		os.close(out_r)
		return false
	}
	l.process = p
	l.stdin_w = in_w
	l.stdout_r = out_r
	l.alive = true
	l.next_id = 1
	l.reader = thread.create_and_start_with_data(l, lsp_reader_proc)

	uri := path_to_uri(root)
	params := fmt.aprintf(
		`{{"processId":null,"rootUri":%s,"rootPath":%s,"workspaceFolders":[{{"uri":%s,"name":"root"}}],` +
		`"capabilities":{{"textDocument":{{"completion":{{"completionItem":{{"snippetSupport":false}}}},` +
		`"hover":{{"contentFormat":["plaintext","markdown"]}},"publishDiagnostics":{{}}}},"window":{{"workDoneProgress":true}}}}}}`,
		jstr(uri), jstr(root), jstr(uri),
	)
	lsp_request(l, "initialize", params)
	return true
}

lsp_stop :: proc(l: ^Lsp) {
	if !l.alive do return
	lsp_request(l, "shutdown", "null")
	lsp_notify(l, "exit", "null")
	os.close(l.stdin_w)
	l.stdin_w = nil
	l.alive = false
	_, _ = os.process_wait(l.process, 500 * 1_000_000)
	_ = os.process_kill(l.process)
}

// Stops the server, joins the reader thread and resets the client so a new
// server can be started (used when switching projects).
lsp_shutdown :: proc(l: ^Lsp) {
	if l.reader == nil {
		l^ = {}
		return
	}
	lsp_stop(l)
	if l.stdin_w != nil {
		// already marked dead (EOF or a failed write) but not stopped: the process may
		// still hold stdout open, which would block the reader join below forever
		os.close(l.stdin_w)
		l.stdin_w = nil
		_ = os.process_kill(l.process)
	}
	_, _ = os.process_wait(l.process, 1000 * 1_000_000) // reap after the kill
	thread.join(l.reader)
	thread.destroy(l.reader)
	os.close(l.stdout_r)
	for m in l.inbox do json.destroy_value(m)
	delete(l.inbox)
	delete(l.pending)
	l^ = {}
}

lsp_send_raw :: proc(l: ^Lsp, body: string) {
	if !l.alive do return
	hdr := fmt.tprintf("Content-Length: %d\r\n\r\n", len(body))
	_, e1 := os.write_string(l.stdin_w, hdr)
	_, e2 := os.write_string(l.stdin_w, body)
	if e1 != nil || e2 != nil do l.alive = false
}

lsp_request :: proc(l: ^Lsp, method, params: string) -> int {
	id := l.next_id
	l.next_id += 1
	l.pending[id] = method
	lsp_send_raw(l, fmt.tprintf(`{{"jsonrpc":"2.0","id":%d,"method":%s,"params":%s}}`, id, jstr(method), params))
	return id
}

lsp_notify :: proc(l: ^Lsp, method, params: string) {
	lsp_send_raw(l, fmt.tprintf(`{{"jsonrpc":"2.0","method":%s,"params":%s}}`, jstr(method), params))
}

lsp_respond :: proc(l: ^Lsp, id: json.Value, result: string) {
	idtxt, _ := json.marshal(id, allocator = context.temp_allocator)
	lsp_send_raw(l, fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}`, string(idtxt), result))
}

lsp_poll :: proc(l: ^Lsp) -> (out: [dynamic]json.Value) {
	sync.mutex_lock(&l.mu)
	out = l.inbox
	l.inbox = {}
	sync.mutex_unlock(&l.mu)
	return
}

@(private = "file")
lsp_reader_proc :: proc(data: rawptr) {
	l := cast(^Lsp)data
	buf: [dynamic]u8
	chunk: [16 * 1024]u8
	for {
		n, err := os.read(l.stdout_r, chunk[:])
		if n <= 0 || err != nil do break
		append(&buf, ..chunk[:n])
		for {
			s := string(buf[:])
			hdr_end := strings.index(s, "\r\n\r\n")
			if hdr_end < 0 do break
			clen := -1
			for line in strings.split_lines(s[:hdr_end], context.temp_allocator) {
				if strings.has_prefix(strings.to_lower(line, context.temp_allocator), "content-length:") {
					clen, _ = strconv.parse_int(strings.trim_space(line[15:]))
				}
			}
			start := hdr_end + 4
			if clen < 0 || len(buf) < start + clen do break
			v, perr := json.parse(buf[start:start + clen], parse_integers = true)
			if perr == .None {
				sync.mutex_lock(&l.mu)
				append(&l.inbox, v)
				sync.mutex_unlock(&l.mu)
			}
			remove_range(&buf, 0, start + clen)
		}
		free_all(context.temp_allocator)
	}
	l.alive = false
}

// ---- JSON helpers -------------------------------------------------------

jstr :: proc(s: string) -> string {
	b, _ := json.marshal(s, allocator = context.temp_allocator)
	return string(b)
}

jget :: proc(v: json.Value, keys: ..string) -> json.Value {
	cur := v
	for k in keys {
		obj, ok := cur.(json.Object)
		if !ok do return nil
		cur = obj[k] or_else nil
	}
	return cur
}

jint :: proc(v: json.Value) -> int {
	#partial switch x in v {
	case json.Integer:
		return int(x)
	case json.Float:
		return int(x)
	}
	return 0
}

jstring :: proc(v: json.Value) -> string {
	s, _ := v.(json.String)
	return s
}

jarr :: proc(v: json.Value) -> json.Array {
	a, _ := v.(json.Array)
	return a
}

path_to_uri :: proc(p: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "file://")
	for c in transmute([]u8)p {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '-', '_', '.', '~':
			strings.write_byte(&b, c)
		case:
			fmt.sbprintf(&b, "%%%02X", c)
		}
	}
	return strings.to_string(b)
}

uri_to_path :: proc(uri: string) -> string {
	s := strings.trim_prefix(uri, "file://")
	b := strings.builder_make()
	for i := 0; i < len(s); i += 1 {
		if s[i] == '%' && i + 2 < len(s) {
			v, ok := strconv.parse_int(s[i + 1:i + 3], 16)
			if ok {
				strings.write_byte(&b, u8(v))
				i += 2
				continue
			}
		}
		strings.write_byte(&b, s[i])
	}
	return strings.to_string(b)
}

dir_of :: proc(p: string) -> string {
	i := strings.last_index_byte(p, '/')
	if i < 0 do return "."
	if i == 0 do return "/"
	return p[:i]
}
