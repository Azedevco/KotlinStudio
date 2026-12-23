package studio

// Text buffer: lines of bytes, cursor + selection, snapshot undo.
// Columns are byte offsets; LSP positions are converted to UTF-16 at the edge.

import "core:os"
import "core:strings"
import "core:unicode/utf8"
import rl "libs:raylib"

Pos :: struct {
	line, col: int,
}

Diag :: struct {
	start, end: Pos,
	severity:   int, // 1 error, 2 warning, 3 info, 4 hint
	message:    string,
	code:       string,
}

Sem_Tok :: struct {
	line, col, len, kind: int,
}

Lex_State :: enum u8 {
	Code,
	Block_Comment,
	Raw_String,
}

Buffer :: struct {
	lex_st:       [dynamic]Lex_State, // lex_st[i] = lexer state at the start of line i
	lex_valid:    int, // lex_st[0:lex_valid] is up to date
	path:         string,
	uri:          string,
	name:         string,
	lines:        [dynamic][dynamic]u8,
	cur:          Pos,
	anchor:       Pos,
	has_sel:      bool,
	want_col:     int,
	scroll_line:  f32,
	scroll_x:     f32,
	dirty:        bool,
	version:      int,
	needs_sync:   bool,
	last_edit:    f64,
	sem:          [dynamic]Sem_Tok,
	undo:         [dynamic]string,
	redo:         [dynamic]string,
	last_undo_at: f64,
	opened:       bool,
	binary:       bool, // not text: shown as a read-only placeholder, never written
	size:         i64,
}

BINARY_EXTS :: []string {
	"jks", "keystore", "p12", "bks", "png", "jpg", "jpeg", "gif", "webp", "ico", "jar", "aar", "apk", "aab",
	"so", "class", "dex", "zip", "gz", "tar", "7z", "pdf", "ttf", "otf", "woff", "woff2", "bin", "o", "a",
	"mp3", "mp4", "ogg", "wav", "db", "sqlite",
}

// Binary = a known binary extension, a NUL byte, or invalid UTF-8 in the first 8 KB.
looks_binary :: proc(name: string, head: []u8, truncated: bool) -> bool {
	dot := strings.last_index_byte(name, '.')
	if dot > 0 {
		ext := strings.to_lower(name[dot + 1:], context.temp_allocator)
		for e in BINARY_EXTS do if e == ext do return true
	}
	for c in head do if c == 0 do return true
	i := 0
	for i < len(head) {
		r, n := utf8.decode_rune(head[i:])
		if r == utf8.RUNE_ERROR && n <= 1 {
			// a multi-byte rune cut by the 8 KB window is fine
			if truncated && len(head) - i < 4 do return false
			return true
		}
		i += n
	}
	return false
}

buffer_load :: proc(path: string) -> (b: ^Buffer, ok: bool) {
	f, ferr := os.open(path)
	if ferr != nil do return nil, false
	size, _ := os.file_size(f)
	head: [8192]u8
	n, _ := os.read_at_least(f, head[:], min(int(size), len(head)))
	os.close(f)
	name := path[strings.last_index_byte(path, '/') + 1:]
	if looks_binary(name, head[:max(0, n)], size > i64(len(head))) {
		b = new(Buffer)
		b.path = strings.clone(path)
		b.uri = path_to_uri(path)
		b.name = b.path[strings.last_index_byte(b.path, '/') + 1:]
		b.binary = true
		b.size = size
		buffer_set_text(b, "")
		b.version = 1
		return b, true
	}
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil do return nil, false
	b = new(Buffer)
	b.path = strings.clone(path)
	b.uri = path_to_uri(path)
	b.name = b.path[strings.last_index_byte(b.path, '/') + 1:]
	b.size = i64(len(data))
	buffer_set_text(b, string(data))
	delete(data)
	b.version = 1
	return b, true
}

buffer_set_text :: proc(b: ^Buffer, text: string) {
	lex_invalidate(b, 0)
	for &l in b.lines do delete(l)
	clear(&b.lines)
	t, _ := strings.replace_all(text, "\r\n", "\n", context.temp_allocator)
	for line in strings.split(t, "\n", context.temp_allocator) {
		l := make([dynamic]u8)
		for c in transmute([]u8)line {
			if c == '\t' do append(&l, ' ', ' ', ' ', ' ')
			else do append(&l, c)
		}
		append(&b.lines, l)
	}
	if len(b.lines) == 0 do append(&b.lines, make([dynamic]u8))
	b.cur = clamp_pos(b, b.cur)
	b.has_sel = false
}

buffer_text :: proc(b: ^Buffer, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	for l, i in b.lines {
		if i > 0 do strings.write_byte(&sb, '\n')
		strings.write_bytes(&sb, l[:])
	}
	return strings.to_string(sb)
}

buffer_save :: proc(b: ^Buffer) -> bool {
	if b.binary do return false // never write over a binary file
	t := buffer_text(b, context.temp_allocator)
	if os.write_entire_file(b.path, transmute([]u8)t) != nil do return false
	b.dirty = false
	return true
}

clamp_pos :: proc(b: ^Buffer, p: Pos) -> Pos {
	r := p
	r.line = clamp(r.line, 0, len(b.lines) - 1)
	r.col = clamp(r.col, 0, len(b.lines[r.line]))
	return r
}

pos_less :: proc(a, b: Pos) -> bool {
	return a.line < b.line || (a.line == b.line && a.col < b.col)
}

sel_range :: proc(b: ^Buffer) -> (lo, hi: Pos) {
	if pos_less(b.anchor, b.cur) do return b.anchor, b.cur
	return b.cur, b.anchor
}

sel_text :: proc(b: ^Buffer, allocator := context.temp_allocator) -> string {
	if !b.has_sel do return ""
	lo, hi := sel_range(b)
	return range_text(b, lo, hi, allocator)
}

range_text :: proc(b: ^Buffer, lo, hi: Pos, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for ln := lo.line; ln <= hi.line; ln += 1 {
		l := b.lines[ln][:]
		s := ln == lo.line ? lo.col : 0
		e := ln == hi.line ? hi.col : len(l)
		strings.write_bytes(&sb, l[s:e])
		if ln != hi.line do strings.write_byte(&sb, '\n')
	}
	return strings.to_string(sb)
}

// ---- editing ------------------------------------------------------------

push_undo :: proc(b: ^Buffer, now: f64, force := false) {
	if !force && now - b.last_undo_at < 0.8 && len(b.undo) > 0 {
		b.last_undo_at = now
		return
	}
	append(&b.undo, buffer_text(b))
	// bound memory: at most 200 snapshots and ~48 MB of snapshot text
	total := 0
	for s in b.undo do total += len(s)
	for len(b.undo) > 1 && (len(b.undo) > 200 || total > 48 << 20) {
		total -= len(b.undo[0])
		delete(b.undo[0])
		ordered_remove(&b.undo, 0)
	}
	for s in b.redo do delete(s)
	clear(&b.redo)
	b.last_undo_at = now
}

mark_changed :: proc(b: ^Buffer, now: f64) {
	if b.binary {
		// read-only placeholder: drop whatever an edit path inserted
		buffer_set_text(b, "")
		b.dirty = false
		return
	}
	b.dirty = true
	b.needs_sync = true
	b.last_edit = now
	b.version += 1
	// safety net for edit paths that did not invalidate explicitly
	lex_invalidate(b, min(b.cur.line, b.anchor.line))
	// stale semantic tokens/diagnostics would be misplaced; keep diags (they refresh fast)
	clear(&b.sem)
}

delete_range :: proc(b: ^Buffer, lo, hi: Pos) {
	if lo == hi do return
	lex_invalidate(b, lo.line)
	first := &b.lines[lo.line]
	tail := b.lines[hi.line][hi.col:]
	tmp := make([dynamic]u8, context.temp_allocator)
	append(&tmp, ..tail)
	resize(first, lo.col)
	append(first, ..tmp[:])
	for ln := hi.line; ln > lo.line; ln -= 1 {
		delete(b.lines[ln])
		ordered_remove(&b.lines, ln)
	}
	b.cur = lo
	b.has_sel = false
}

delete_selection :: proc(b: ^Buffer) -> bool {
	if !b.has_sel do return false
	lo, hi := sel_range(b)
	if lo == hi {
		b.has_sel = false
		return false
	}
	delete_range(b, lo, hi)
	return true
}

insert_text :: proc(b: ^Buffer, text: string) {
	delete_selection(b)
	lex_invalidate(b, b.cur.line)
	for r in text {
		if r == '\r' do continue
		if r == '\n' {
			line := &b.lines[b.cur.line]
			rest := make([dynamic]u8)
			append(&rest, ..line[b.cur.col:])
			resize(line, b.cur.col)
			inject_at(&b.lines, b.cur.line + 1, rest)
			b.cur = {b.cur.line + 1, 0}
		} else if r == '\t' {
			for _ in 0 ..< 4 do insert_byte(b, ' ')
		} else {
			bytes, n := utf8.encode_rune(r)
			for i in 0 ..< n do insert_byte(b, bytes[i])
		}
	}
	b.want_col = b.cur.col
}

@(private = "file")
insert_byte :: proc(b: ^Buffer, c: u8) {
	inject_at(&b.lines[b.cur.line], b.cur.col, c)
	b.cur.col += 1
}

leading_spaces :: proc(l: []u8) -> int {
	n := 0
	for c in l {
		if c != ' ' do break
		n += 1
	}
	return n
}

// Newline with auto-indent; extra level after an opening bracket.
insert_newline :: proc(b: ^Buffer) {
	delete_selection(b)
	line := b.lines[b.cur.line][:]
	ind := leading_spaces(line)
	before := strings.trim_right_space(string(line[:b.cur.col]))
	after := strings.trim_left_space(string(line[b.cur.col:]))
	opens := len(before) > 0 && strings.contains_rune("{([", rune(before[len(before) - 1]))
	closes := len(after) > 0 && strings.contains_rune("})]", rune(after[0]))
	pad := strings.repeat(" ", ind, context.temp_allocator)
	if opens {
		inner := strings.repeat(" ", ind + 4, context.temp_allocator)
		insert_text(b, strings.concatenate({"\n", inner}, context.temp_allocator))
		if closes {
			save := b.cur
			insert_text(b, strings.concatenate({"\n", pad}, context.temp_allocator))
			b.cur = save
		}
	} else {
		insert_text(b, strings.concatenate({"\n", pad}, context.temp_allocator))
	}
}

backspace :: proc(b: ^Buffer) {
	if delete_selection(b) do return
	if b.cur.col > 0 {
		l := b.lines[b.cur.line][:]
		n := 1
		// delete a whole indent step when only spaces precede the cursor
		if leading_spaces(l) >= b.cur.col && b.cur.col % 4 == 0 do n = 4
		// keep UTF-8 sequences intact
		for n == 1 && b.cur.col - n > 0 && (l[b.cur.col - n] & 0xC0) == 0x80 do n += 1
		n = min(n, b.cur.col)
		delete_range(b, {b.cur.line, b.cur.col - n}, b.cur)
	} else if b.cur.line > 0 {
		prev := len(b.lines[b.cur.line - 1])
		delete_range(b, {b.cur.line - 1, prev}, b.cur)
	}
	b.want_col = b.cur.col
}

delete_forward :: proc(b: ^Buffer) {
	if delete_selection(b) do return
	l := b.lines[b.cur.line][:]
	if b.cur.col < len(l) {
		n := 1
		for b.cur.col + n < len(l) && (l[b.cur.col + n] & 0xC0) == 0x80 do n += 1
		delete_range(b, b.cur, {b.cur.line, b.cur.col + n})
	} else if b.cur.line + 1 < len(b.lines) {
		delete_range(b, b.cur, {b.cur.line + 1, 0})
	}
}

is_word :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c >= 0x80
}

word_start :: proc(b: ^Buffer, p: Pos) -> int {
	l := b.lines[p.line][:]
	c := p.col
	for c > 0 && is_word(l[c - 1]) do c -= 1
	return c
}

word_end :: proc(b: ^Buffer, p: Pos) -> int {
	l := b.lines[p.line][:]
	c := p.col
	for c < len(l) && is_word(l[c]) do c += 1
	return c
}

// ---- UTF-16 <-> byte column conversion for LSP ----------------------------

col_to_utf16 :: proc(b: ^Buffer, line, col: int) -> int {
	if line < 0 || line >= len(b.lines) do return col
	s := string(b.lines[line][:min(col, len(b.lines[line]))])
	n := 0
	for r in s do n += r > 0xFFFF ? 2 : 1
	return n
}

utf16_to_col :: proc(b: ^Buffer, line, u: int) -> int {
	if line < 0 || line >= len(b.lines) do return u
	s := string(b.lines[line][:])
	n := 0
	for r, i in s {
		if n >= u do return i
		n += r > 0xFFFF ? 2 : 1
	}
	return len(s)
}

// ---- cached lexer state --------------------------------------------------

// Marks cached lexer states for lines > `line` as stale (line's own start state stays valid).
lex_invalidate :: proc(b: ^Buffer, line: int) {
	b.lex_valid = min(b.lex_valid, max(line, 0) + 1)
}

// Lexer state at the start of `line`, extending the cache incrementally.
lex_state_at :: proc(b: ^Buffer, line: int) -> Lex_State {
	@(static) scratch: [dynamic]rl.Color
	line := clamp(line, 0, len(b.lines) - 1)
	if len(b.lex_st) == 0 do append(&b.lex_st, Lex_State.Code)
	if b.lex_valid < 1 do b.lex_valid = 1
	for b.lex_valid <= line {
		i := b.lex_valid - 1
		l := b.lines[i][:]
		if len(scratch) < len(l) do resize(&scratch, len(l) * 2)
		st := color_line(l, b.lex_st[i], scratch[:])
		if len(b.lex_st) <= i + 1 do append(&b.lex_st, st)
		else do b.lex_st[i + 1] = st
		b.lex_valid += 1
	}
	return b.lex_st[line]
}
