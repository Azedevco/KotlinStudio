package studio

// Vim emulation (opt-in, toggled with the toolbar "VIM" button, Ctrl+Alt+V or
// :set vim / :set novim; persisted as `vim=1` in ~/.config/kotlin-studio/config).
//
// Modes: NORMAL, INSERT, VISUAL, VISUAL LINE, plus the ':' command line and
// '/' '?' search. The engine consumes plain runes (special keys are mapped to the
// K_* values below, Ctrl+x to x & 0x1f) so it can be driven headlessly by the
// self-test (STUDIO_VIMTEST=1, see vim_selftest).

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import rl "libs:raylib"

K_ESC :: rune(0x1B)
K_CR :: rune('\r')
K_BS :: rune(0x08)
K_TAB :: rune('\t')
K_DEL :: rune(0x7F)
K_UP :: rune(0xE000)
K_DOWN :: rune(0xE001)
K_LEFT :: rune(0xE002)
K_RIGHT :: rune(0xE003)
K_HOME :: rune(0xE004)
K_END :: rune(0xE005)
K_PGUP :: rune(0xE006)
K_PGDN :: rune(0xE007)

ctrl_key :: proc(c: rune) -> rune {
	return c & 0x1f
}

Vim_Mode :: enum {
	Normal,
	Insert,
	Visual,
	Visual_Line,
	Cmdline,
}

Vim_Reg :: struct {
	text:     string,
	linewise: bool, // text ends with '\n'
}

Vim_Parse :: enum {
	More, // command incomplete, wait for more keys
	Done,
	Bad,
}

Vim_Motion :: struct {
	pos:       Pos,
	linewise:  bool,
	inclusive: bool,
	vertical:  bool, // j/k: keep the remembered column
	eol:       bool, // $: stick to end of line on later j/k
}

Vim :: struct {
	enabled:      bool,
	clipboard:    bool, // unnamed register <-> system clipboard
	mode:         Vim_Mode,
	prev_mode:    Vim_Mode, // mode the command line was opened from
	pending:      [dynamic]rune, // keys of the normal/visual command being typed
	vstart:       Pos, // visual mode anchor
	want_eol:     bool,
	cmd:          [dynamic]u8,
	cmd_kind:     rune, // ':' '/' '?'
	vis_lo:       int, // line range of the last visual selection ('<,'>)
	vis_hi:       int,
	regs:         map[rune]Vim_Reg,
	search:       string,
	search_back:  bool,
	search_word:  bool,
	hl:           bool, // highlight search matches (:noh clears)
	find_ch:      rune,
	find_kind:    rune, // f F t T of the last character search
	dot:          [dynamic]rune, // keys of the last change (for '.')
	rec:          [dynamic]rune, // change being recorded (insert session until Esc)
	recording:    bool,
	replaying:    bool,
	ins_keys:     [dynamic]rune, // keys typed in the current insert session
	ins_count:    int,
	ins_cmd:      rune,
	msg:          string,
}

// ---- small helpers -------------------------------------------------------------

vim_msg :: proc(s: string) {
	delete(app.vim.msg)
	app.vim.msg = strings.clone(s)
	if rl.IsWindowReady() do set_status(s)
}

vim_init :: proc() {
	app.vim.enabled = config_get_bool("vim", false)
	app.vim.clipboard = config_get_bool("vim_clipboard", true)
}

vim_set_enabled :: proc(on: bool) {
	v := &app.vim
	if v.mode == .Insert || v.mode == .Visual || v.mode == .Visual_Line {
		if b := cur_buf(); b != nil do b.has_sel = false
	}
	v.enabled = on
	v.mode = .Normal
	v.recording = false
	clear(&v.pending)
	clear(&v.cmd)
	config_set("vim", on ? "1" : "0")
	vim_msg(on ? "Vim mode is on (Ctrl+Alt+V / :set novim turns it off)" : "Vim mode is off")
}

vim_mode_label :: proc() -> string {
	switch app.vim.mode {
	case .Normal:
		return "NORMAL"
	case .Insert:
		return "-- INSERT --"
	case .Visual:
		return "-- VISUAL --"
	case .Visual_Line:
		return "-- VISUAL LINE --"
	case .Cmdline:
		return ""
	}
	return ""
}

next_col :: proc(l: []u8, c: int) -> int {
	if c >= len(l) do return len(l)
	c2 := c + 1
	for c2 < len(l) && (l[c2] & 0xC0) == 0x80 do c2 += 1
	return c2
}

prev_col :: proc(l: []u8, c: int) -> int {
	if c <= 0 do return 0
	c2 := min(c, len(l)) - 1
	for c2 > 0 && (l[c2] & 0xC0) == 0x80 do c2 -= 1
	return max(c2, 0)
}

last_col :: proc(l: []u8) -> int {
	return len(l) == 0 ? 0 : prev_col(l, len(l))
}

first_nb :: proc(b: ^Buffer, ln: int) -> int {
	l := b.lines[ln][:]
	n := leading_spaces(l)
	return n >= len(l) ? last_col(l) : n
}

is_blank_line :: proc(b: ^Buffer, ln: int) -> bool {
	return len(strings.trim_space(string(b.lines[ln][:]))) == 0
}

@(private = "file")
cls :: proc(c: u8, big: bool) -> int {
	if c == ' ' || c == '\t' || c == '\n' do return 0
	if big do return 1
	return is_word(c) ? 1 : 2
}

@(private = "file")
ch_at :: proc(b: ^Buffer, p: Pos) -> u8 {
	l := b.lines[p.line][:]
	return p.col < len(l) ? l[p.col] : '\n'
}

// Steps over characters with a virtual '\n' at the end of every line.
@(private = "file")
fwd :: proc(b: ^Buffer, p: ^Pos) -> bool {
	l := b.lines[p.line][:]
	if p.col < len(l) {
		p.col = next_col(l, p.col)
		return true
	}
	if p.line + 1 < len(b.lines) {
		p^ = {p.line + 1, 0}
		return true
	}
	return false
}

@(private = "file")
bwd :: proc(b: ^Buffer, p: ^Pos) -> bool {
	if p.col > 0 {
		p.col = prev_col(b.lines[p.line][:], p.col)
		return true
	}
	if p.line > 0 {
		p.line -= 1
		p.col = len(b.lines[p.line])
		return true
	}
	return false
}

// Inclusive end within the line (operators never cross the line end this way).
@(private = "file")
incl_end :: proc(b: ^Buffer, p: Pos) -> Pos {
	return {p.line, next_col(b.lines[p.line][:], p.col)}
}

// ---- motions ---------------------------------------------------------------------

@(private = "file")
motion_w :: proc(b: ^Buffer, p: Pos, big: bool, n: int) -> Pos {
	p := p
	last := len(b.lines) - 1
	for _ in 0 ..< n {
		c := cls(ch_at(b, p), big)
		if c != 0 {
			for {
				if !fwd(b, &p) do return {last, len(b.lines[last])}
				if cls(ch_at(b, p), big) != c do break
			}
		}
		for cls(ch_at(b, p), big) == 0 {
			if p.col >= len(b.lines[p.line]) {
				if p.line >= last do return {last, len(b.lines[last])}
				p = {p.line + 1, 0}
				if len(b.lines[p.line]) == 0 do break // an empty line is a word
				continue
			}
			fwd(b, &p)
		}
	}
	return p
}

@(private = "file")
motion_e :: proc(b: ^Buffer, p: Pos, big: bool, n: int) -> Pos {
	p := p
	for _ in 0 ..< n {
		if !fwd(b, &p) do return p
		for cls(ch_at(b, p), big) == 0 {
			if !fwd(b, &p) do return p
		}
		c := cls(ch_at(b, p), big)
		for {
			q := p
			if !fwd(b, &q) || q.line != p.line || cls(ch_at(b, q), big) != c do break
			p = q
		}
	}
	return p
}

@(private = "file")
motion_b :: proc(b: ^Buffer, p: Pos, big: bool, n: int) -> Pos {
	p := p
	for _ in 0 ..< n {
		if !bwd(b, &p) do return p
		for cls(ch_at(b, p), big) == 0 {
			if len(b.lines[p.line]) == 0 do break
			if !bwd(b, &p) do return p
		}
		if len(b.lines[p.line]) == 0 do continue
		c := cls(ch_at(b, p), big)
		l := b.lines[p.line][:]
		for p.col > 0 {
			q := prev_col(l, p.col)
			if cls(l[q], big) != c do break
			p.col = q
		}
	}
	return p
}

@(private = "file")
find_char :: proc(b: ^Buffer, p: Pos, ch: rune, kind: rune, n: int, rep: bool) -> (Pos, bool) {
	l := b.lines[p.line][:]
	buf, sz := utf8.encode_rune(ch)
	s := string(buf[:sz])
	found := -1
	switch kind {
	case 'f', 't':
		start := next_col(l, p.col)
		if kind == 't' && rep do start = next_col(l, start)
		for _ in 0 ..< n {
			if start >= len(l) do return p, false
			i := strings.index(string(l[start:]), s)
			if i < 0 do return p, false
			found = start + i
			start = next_col(l, found)
		}
		if kind == 't' do found = prev_col(l, found)
	case 'F', 'T':
		end := p.col
		if kind == 'T' && rep do end = prev_col(l, end)
		for _ in 0 ..< n {
			if end <= 0 do return p, false
			i := strings.last_index(string(l[:end]), s)
			if i < 0 do return p, false
			found = i
			end = i
		}
		if kind == 'T' do found = next_col(l, found)
	case:
		return p, false
	}
	return {p.line, found}, true
}

// Finds the `close` that matches depth 0 after `from` (exclusive).
@(private = "file")
scan_fwd :: proc(b: ^Buffer, from: Pos, open, close: u8) -> (Pos, bool) {
	depth := 0
	ln, c := from.line, from.col + 1
	for ln < len(b.lines) {
		l := b.lines[ln][:]
		for ; c < len(l); c += 1 {
			if l[c] == open {
				depth += 1
			} else if l[c] == close {
				if depth == 0 do return {ln, c}, true
				depth -= 1
			}
		}
		ln += 1
		c = 0
	}
	return {}, false
}

// Finds the unmatched `open` before `from` (exclusive).
@(private = "file")
scan_bwd :: proc(b: ^Buffer, from: Pos, open, close: u8) -> (Pos, bool) {
	depth := 0
	ln, c := from.line, from.col - 1
	for ln >= 0 {
		l := b.lines[ln][:]
		c = min(c, len(l) - 1)
		for ; c >= 0; c -= 1 {
			if l[c] == close {
				depth += 1
			} else if l[c] == open {
				if depth == 0 do return {ln, c}, true
				depth -= 1
			}
		}
		ln -= 1
		if ln >= 0 do c = len(b.lines[ln]) - 1
	}
	return {}, false
}

@(private = "file")
match_pair :: proc(b: ^Buffer, p: Pos) -> (Pos, bool) {
	l := b.lines[p.line][:]
	for j in p.col ..< len(l) {
		switch l[j] {
		case '(':
			return scan_fwd(b, {p.line, j}, '(', ')')
		case '[':
			return scan_fwd(b, {p.line, j}, '[', ']')
		case '{':
			return scan_fwd(b, {p.line, j}, '{', '}')
		case ')':
			return scan_bwd(b, {p.line, j}, '(', ')')
		case ']':
			return scan_bwd(b, {p.line, j}, '[', ']')
		case '}':
			return scan_bwd(b, {p.line, j}, '{', '}')
		}
	}
	return p, false
}

// Plain-text search (case-sensitive); `word` = whole-word match (* and #).
vim_find :: proc(b: ^Buffer, pat: string, from: Pos, back, word: bool) -> (Pos, bool) {
	if pat == "" do return from, false
	n := len(b.lines)
	ok_at :: proc(l: string, i, n: int, word: bool) -> bool {
		if !word do return true
		return (i == 0 || !is_word(l[i - 1])) && (i + n >= len(l) || !is_word(l[i + n]))
	}
	for step in 0 ..= n {
		if !back {
			ln := (from.line + step) % n
			l := string(b.lines[ln][:])
			start := step == 0 ? from.col + 1 : 0
			limit := step == n ? from.col + 1 : len(l) + 1 // wrapped back to the start line
			for start <= len(l) {
				i := strings.index(l[start:], pat)
				if i < 0 do break
				at := start + i
				if at >= limit do break
				if ok_at(l, at, len(pat), word) do return {ln, at}, true
				start = at + 1
			}
		} else {
			ln := ((from.line - step) % n + n) % n
			l := string(b.lines[ln][:])
			end := step == 0 ? from.col : len(l)
			lower := step == n ? from.col : -1
			for end > 0 {
				i := strings.last_index(l[:min(len(l), end + len(pat) - 1)], pat)
				if i < 0 || i <= lower do break
				if ok_at(l, i, len(pat), word) do return {ln, i}, true
				end = i
			}
		}
	}
	return from, false
}

@(private = "file")
word_under_cursor :: proc(b: ^Buffer) -> (s, e: int, ok: bool) {
	l := b.lines[b.cur.line][:]
	c := b.cur.col
	for c < len(l) && !is_word(l[c]) do c += 1
	if c >= len(l) do return 0, 0, false
	s, e = c, c
	for s > 0 && is_word(l[s - 1]) do s -= 1
	for e < len(l) && is_word(l[e]) do e += 1
	return s, e, true
}

vim_set_search :: proc(pat: string, back, word: bool) {
	v := &app.vim
	if pat != v.search {
		delete(v.search)
		v.search = strings.clone(pat)
	}
	v.search_back = back
	v.search_word = word
	v.hl = true
}

@(private = "file")
read_count :: proc(keys: []rune, i: int) -> (count: int, has: bool, j: int) {
	j = i
	for j < len(keys) && keys[j] >= '0' && keys[j] <= '9' {
		if keys[j] == '0' && !has do break
		count = count * 10 + int(keys[j] - '0')
		has = true
		j += 1
	}
	return
}

// Parses one motion starting at keys[i].
@(private = "file")
vim_motion :: proc(b: ^Buffer, keys: []rune, i: int, count: int, has_count: bool) -> (m: Vim_Motion, st: Vim_Parse) {
	v := &app.vim
	n := max(count, 1)
	p := b.cur
	l := b.lines[p.line][:]
	last := len(b.lines) - 1
	m.pos = p
	st = .Done
	switch keys[i] {
	case 'h', K_LEFT, K_BS:
		for _ in 0 ..< n do p.col = prev_col(l, p.col)
		m.pos = p
	case 'l', K_RIGHT, ' ':
		for _ in 0 ..< n do p.col = next_col(l, p.col)
		m.pos = p
	case 'j', K_DOWN, ctrl_key('n'), ctrl_key('j'):
		if p.line >= last do return m, .Bad
		m.pos = {min(p.line + n, last), 0}
		m.linewise, m.vertical = true, true
	case 'k', K_UP, ctrl_key('p'):
		if p.line == 0 do return m, .Bad
		m.pos = {max(p.line - n, 0), 0}
		m.linewise, m.vertical = true, true
	case '+', K_CR:
		if p.line >= last do return m, .Bad
		ln := min(p.line + n, last)
		m.pos = {ln, first_nb(b, ln)}
		m.linewise = true
	case '-':
		if p.line == 0 do return m, .Bad
		ln := max(p.line - n, 0)
		m.pos = {ln, first_nb(b, ln)}
		m.linewise = true
	case '_':
		ln := min(p.line + n - 1, last)
		m.pos = {ln, first_nb(b, ln)}
		m.linewise = true
	case 'w', 'W':
		m.pos = motion_w(b, p, keys[i] == 'W', n)
	case 'b', 'B':
		m.pos = motion_b(b, p, keys[i] == 'B', n)
	case 'e', 'E':
		m.pos = motion_e(b, p, keys[i] == 'E', n)
		m.inclusive = true
	case '0', K_HOME:
		m.pos = {p.line, 0}
	case '^':
		m.pos = {p.line, first_nb(b, p.line)}
	case '$', K_END:
		ln := min(p.line + n - 1, last)
		m.pos = {ln, last_col(b.lines[ln][:])}
		m.inclusive, m.eol = true, true
	case 'G':
		ln := has_count ? clamp(count - 1, 0, last) : last
		m.pos = {ln, first_nb(b, ln)}
		m.linewise = true
	case 'g':
		if i + 1 >= len(keys) do return m, .More
		switch keys[i + 1] {
		case 'g':
			ln := has_count ? clamp(count - 1, 0, last) : 0
			m.pos = {ln, first_nb(b, ln)}
			m.linewise = true
		case '_':
			ln := min(p.line + n - 1, last)
			l2 := b.lines[ln][:]
			c := len(l2)
			for c > 0 && l2[c - 1] == ' ' do c -= 1
			m.pos = {ln, prev_col(l2, c)}
			m.inclusive = true
		case:
			return m, .Bad
		}
	case 'f', 'F', 't', 'T':
		if i + 1 >= len(keys) do return m, .More
		v.find_ch = keys[i + 1]
		v.find_kind = keys[i]
		pos, ok := find_char(b, p, v.find_ch, v.find_kind, n, false)
		if !ok do return m, .Bad
		m.pos = pos
		m.inclusive = keys[i] == 'f' || keys[i] == 't'
	case ';', ',':
		if v.find_kind == 0 do return m, .Bad
		kind := v.find_kind
		if keys[i] == ',' {
			switch kind {
			case 'f':
				kind = 'F'
			case 'F':
				kind = 'f'
			case 't':
				kind = 'T'
			case 'T':
				kind = 't'
			}
		}
		pos, ok := find_char(b, p, v.find_ch, kind, n, true)
		if !ok do return m, .Bad
		m.pos = pos
		m.inclusive = kind == 'f' || kind == 't'
	case '%':
		pos, ok := match_pair(b, p)
		if !ok do return m, .Bad
		m.pos = pos
		m.inclusive = true
	case 'H', 'M', 'L':
		top := clamp(int(b.scroll_line), 0, last)
		bot := clamp(top + visible_lines() - 1, top, last)
		ln := keys[i] == 'H' ? min(top + n - 1, bot) : keys[i] == 'L' ? max(bot - n + 1, top) : (top + bot) / 2
		m.pos = {ln, first_nb(b, ln)}
		m.linewise = true
	case '}':
		ln := p.line
		for _ in 0 ..< n {
			ln += 1
			for ln <= last && is_blank_line(b, ln) do ln += 1
			for ln <= last && !is_blank_line(b, ln) do ln += 1
			if ln > last do break
		}
		m.pos = ln > last ? Pos{last, len(b.lines[last])} : Pos{ln, 0}
	case '{':
		ln := p.line
		for _ in 0 ..< n {
			ln -= 1
			for ln >= 0 && is_blank_line(b, ln) do ln -= 1
			for ln >= 0 && !is_blank_line(b, ln) do ln -= 1
			if ln < 0 do break
		}
		m.pos = {max(ln, 0), 0}
	case 'n', 'N':
		if v.search == "" {
			vim_msg("E35: No previous regular expression")
			return m, .Bad
		}
		back := keys[i] == 'N' ? !v.search_back : v.search_back
		pos := p
		for _ in 0 ..< n {
			ok: bool
			pos, ok = vim_find(b, v.search, pos, back, v.search_word)
			if !ok {
				vim_msg(fmt.tprintf("E486: Pattern not found: %s", v.search))
				return m, .Bad
			}
		}
		v.hl = true
		m.pos = pos
	case '*', '#':
		s, e, ok := word_under_cursor(b)
		if !ok do return m, .Bad
		vim_set_search(string(l[s:e]), keys[i] == '#', true)
		pos := Pos{p.line, s}
		for _ in 0 ..< n {
			pos, ok = vim_find(b, v.search, pos, v.search_back, true)
			if !ok do return m, .Bad
		}
		m.pos = pos
	case:
		return m, .Bad
	}
	return
}

vim_move :: proc(b: ^Buffer, m: Vim_Motion) {
	if m.vertical {
		b.cur.line = m.pos.line
		l := b.lines[b.cur.line][:]
		b.cur.col = app.vim.want_eol ? len(l) : byte_col(l, b.want_col)
	} else {
		b.cur = m.pos
		app.vim.want_eol = m.eol
		b.want_col = vis_col(b.lines[b.cur.line][:], b.cur.col)
	}
}

// ---- text objects ------------------------------------------------------------------

@(private = "file")
vim_textobj :: proc(b: ^Buffer, kind: rune, obj: rune, count: int) -> (lo, hi: Pos, linewise, ok: bool) {
	inner := kind == 'i'
	p := b.cur
	l := b.lines[p.line][:]
	switch obj {
	case 'w', 'W':
		if len(l) == 0 do return
		big := obj == 'W'
		c := min(p.col, last_col(l))
		k := cls(l[c], big)
		s, e := c, next_col(l, c)
		for s > 0 && cls(l[s - 1], big) == k do s -= 1
		for e < len(l) && cls(l[e], big) == k do e += 1
		if !inner {
			if k != 0 {
				e2 := e
				for e2 < len(l) && l[e2] == ' ' do e2 += 1
				if e2 > e {
					e = e2
				} else {
					for s > 0 && l[s - 1] == ' ' do s -= 1
				}
			} else if e < len(l) {
				k2 := cls(l[e], big)
				for e < len(l) && cls(l[e], big) == k2 do e += 1
			}
		}
		return {p.line, s}, {p.line, e}, false, true
	case '"', '\'', '`':
		q := u8(obj)
		qs := make([dynamic]int, context.temp_allocator)
		for j in 0 ..< len(l) do if l[j] == q && (j == 0 || l[j - 1] != '\\') do append(&qs, j)
		s, e := -1, -1
		for k := 0; k + 1 < len(qs); k += 2 {
			if p.col >= qs[k] && p.col <= qs[k + 1] {
				s, e = qs[k], qs[k + 1]
				break
			}
		}
		if s < 0 {
			for k := 0; k + 1 < len(qs); k += 2 {
				if qs[k] > p.col {
					s, e = qs[k], qs[k + 1]
					break
				}
			}
		}
		if s < 0 do return
		if inner do return {p.line, s + 1}, {p.line, e}, false, true
		lo2, hi2 := s, e + 1
		j := hi2
		for j < len(l) && l[j] == ' ' do j += 1
		if j > hi2 {
			hi2 = j
		} else {
			for lo2 > 0 && l[lo2 - 1] == ' ' do lo2 -= 1
		}
		return {p.line, lo2}, {p.line, hi2}, false, true
	case '(', ')', 'b', '{', '}', 'B', '[', ']', '<', '>':
		open, close: u8 = '(', ')'
		switch obj {
		case '{', '}', 'B':
			open, close = '{', '}'
		case '[', ']':
			open, close = '[', ']'
		case '<', '>':
			open, close = '<', '>'
		}
		o: Pos
		found: bool
		if p.col < len(l) && l[p.col] == open {
			o, found = p, true
		} else {
			o, found = scan_bwd(b, p, open, close)
		}
		if !found do return
		for _ in 1 ..< max(count, 1) {
			o, found = scan_bwd(b, o, open, close)
			if !found do return
		}
		cl, ok2 := scan_fwd(b, o, open, close)
		if !ok2 do return
		if !inner do return o, {cl.line, cl.col + 1}, false, true
		// "{\n ... \n}" -> the lines in between, linewise
		if o.col + 1 >= len(b.lines[o.line]) && cl.line > o.line && leading_spaces(b.lines[cl.line][:]) >= cl.col {
			if cl.line - o.line < 2 do return {cl.line, 0}, {cl.line, 0}, false, true
			return {o.line + 1, 0}, {cl.line - 1, len(b.lines[cl.line - 1])}, true, true
		}
		start := Pos{o.line, o.col + 1}
		if start.col >= len(b.lines[o.line]) && o.line + 1 <= cl.line do start = {o.line + 1, 0}
		return start, cl, false, true
	case 'p':
		n := len(b.lines)
		blank := is_blank_line(b, p.line)
		s, e := p.line, p.line
		for s > 0 && is_blank_line(b, s - 1) == blank do s -= 1
		for e + 1 < n && is_blank_line(b, e + 1) == blank do e += 1
		if !inner {
			if e + 1 < n {
				for e + 1 < n && is_blank_line(b, e + 1) != blank do e += 1
			} else {
				for s > 0 && is_blank_line(b, s - 1) != blank do s -= 1
			}
		}
		return {s, 0}, {e, len(b.lines[e])}, true, true
	}
	return
}

// ---- registers ---------------------------------------------------------------------

vim_set_reg :: proc(reg: rune, text: string, linewise: bool) {
	v := &app.vim
	if reg == '_' do return
	put :: proc(r: rune, text: string, lw: bool) {
		v := &app.vim
		old := v.regs[r] or_else {}
		nt := strings.clone(text)
		delete(old.text)
		v.regs[r] = {nt, lw}
	}
	put('"', text, linewise)
	if reg >= 'a' && reg <= 'z' do put(reg, text, linewise)
	if reg >= 'A' && reg <= 'Z' {
		low := reg + 32
		old := v.regs[low] or_else {}
		put(low, strings.concatenate({old.text, text}, context.temp_allocator), old.linewise || linewise)
	}
	if (reg == 0 || reg == '+' || reg == '*') && v.clipboard && rl.IsWindowReady() {
		rl.SetClipboardText(strings.clone_to_cstring(text, context.temp_allocator))
	}
}

vim_get_reg :: proc(reg: rune) -> Vim_Reg {
	v := &app.vim
	if reg >= 'a' && reg <= 'z' do return v.regs[reg] or_else {}
	if reg >= 'A' && reg <= 'Z' do return v.regs[reg + 32] or_else {}
	r := v.regs['"'] or_else {}
	if (reg == 0 || reg == '+' || reg == '*' || reg == '"') && v.clipboard && rl.IsWindowReady() {
		// text copied in another program wins over our own register
		if cb := rl.GetClipboardText(); cb != nil {
			s := string(cb)
			if s != "" && s != r.text {
				s2, _ := strings.replace_all(s, "\r\n", "\n", context.temp_allocator)
				return {strings.clone(s2, context.temp_allocator), strings.has_suffix(s2, "\n")}
			}
		}
	}
	return r
}

// ---- editing primitives ------------------------------------------------------------------

@(private = "file")
yank :: proc(b: ^Buffer, lo, hi: Pos, linewise: bool, reg: rune) {
	t := range_text(b, lo, hi)
	if linewise do t = strings.concatenate({t, "\n"}, context.temp_allocator)
	vim_set_reg(reg, t, linewise)
}

@(private = "file")
delete_lines :: proc(b: ^Buffer, s, e: int) {
	if e + 1 < len(b.lines) {
		delete_range(b, {s, 0}, {e + 1, 0})
	} else if s > 0 {
		delete_range(b, {s - 1, len(b.lines[s - 1])}, {e, len(b.lines[e])})
	} else {
		delete_range(b, {0, 0}, {e, len(b.lines[e])})
	}
}

@(private = "file")
start_insert :: proc(b: ^Buffer, cmd: rune, count: int, push: bool, now: f64) {
	v := &app.vim
	v.mode = .Insert
	v.ins_cmd = cmd
	v.ins_count = max(count, 1)
	clear(&v.ins_keys)
	if push do push_undo(b, now, true)
}

@(private = "file")
open_line :: proc(b: ^Buffer, above: bool, now: f64) {
	if above {
		ln := b.cur.line
		ind := leading_spaces(b.lines[ln][:])
		b.cur = {ln, 0}
		insert_text(b, strings.concatenate({strings.repeat(" ", ind, context.temp_allocator), "\n"}, context.temp_allocator))
		b.cur = {ln, ind}
	} else {
		b.cur.col = len(b.lines[b.cur.line])
		insert_newline(b)
	}
	mark_changed(b, now)
}

// Applies an operator to [lo, hi) (charwise) or the lines lo.line..hi.line.
@(private = "file")
apply_op :: proc(b: ^Buffer, op: string, lo, hi: Pos, linewise: bool, reg: rune, now: f64, times := 1) {
	lo, hi := lo, hi
	if linewise {
		lo.col = 0
		hi.col = len(b.lines[hi.line])
	}
	if !linewise && lo == hi && op != "c" do return
	switch op {
	case "y":
		yank(b, lo, hi, linewise, reg)
		if linewise {
			if lo.line < b.cur.line do b.cur = {lo.line, first_nb(b, lo.line)}
			if hi.line - lo.line >= 2 do vim_msg(fmt.tprintf("%d lines yanked", hi.line - lo.line + 1))
		} else {
			b.cur = lo
		}
	case "d":
		yank(b, lo, hi, linewise, reg)
		push_undo(b, now, true)
		if linewise {
			delete_lines(b, lo.line, hi.line)
			ln := min(lo.line, len(b.lines) - 1)
			b.cur = {ln, first_nb(b, ln)}
			if hi.line - lo.line >= 2 do vim_msg(fmt.tprintf("%d fewer lines", hi.line - lo.line + 1))
		} else {
			delete_range(b, lo, hi)
			b.cur = lo
		}
		mark_changed(b, now)
	case "c":
		if !(lo == hi && !linewise) do yank(b, lo, hi, linewise, reg)
		push_undo(b, now, true)
		if linewise {
			ind := leading_spaces(b.lines[lo.line][:])
			delete_range(b, lo, hi)
			b.cur = {lo.line, 0}
			insert_text(b, strings.repeat(" ", ind, context.temp_allocator))
		} else {
			delete_range(b, lo, hi)
			b.cur = lo
		}
		mark_changed(b, now)
		start_insert(b, 'c', 1, false, now)
	case ">", "<":
		push_undo(b, now, true)
		for ln in lo.line ..= hi.line {
			l := &b.lines[ln]
			if len(l) == 0 do continue
			if op == ">" {
				for _ in 0 ..< 4 * times do inject_at(l, 0, ' ')
			} else {
				k := min(leading_spaces(l[:]), 4 * times)
				if k > 0 do remove_range(l, 0, k)
			}
		}
		lex_invalidate(b, lo.line)
		b.cur = {lo.line, first_nb(b, lo.line)}
		mark_changed(b, now)
	case "=", "gq":
		b.cur = {lo.line, first_nb(b, lo.line)}
		if !format_document(b, now) do vim_msg("Format: LSP is not ready")
	case "g~", "gu", "gU":
		push_undo(b, now, true)
		for ln in lo.line ..= hi.line {
			l := b.lines[ln][:]
			s := ln == lo.line ? lo.col : 0
			e := ln == hi.line ? min(hi.col, len(l)) : len(l)
			for j in s ..< e {
				c := l[j]
				up := c >= 'A' && c <= 'Z'
				low := c >= 'a' && c <= 'z'
				switch op {
				case "g~":
					if up do l[j] = c + 32
					else if low do l[j] = c - 32
				case "gu":
					if up do l[j] = c + 32
				case "gU":
					if low do l[j] = c - 32
				}
			}
		}
		lex_invalidate(b, lo.line)
		b.cur = lo
		mark_changed(b, now)
	}
}

@(private = "file")
join_lines :: proc(b: ^Buffer, from, count: int, now: f64) -> bool {
	if from + 1 >= len(b.lines) do return false
	last := min(from + max(count, 2) - 1, len(b.lines) - 1)
	push_undo(b, now, true)
	col := 0
	for _ in from ..< last {
		l := b.lines[from][:]
		nxt := b.lines[from + 1][:]
		ind := leading_spaces(nxt)
		rest := nxt[ind:]
		col = len(l)
		sep := ""
		if len(rest) > 0 && rest[0] != ')' && len(l) > 0 && l[len(l) - 1] != ' ' do sep = " "
		delete_range(b, {from, col}, {from + 1, ind})
		b.cur = {from, col}
		insert_text(b, sep)
	}
	b.cur = {from, col}
	mark_changed(b, now)
	return true
}

@(private = "file")
put :: proc(b: ^Buffer, reg: rune, before: bool, n: int, now: f64) -> bool {
	r := vim_get_reg(reg)
	if r.text == "" do return false
	push_undo(b, now, true)
	if r.linewise {
		body := strings.trim_suffix(r.text, "\n")
		parts := make([]string, max(n, 1), context.temp_allocator)
		for &s in parts do s = body
		text := strings.join(parts, "\n", context.temp_allocator)
		ln := b.cur.line
		if before {
			b.cur = {ln, 0}
			insert_text(b, strings.concatenate({text, "\n"}, context.temp_allocator))
		} else {
			b.cur = {ln, len(b.lines[ln])}
			insert_text(b, strings.concatenate({"\n", text}, context.temp_allocator))
			ln += 1
		}
		b.cur = {ln, first_nb(b, ln)}
	} else {
		l := b.lines[b.cur.line][:]
		if !before && len(l) > 0 do b.cur.col = next_col(l, b.cur.col)
		text := strings.repeat(r.text, max(n, 1), context.temp_allocator)
		insert_text(b, text)
		b.cur.col = prev_col(b.lines[b.cur.line][:], b.cur.col)
	}
	mark_changed(b, now)
	return true
}

@(private = "file")
undo :: proc(b: ^Buffer, redo: bool, n: int, now: f64) {
	for _ in 0 ..< max(n, 1) {
		old := buffer_text(b, context.temp_allocator)
		if !undo_step(b, now, redo) {
			vim_msg(redo ? "Already at newest change" : "Already at oldest change")
			return
		}
		// cursor to the first changed position
		ol := strings.split(old, "\n", context.temp_allocator)
		ln := 0
		for ln < len(ol) && ln < len(b.lines) && ol[ln] == string(b.lines[ln][:]) do ln += 1
		ln = min(ln, len(b.lines) - 1)
		c := 0
		if ln < len(ol) {
			a, nl := ol[ln], b.lines[ln][:]
			for c < len(a) && c < len(nl) && a[c] == nl[c] do c += 1
		}
		b.cur = clamp_pos(b, {ln, c})
	}
}

@(private = "file")
record :: proc(keys: []rune, enters_insert: bool) {
	v := &app.vim
	if v.replaying do return
	clear(&v.rec)
	append(&v.rec, ..keys)
	if enters_insert {
		v.recording = true
	} else {
		clear(&v.dot)
		append(&v.dot, ..keys)
	}
}

// ---- NORMAL mode -------------------------------------------------------------------------

@(private = "file")
OPS :: []string{"d", "c", "y", "<", ">", "="}

@(private = "file")
normal :: proc(b: ^Buffer, keys: []rune, now: f64) -> Vim_Parse {
	v := &app.vim
	i := 0
	reg: rune = 0
	if keys[0] == '"' {
		if len(keys) < 2 do return .More
		reg = keys[1]
		i = 2
	}
	count, has_count, j := read_count(keys, i)
	i = j
	if i >= len(keys) do return .More
	n := max(count, 1)
	c := keys[i]
	i += 1
	last := len(b.lines) - 1
	l := b.lines[b.cur.line][:]

	op := ""
	switch c {
	case 'd':
		op = "d"
	case 'c':
		op = "c"
	case 'y':
		op = "y"
	case '<':
		op = "<"
	case '>':
		op = ">"
	case '=':
		op = "="
	case 'g':
		if i >= len(keys) do return .More
		switch keys[i] {
		case '~':
			op = "g~"
		case 'u':
			op = "gu"
		case 'U':
			op = "gU"
		case 'q':
			op = "gq"
		}
		if op != "" do i += 1
	}
	if op != "" do return operator(b, keys, i, op, count, has_count, reg, now)

	switch c {
	case K_ESC, ctrl_key('c'):
		return .Done
	case 'i', 'a', 'I', 'A':
		switch c {
		case 'a':
			b.cur.col = next_col(l, b.cur.col)
		case 'I':
			b.cur.col = leading_spaces(l)
		case 'A':
			b.cur.col = len(l)
		}
		start_insert(b, c, n, true, now)
		record(keys, true)
		return .Done
	case 'o', 'O':
		push_undo(b, now, true)
		open_line(b, c == 'O', now)
		start_insert(b, c, n, false, now)
		record(keys, true)
		return .Done
	case 'v':
		v.mode = .Visual
		v.vstart = b.cur
		return .Done
	case 'V':
		v.mode = .Visual_Line
		v.vstart = b.cur
		return .Done
	case 'x', K_DEL:
		if len(l) == 0 do return .Bad
		e := b.cur.col
		for _ in 0 ..< n do e = next_col(l, e)
		apply_op(b, "d", b.cur, {b.cur.line, e}, false, reg, now)
		record(keys, false)
		return .Done
	case 'X':
		if b.cur.col == 0 do return .Bad
		s := b.cur.col
		for _ in 0 ..< n do s = prev_col(l, s)
		apply_op(b, "d", {b.cur.line, s}, b.cur, false, reg, now)
		record(keys, false)
		return .Done
	case 's':
		e := b.cur.col
		for _ in 0 ..< n do e = next_col(l, e)
		apply_op(b, "c", b.cur, {b.cur.line, e}, false, reg, now)
		record(keys, true)
		return .Done
	case 'S':
		apply_op(b, "c", {b.cur.line, 0}, {min(b.cur.line + n - 1, last), 0}, true, reg, now)
		record(keys, true)
		return .Done
	case 'D', 'C':
		ln := min(b.cur.line + n - 1, last)
		apply_op(b, c == 'D' ? "d" : "c", b.cur, {ln, len(b.lines[ln])}, false, reg, now)
		record(keys, c == 'C')
		return .Done
	case 'Y':
		apply_op(b, "y", {b.cur.line, 0}, {min(b.cur.line + n - 1, last), 0}, true, reg, now)
		return .Done
	case 'r':
		if i >= len(keys) do return .More
		ch := keys[i]
		if ch == K_ESC do return .Done
		e := b.cur.col
		for _ in 0 ..< n {
			if e >= len(l) do return .Bad
			e = next_col(l, e)
		}
		push_undo(b, now, true)
		delete_range(b, b.cur, {b.cur.line, e})
		start := b.cur
		if ch == K_CR {
			insert_text(b, "\n")
			b.cur = {start.line + 1, 0}
		} else {
			insert_text(b, strings.repeat(fmt.tprint(ch), n, context.temp_allocator))
			b.cur.col = prev_col(b.lines[b.cur.line][:], b.cur.col)
		}
		mark_changed(b, now)
		record(keys, false)
		return .Done
	case '~':
		if len(l) == 0 do return .Bad
		e := b.cur.col
		for _ in 0 ..< n do e = next_col(l, e)
		apply_op(b, "g~", b.cur, {b.cur.line, e}, false, reg, now)
		b.cur.col = min(e, last_col(b.lines[b.cur.line][:]))
		record(keys, false)
		return .Done
	case 'J':
		if !join_lines(b, b.cur.line, n, now) do return .Bad
		record(keys, false)
		return .Done
	case 'p', 'P':
		if !put(b, reg, c == 'P', n, now) do return .Bad
		record(keys, false)
		return .Done
	case 'u':
		undo(b, false, n, now)
		return .Done
	case ctrl_key('r'):
		undo(b, true, n, now)
		return .Done
	case '.':
		if len(v.dot) == 0 do return .Done
		ks := make([dynamic]rune, context.temp_allocator)
		dot := v.dot[:]
		if has_count {
			// replace the recorded count by the new one
			k := 0
			if len(dot) >= 2 && dot[0] == '"' {
				append(&ks, dot[0], dot[1])
				k = 2
			}
			_, _, k2 := read_count(dot, k)
			for d in fmt.tprint(count) do append(&ks, d)
			append(&ks, ..dot[k2:])
		} else {
			append(&ks, ..dot)
		}
		clear(&v.pending)
		v.replaying = true
		for k in ks do vim_feed(b, k, now)
		v.replaying = false
		return .Done
	case ':':
		open_cmdline(':')
		if has_count do append(&v.cmd, ..transmute([]u8)fmt.tprintf(".,.+%d", n - 1))
		return .Done
	case '/', '?':
		open_cmdline(c)
		return .Done
	case 'z':
		if i >= len(keys) do return .More
		switch keys[i] {
		case 'z', '.':
			center_cursor(b)
		case 't', K_CR:
			b.scroll_line = f32(b.cur.line)
		case 'b', '-':
			b.scroll_line = max(0, f32(b.cur.line - visible_lines() + 1))
		case:
			return .Bad
		}
		return .Done
	case 'Z':
		if i >= len(keys) do return .More
		switch keys[i] {
		case 'Z':
			vim_ex(b, "x", now)
		case 'Q':
			vim_ex(b, "q!", now)
		case:
			return .Bad
		}
		return .Done
	case ctrl_key('d'), ctrl_key('u'), K_PGDN, K_PGUP:
		h := max(1, visible_lines() / 2)
		if c == K_PGDN || c == K_PGUP do h = visible_lines()
		if has_count do h = count
		dir := (c == ctrl_key('d') || c == K_PGDN) ? 1 : -1
		ln := clamp(b.cur.line + dir * h, 0, last)
		b.scroll_line = clamp(b.scroll_line + f32(dir * h), 0, f32(last))
		b.cur = {ln, first_nb(b, ln)}
		return .Done
	case ctrl_key('e'):
		b.scroll_line = min(f32(last), b.scroll_line + f32(n))
		if f32(b.cur.line) < b.scroll_line do b.cur = {int(b.scroll_line), first_nb(b, int(b.scroll_line))}
		return .Done
	case ctrl_key('y'):
		b.scroll_line = max(0, b.scroll_line - f32(n))
		return .Done
	case 'K':
		request_hover(b)
		return .Done
	case 'g':
		if i >= len(keys) do return .More
		switch keys[i] {
		case 'd', 'D':
			if !app.lsp.ready do vim_msg("LSP is not ready")
			request_definition(b)
			return .Done
		case 'a':
			request_code_actions(b)
			return .Done
		case 'J':
			return .Bad
		case 'v':
			v.mode = .Visual_Line
			v.vstart = {v.vis_lo, 0}
			b.cur = clamp_pos(b, {v.vis_hi, 0})
			return .Done
		}
	}

	// a plain motion
	m, st := vim_motion(b, keys, i - 1, count, has_count)
	if st != .Done do return st
	vim_move(b, m)
	return .Done
}

@(private = "file")
operator :: proc(b: ^Buffer, keys: []rune, i: int, op: string, count1: int, has1: bool, reg: rune, now: f64) -> Vim_Parse {
	count2, has2, j := read_count(keys, i)
	if j >= len(keys) do return .More
	total := max(count1, 1) * max(count2, 1)
	has := has1 || has2
	k := keys[j]
	lastc := rune(op[len(op) - 1])
	last := len(b.lines) - 1
	changes := op != "y"
	enters := op == "c"

	// doubled: dd cc yy >> << == g~~ guu gUU gqq (also g~g~ ...)
	if k == lastc || (len(op) == 2 && k == 'g') {
		if len(op) == 2 && k == 'g' {
			if j + 1 >= len(keys) do return .More
			if keys[j + 1] != lastc do return .Bad
		}
		hi := min(b.cur.line + total - 1, last)
		apply_op(b, op, {b.cur.line, 0}, {hi, 0}, true, reg, now)
		if changes do record(keys, enters)
		return .Done
	}
	if k == 'i' || k == 'a' {
		if j + 1 >= len(keys) do return .More
		lo, hi, lw, ok := vim_textobj(b, k, keys[j + 1], total)
		if !ok do return .Bad
		apply_op(b, op, lo, hi, lw, reg, now)
		if changes do record(keys, enters)
		return .Done
	}
	// cw / cW on a non-blank behave like ce / cE
	if op == "c" && (k == 'w' || k == 'W') {
		l := b.lines[b.cur.line][:]
		if b.cur.col < len(l) && l[b.cur.col] != ' ' {
			big := k == 'W'
			p := b.cur
			// on the last char of a word only that char is the first "word"
			nq := p
			if fwd(b, &nq) && nq.line == p.line && cls(ch_at(b, nq), big) == cls(ch_at(b, p), big) do p = motion_e(b, p, big, 1)
			if total > 1 do p = motion_e(b, p, big, total - 1)
			apply_op(b, op, b.cur, incl_end(b, p), false, reg, now)
			record(keys, true)
			return .Done
		}
	}
	m, st := vim_motion(b, keys, j, total, has)
	if st != .Done do return st
	lo, hi := b.cur, m.pos
	if pos_less(hi, lo) do lo, hi = hi, lo
	if m.linewise {
		apply_op(b, op, lo, hi, true, reg, now)
	} else {
		if m.inclusive {
			hi = incl_end(b, hi)
		} else if (k == 'w' || k == 'W') && hi.line > lo.line && hi.col <= leading_spaces(b.lines[hi.line][:]) {
			// an exclusive motion ending at the start of a later line stops at the previous line end
			hi = {hi.line - 1, len(b.lines[hi.line - 1])}
			if hi.line < lo.line || pos_less(hi, lo) do hi = lo
		}
		apply_op(b, op, lo, hi, false, reg, now)
	}
	if changes do record(keys, enters)
	return .Done
}

// ---- VISUAL mode -------------------------------------------------------------------------------

// Visual selection as [lo, hi) plus whether it is linewise.
vim_visual_range :: proc(b: ^Buffer) -> (lo, hi: Pos, linewise: bool) {
	v := &app.vim
	a, c := clamp_pos(b, v.vstart), b.cur
	if pos_less(c, a) do a, c = c, a
	if v.mode == .Visual_Line do return {a.line, 0}, {c.line, len(b.lines[c.line])}, true
	l := b.lines[c.line][:]
	if c.col < len(l) do return a, {c.line, next_col(l, c.col)}, false
	if c.line + 1 < len(b.lines) do return a, {c.line + 1, 0}, false // selection includes the line break
	return a, {c.line, len(l)}, false
}

@(private = "file")
exit_visual :: proc(b: ^Buffer) {
	v := &app.vim
	v.vis_lo = min(v.vstart.line, b.cur.line)
	v.vis_hi = max(v.vstart.line, b.cur.line)
	v.mode = .Normal
}

@(private = "file")
visual :: proc(b: ^Buffer, keys: []rune, now: f64) -> Vim_Parse {
	v := &app.vim
	i := 0
	reg: rune = 0
	if keys[0] == '"' {
		if len(keys) < 2 do return .More
		reg = keys[1]
		i = 2
	}
	count, has_count, j := read_count(keys, i)
	i = j
	if i >= len(keys) do return .More
	n := max(count, 1)
	c := keys[i]
	i += 1
	lo, hi, lw := vim_visual_range(b)

	vop :: proc(b: ^Buffer, op: string, lo, hi: Pos, lw: bool, reg: rune, now: f64, times := 1) {
		exit_visual(b)
		apply_op(b, op, lo, hi, lw, reg, now, times)
	}
	switch c {
	case K_ESC, ctrl_key('c'):
		exit_visual(b)
	case 'v':
		if v.mode == .Visual do exit_visual(b)
		else do v.mode = .Visual
	case 'V':
		if v.mode == .Visual_Line do exit_visual(b)
		else do v.mode = .Visual_Line
	case 'o':
		v.vstart, b.cur = b.cur, v.vstart
	case 'd', 'x', K_DEL:
		vop(b, "d", lo, hi, lw, reg, now)
	case 'X', 'D':
		vop(b, "d", lo, hi, true, reg, now)
	case 'y':
		vop(b, "y", lo, hi, lw, reg, now)
	case 'Y':
		vop(b, "y", lo, hi, true, reg, now)
	case 'c', 's':
		vop(b, "c", lo, hi, lw, reg, now)
	case 'C', 'S', 'R':
		vop(b, "c", lo, hi, true, reg, now)
	case '>', '<':
		vop(b, c == '>' ? ">" : "<", lo, hi, true, reg, now, n)
	case '=':
		vop(b, "=", lo, hi, true, reg, now)
	case '~':
		vop(b, "g~", lo, hi, lw, reg, now)
	case 'u':
		vop(b, "gu", lo, hi, lw, reg, now)
	case 'U':
		vop(b, "gU", lo, hi, lw, reg, now)
	case 'J':
		exit_visual(b)
		join_lines(b, lo.line, max(2, hi.line - lo.line + 1), now)
	case 'p', 'P':
		r := vim_get_reg(reg)
		if r.text == "" do return .Bad
		text := strings.clone(r.text, context.temp_allocator)
		exit_visual(b)
		push_undo(b, now, true)
		if lw {
			delete_range(b, lo, hi)
			b.cur = {lo.line, 0}
			insert_text(b, r.linewise ? strings.trim_suffix(text, "\n") : text)
			b.cur = {lo.line, first_nb(b, lo.line)}
		} else {
			delete_range(b, lo, hi)
			b.cur = lo
			if r.linewise do text = strings.concatenate({"\n", text}, context.temp_allocator)
			insert_text(b, text)
			b.cur.col = prev_col(b.lines[b.cur.line][:], b.cur.col)
		}
		mark_changed(b, now)
	case 'r':
		if i >= len(keys) do return .More
		ch := keys[i]
		if ch == K_ESC || ch == K_CR do return .Done
		exit_visual(b)
		push_undo(b, now, true)
		for ln := hi.line; ln >= lo.line; ln -= 1 {
			l := b.lines[ln][:]
			s := ln == lo.line ? lo.col : 0
			e := ln == hi.line ? min(hi.col, len(l)) : len(l)
			if e <= s do continue
			cnt := utf8.rune_count(l[s:e])
			delete_range(b, {ln, s}, {ln, e})
			insert_text(b, strings.repeat(fmt.tprint(ch), cnt, context.temp_allocator))
		}
		b.cur = lo
		mark_changed(b, now)
	case ':':
		exit_visual(b)
		open_cmdline(':')
		append(&v.cmd, ..transmute([]u8)string("'<,'>"))
	case '/', '?':
		v.prev_mode = v.mode
		open_cmdline(c)
	case 'i', 'a':
		if i >= len(keys) do return .More
		olo, ohi, olw, ok := vim_textobj(b, c, keys[i], n)
		if !ok do return .Bad
		if olw {
			v.mode = .Visual_Line
		} else if ohi.col == 0 && ohi.line > olo.line {
			ohi = {ohi.line - 1, len(b.lines[ohi.line - 1])}
		}
		// extend an existing selection, otherwise select the object
		v.vstart = olo
		if pos_less(ohi, olo) || ohi == olo {
			b.cur = olo
		} else {
			b.cur = {ohi.line, prev_col(b.lines[ohi.line][:], ohi.col)}
		}
	case 'g':
		if i >= len(keys) do return .More
		switch keys[i] {
		case 'q':
			vop(b, "gq", lo, hi, true, reg, now)
		case '~':
			vop(b, "g~", lo, hi, lw, reg, now)
		case 'u':
			vop(b, "gu", lo, hi, lw, reg, now)
		case 'U':
			vop(b, "gU", lo, hi, lw, reg, now)
		case 'a':
			b.anchor, b.has_sel = lo, true
			saved := b.cur
			b.cur = hi
			request_code_actions(b)
			b.cur, b.has_sel = saved, false
		case:
			m, st := vim_motion(b, keys, i - 1, count, has_count)
			if st != .Done do return st
			vim_move(b, m)
		}
	case 'K':
		request_hover(b)
	case:
		m, st := vim_motion(b, keys, i - 1, count, has_count)
		if st != .Done do return st
		vim_move(b, m)
	}
	return .Done
}

// ---- INSERT mode ------------------------------------------------------------------------------------

@(private = "file")
insert_apply :: proc(b: ^Buffer, k: rune, now: f64) {
	l := b.lines[b.cur.line][:]
	switch k {
	case K_CR:
		insert_newline(b)
	case K_BS:
		backspace_pair(b)
	case K_DEL:
		delete_forward(b)
	case K_TAB:
		insert_tab(b)
	case K_LEFT:
		b.cur.col = prev_col(l, b.cur.col)
	case K_RIGHT:
		b.cur.col = next_col(l, b.cur.col)
	case K_UP, K_DOWN:
		nl := clamp(b.cur.line + (k == K_UP ? -1 : 1), 0, len(b.lines) - 1)
		b.cur = {nl, byte_col(b.lines[nl][:], b.want_col)}
		return
	case K_HOME:
		b.cur.col = 0
	case K_END:
		b.cur.col = len(l)
	case ctrl_key('w'):
		s := word_start(b, b.cur)
		if s == b.cur.col {
			for s > 0 && l[s - 1] == ' ' do s -= 1
			s = word_start(b, {b.cur.line, s})
		}
		if s == b.cur.col do backspace(b)
		else do delete_range(b, {b.cur.line, s}, b.cur)
	case ctrl_key('u'):
		ind := leading_spaces(l)
		delete_range(b, {b.cur.line, b.cur.col > ind ? ind : 0}, b.cur)
	case ctrl_key('v'):
		if rl.IsWindowReady() {
			if c := rl.GetClipboardText(); c != nil do insert_text(b, string(c))
		}
	case:
		if k < 0x20 || (k >= 0xE000 && k <= 0xE0FF) do return
		trigger := type_char(b, k)
		delete(app.hover_text)
		app.hover_text = ""
		if trigger do request_completion(b)
	}
	b.want_col = vis_col(b.lines[b.cur.line][:], b.cur.col)
	mark_changed(b, now)
	ensure_cursor_visible(b)
}

@(private = "file")
insert_key :: proc(b: ^Buffer, k: rune, now: f64) {
	v := &app.vim
	if k == K_ESC || k == ctrl_key('c') {
		if v.ins_count > 1 {
			ks := slice.clone(v.ins_keys[:], context.temp_allocator)
			for _ in 1 ..< v.ins_count {
				if v.ins_cmd == 'o' || v.ins_cmd == 'O' do open_line(b, v.ins_cmd == 'O', now)
				for kk in ks do insert_apply(b, kk, now)
			}
		}
		if v.recording {
			append(&v.rec, K_ESC)
			if !v.replaying {
				clear(&v.dot)
				append(&v.dot, ..v.rec[:])
			}
			v.recording = false
		}
		// drop auto-indent left on an otherwise empty line
		l := &b.lines[b.cur.line]
		if len(l) > 0 && leading_spaces(l[:]) == len(l) {
			clear(l)
			lex_invalidate(b, b.cur.line)
			mark_changed(b, now)
			b.cur.col = 0
		}
		v.mode = .Normal
		b.cur.col = prev_col(b.lines[b.cur.line][:], b.cur.col)
		b.want_col = vis_col(b.lines[b.cur.line][:], b.cur.col)
		app.pop.kind = .None
		return
	}
	if v.recording && !v.replaying do append(&v.rec, k)
	append(&v.ins_keys, k)
	insert_apply(b, k, now)
}

// ---- command line ---------------------------------------------------------------------------------

@(private = "file")
open_cmdline :: proc(kind: rune) {
	v := &app.vim
	if v.mode != .Visual && v.mode != .Visual_Line do v.prev_mode = .Normal
	v.mode = .Cmdline
	v.cmd_kind = kind
	clear(&v.cmd)
}

@(private = "file")
cmdline_key :: proc(b: ^Buffer, k: rune, now: f64) {
	v := &app.vim
	switch k {
	case K_ESC, ctrl_key('c'):
		v.mode = .Normal
		clear(&v.cmd)
	case K_CR:
		text := strings.clone(string(v.cmd[:]), context.temp_allocator)
		kind := v.cmd_kind
		back_to := v.prev_mode
		v.mode = .Normal
		clear(&v.cmd)
		if kind == ':' {
			vim_ex(b, text, now)
		} else {
			pat := text != "" ? text : v.search
			if pat == "" do return
			vim_set_search(pat, kind == '?', false)
			pos, ok := vim_find(b, pat, b.cur, kind == '?', false)
			if back_to == .Visual || back_to == .Visual_Line do v.mode = back_to
			if ok {
				b.cur = pos
				b.want_col = vis_col(b.lines[pos.line][:], pos.col)
				center_if_offscreen(b)
				vim_msg(fmt.tprintf("%r%s", kind, pat))
			} else {
				vim_msg(fmt.tprintf("E486: Pattern not found: %s", pat))
			}
		}
	case K_BS:
		if len(v.cmd) == 0 {
			v.mode = .Normal
		} else {
			c := len(v.cmd) - 1
			for c > 0 && (v.cmd[c] & 0xC0) == 0x80 do c -= 1
			resize(&v.cmd, c)
		}
	case ctrl_key('u'):
		clear(&v.cmd)
	case:
		if k < 0x20 || (k >= 0xE000 && k <= 0xE0FF) do return
		buf, n := utf8.encode_rune(k)
		append(&v.cmd, ..buf[:n])
	}
}

// Parses a line address: N, ., $, with optional +N / -N.
@(private = "file")
parse_addr :: proc(b: ^Buffer, s: string) -> (line: int, rest: string, ok: bool) {
	s := s
	base := -1
	if len(s) > 0 && s[0] == '.' {
		base = b.cur.line
		s = s[1:]
	} else if len(s) > 0 && s[0] == '$' {
		base = len(b.lines) - 1
		s = s[1:]
	} else if len(s) > 0 && s[0] >= '0' && s[0] <= '9' {
		k := 0
		for k < len(s) && s[k] >= '0' && s[k] <= '9' do k += 1
		base = strconv_atoi(s[:k]) - 1
		s = s[k:]
	} else if len(s) > 0 && (s[0] == '+' || s[0] == '-') {
		base = b.cur.line
	}
	if base == -1 && !(len(s) > 0) do return 0, s, false
	if base < -1 do base = 0
	if base == -1 do return 0, s, false
	for len(s) > 0 && (s[0] == '+' || s[0] == '-') {
		sign := s[0] == '+' ? 1 : -1
		s = s[1:]
		k := 0
		for k < len(s) && s[k] >= '0' && s[k] <= '9' do k += 1
		d := k > 0 ? strconv_atoi(s[:k]) : 1
		base += sign * d
		s = s[k:]
	}
	return clamp(base, 0, len(b.lines) - 1), s, true
}

vim_write :: proc(b: ^Buffer) -> bool {
	if !buffer_save(b) {
		vim_msg(fmt.tprintf("E212: Can't open file for writing: %s", b.path))
		return false
	}
	if b.opened do lsp_notify(&app.lsp, "textDocument/didSave", fmt.tprintf(`{{"textDocument":{{"uri":%s}}}}`, jstr(b.uri)))
	hr_on_save(is_code_file(b.path))
	vim_msg(fmt.tprintf("\"%s\" %dL written", b.name, len(b.lines)))
	return true
}

@(private = "file")
quit :: proc(b: ^Buffer, bang: bool) {
	for x, i in app.bufs {
		if x != b do continue
		if b.dirty && !bang {
			vim_msg("E37: No write since last change (add ! to override)")
			return
		}
		close_buffer(i)
		return
	}
}

@(private = "file")
edit_file :: proc(arg: string) {
	if arg == "" {
		vim_msg("E32: No file name")
		return
	}
	path := arg
	if strings.has_prefix(path, "~/") {
		home, _ := os.lookup_env("HOME", context.temp_allocator)
		path = strings.concatenate({home, path[1:]}, context.temp_allocator)
	} else if !strings.has_prefix(path, "/") {
		path = strings.concatenate({app.root, "/", path}, context.temp_allocator)
	}
	if os.exists(path) {
		open_file(path)
		return
	}
	// new file: an empty buffer that is written on :w
	nb := new(Buffer)
	nb.path = strings.clone(path)
	nb.uri = path_to_uri(path)
	nb.name = nb.path[strings.last_index_byte(nb.path, '/') + 1:]
	buffer_set_text(nb, "")
	nb.version = 1
	append(&app.bufs, nb)
	app.active = len(app.bufs) - 1
	if app.lsp.ready do lsp_did_open(nb)
	vim_msg(fmt.tprintf("\"%s\" [New]", nb.name))
}

// :[range]s/pat/rep/[flags] (plain text, '&' in rep = the match)
@(private = "file")
substitute :: proc(b: ^Buffer, arg: string, lo, hi: int, now: f64) {
	v := &app.vim
	if arg == "" {
		vim_msg("E35: No previous regular expression")
		return
	}
	delim := arg[0]
	parts := [3]strings.Builder{}
	for &p in parts do p = strings.builder_make(context.temp_allocator)
	pi := 0
	for k := 1; k < len(arg); k += 1 {
		ch := arg[k]
		if ch == '\\' && k + 1 < len(arg) {
			nx := arg[k + 1]
			if nx == delim {
				strings.write_byte(&parts[pi], nx)
			} else if nx == '&' && pi == 1 {
				strings.write_string(&parts[pi], "\\&")
			} else if nx == 't' {
				strings.write_byte(&parts[pi], ' ')
			} else {
				strings.write_byte(&parts[pi], ch)
				strings.write_byte(&parts[pi], nx)
			}
			k += 1
			continue
		}
		if ch == delim && pi < 2 {
			pi += 1
			continue
		}
		strings.write_byte(&parts[pi], ch)
	}
	pat := strings.to_string(parts[0])
	rep := strings.to_string(parts[1])
	flags := strings.to_string(parts[2])
	if pat == "" do pat = v.search
	if pat == "" {
		vim_msg("E35: No previous regular expression")
		return
	}
	global := strings.contains_rune(flags, 'g')
	icase := strings.contains_rune(flags, 'i')
	vim_set_search(pat, false, false)
	total, nlines, last_ln := 0, 0, -1
	pushed := false
	for ln in lo ..= hi {
		l := string(b.lines[ln][:])
		hay := icase ? strings.to_lower(l, context.temp_allocator) : l
		needle := icase ? strings.to_lower(pat, context.temp_allocator) : pat
		sb := strings.builder_make(context.temp_allocator)
		start, n := 0, 0
		for start <= len(l) {
			i := strings.index(hay[start:], needle)
			if i < 0 do break
			at := start + i
			strings.write_string(&sb, l[start:at])
			// expand '&' (whole match) and '\&' (literal '&')
			for k := 0; k < len(rep); k += 1 {
				if rep[k] == '\\' && k + 1 < len(rep) && rep[k + 1] == '&' {
					strings.write_byte(&sb, '&')
					k += 1
				} else if rep[k] == '&' {
					strings.write_string(&sb, l[at:at + len(pat)])
				} else {
					strings.write_byte(&sb, rep[k])
				}
			}
			start = at + len(pat)
			n += 1
			if !global do break
		}
		if n == 0 do continue
		strings.write_string(&sb, l[start:])
		if !pushed {
			push_undo(b, now, true)
			pushed = true
		}
		nl := strings.to_string(sb)
		line := &b.lines[ln]
		clear(line)
		append(line, ..transmute([]u8)nl)
		lex_invalidate(b, ln)
		total += n
		nlines += 1
		last_ln = ln
	}
	if total == 0 {
		vim_msg(fmt.tprintf("E486: Pattern not found: %s", pat))
		return
	}
	b.cur = {last_ln, first_nb(b, last_ln)}
	b.anchor = b.cur
	mark_changed(b, now)
	vim_msg(fmt.tprintf("Substitutions: %d, lines: %d", total, nlines))
}

// Executes an ex command line (without the leading ':').
vim_ex :: proc(b: ^Buffer, cmdline: string, now: f64) {
	v := &app.vim
	s := strings.trim_space(cmdline)
	for len(s) > 0 && s[0] == ':' do s = s[1:]
	last := len(b.lines) - 1
	lo, hi := b.cur.line, b.cur.line
	has_range := false
	if strings.has_prefix(s, "%") {
		lo, hi, has_range = 0, last, true
		s = s[1:]
	} else if strings.has_prefix(s, "'<,'>") {
		lo, hi, has_range = clamp(v.vis_lo, 0, last), clamp(v.vis_hi, 0, last), true
		s = s[5:]
	} else if a, rest, ok := parse_addr(b, s); ok {
		lo, hi, has_range = a, a, true
		s = rest
		if strings.has_prefix(s, ",") {
			if a2, rest2, ok2 := parse_addr(b, s[1:]); ok2 {
				hi = a2
				s = rest2
			}
		}
		if hi < lo do lo, hi = hi, lo
	}
	s = strings.trim_left_space(s)
	if s == "" {
		if has_range {
			b.cur = {hi, first_nb(b, hi)}
			center_if_offscreen(b)
		}
		return
	}
	k := 0
	for k < len(s) && ((s[k] >= 'a' && s[k] <= 'z') || (s[k] >= 'A' && s[k] <= 'Z')) do k += 1
	name := s[:k]
	rest := s[k:]
	bang := false
	if strings.has_prefix(rest, "!") {
		bang = true
		rest = rest[1:]
	}
	arg := strings.trim_space(rest)
	if name == "" && len(s) > 0 && s[0] == '&' do name = "&"
	switch name {
	case "w", "write":
		vim_write(b)
	case "wa", "wall":
		hr_on_save(save_all())
		vim_msg("All files written")
	case "q", "quit", "clo", "close":
		quit(b, bang)
	case "wq", "x", "xit", "exit":
		if name == "wq" || b.dirty {
			if !vim_write(b) do return
		}
		quit(b, bang)
	case "qa", "qall", "quita", "quitall":
		if !bang {
			for x in app.bufs do if x.dirty {
				vim_msg(fmt.tprintf("E37: No write since last change for \"%s\" (:qa! overrides)", x.name))
				return
			}
		}
		for len(app.bufs) > 0 do close_buffer(len(app.bufs) - 1)
	case "e", "edit":
		edit_file(arg)
	case "s", "substitute":
		substitute(b, rest, lo, hi, now)
	case "noh", "nohl", "nohlsearch":
		v.hl = false
	case "d", "delete", "y", "yank":
		apply_op(b, name[0] == 'd' ? "d" : "y", {lo, 0}, {hi, 0}, true, 0, now)
	case "theme", "colorscheme", "colo":
		if arg == "" {
			picker_open()
		} else if i := theme_find(arg); i >= 0 {
			theme_set(i)
		} else {
			vim_msg(fmt.tprintf("E185: Cannot find color scheme: %s", arg))
		}
	case "set", "se":
		for opt in strings.fields(arg, context.temp_allocator) {
			switch opt {
			case "vim":
				vim_set_enabled(true)
			case "novim":
				vim_set_enabled(false)
			case "hls", "hlsearch":
				v.hl = true
			case "nohls", "nohlsearch":
				v.hl = false
			case "clipboard", "clip":
				v.clipboard = true
				config_set("vim_clipboard", "1")
			case "noclipboard", "noclip":
				v.clipboard = false
				config_set("vim_clipboard", "0")
			case:
				vim_msg(fmt.tprintf("E518: Unknown option: %s", opt))
			}
		}
	case:
		vim_msg(fmt.tprintf("E492: Not an editor command: %s", s))
	}
}

// ---- dispatch ---------------------------------------------------------------------------------------

// Feeds one key to the engine.
vim_feed :: proc(b: ^Buffer, k: rune, now: f64) {
	v := &app.vim
	switch v.mode {
	case .Insert:
		insert_key(b, k, now)
	case .Cmdline:
		cmdline_key(b, k, now)
	case .Normal, .Visual, .Visual_Line:
		// code-action popup: j/k pick an entry
		if v.mode == .Normal && app.pop.kind == .Actions && len(v.pending) == 0 && len(app.pop.visible) > 0 {
			nv := len(app.pop.visible)
			if k == 'j' || k == ctrl_key('n') {
				app.pop.sel = (app.pop.sel + 1) % nv
				return
			}
			if k == 'k' || k == ctrl_key('p') {
				app.pop.sel = (app.pop.sel - 1 + nv) % nv
				return
			}
		}
		append(&v.pending, k)
		st := v.mode == .Normal ? normal(b, v.pending[:], now) : visual(b, v.pending[:], now)
		if st != .More do clear(&v.pending)
		if len(v.pending) > 32 do clear(&v.pending)
	}
	vim_fix_cursor(b)
}

vim_fix_cursor :: proc(b: ^Buffer) {
	if len(b.lines) == 0 do return
	b.cur = clamp_pos(b, b.cur)
	l := b.lines[b.cur.line][:]
	for b.cur.col > 0 && b.cur.col < len(l) && (l[b.cur.col] & 0xC0) == 0x80 do b.cur.col -= 1
	if app.vim.mode == .Normal && b.cur.col >= len(l) do b.cur.col = last_col(l)
	ensure_cursor_visible(b)
}

// Collects this frame's keys from raylib and feeds them to the engine.
vim_handle_input :: proc(b: ^Buffer, now: f64, ctrl, alt, esc_eaten: bool) {
	keys := make([dynamic]rune, context.temp_allocator)
	// Ctrl+/ comments the line or the visual selection, as in the IDE keymap
	if ctrl && rl.IsKeyPressed(.SLASH) {
		v := &app.vim
		if v.mode == .Visual || v.mode == .Visual_Line {
			saved := b.cur
			l0, l1 := min(v.vstart.line, b.cur.line), max(v.vstart.line, b.cur.line)
			b.anchor, b.cur, b.has_sel = {l0, 0}, {l1, 0}, true
			toggle_comment(b, now)
			b.cur, b.has_sel = clamp_pos(b, saved), false
			exit_visual(b)
		} else if v.mode != .Cmdline {
			toggle_comment(b, now)
		}
		drain_chars()
		return
	}
	if !ctrl {
		for r := get_char(); r != 0; r = get_char() do append(&keys, r)
	} else {
		drain_chars()
	}
	if ctrl && !alt {
		for kk in int(rl.KeyboardKey.A) ..= int(rl.KeyboardKey.Z) {
			key := rl.KeyboardKey(kk)
			// Ctrl+S / F / B / Q keep their IDE meaning
			if key == .S || key == .F || key == .B || key == .Q do continue
			if hit(key) do append(&keys, ctrl_key(rune(kk)))
		}
		if hit(.LEFT_BRACKET) do append(&keys, K_ESC)
	}
	specials := [?]struct {
		k: rl.KeyboardKey,
		r: rune,
	} {
		{.ENTER, K_CR},
		{.KP_ENTER, K_CR},
		{.BACKSPACE, K_BS},
		{.TAB, K_TAB},
		{.DELETE, K_DEL},
		{.UP, K_UP},
		{.DOWN, K_DOWN},
		{.LEFT, K_LEFT},
		{.RIGHT, K_RIGHT},
		{.HOME, K_HOME},
		{.END, K_END},
		{.PAGE_UP, K_PGUP},
		{.PAGE_DOWN, K_PGDN},
	}
	for s in specials {
		if hit(s.k) && !(alt && s.r == K_CR) do append(&keys, s.r)
	}
	if rl.IsKeyPressed(.ESCAPE) && !esc_eaten do append(&keys, K_ESC)
	for k in keys do vim_feed(b, k, now)
}

// Mouse selections become visual mode; a click leaves it.
vim_after_mouse :: proc(b: ^Buffer) {
	v := &app.vim
	if v.mode == .Cmdline {
		b.has_sel = false
		return
	}
	if (b.has_sel || app.selecting) && b.cur != b.anchor {
		if v.mode == .Insert do v.recording = false
		if v.mode != .Visual && v.mode != .Visual_Line do v.mode = .Visual
		v.vstart = b.anchor
		// a double-click word selection ends one past the word
		if !app.selecting && b.anchor.line == b.cur.line && b.cur.col > b.anchor.col {
			b.cur.col = prev_col(b.lines[b.cur.line][:], b.cur.col)
		}
	} else if app.selecting && b.cur == b.anchor && rl.IsMouseButtonPressed(.LEFT) && (v.mode == .Visual || v.mode == .Visual_Line) {
		exit_visual(b)
	}
	b.has_sel = false
	if v.mode == .Normal {
		l := b.lines[b.cur.line][:]
		if b.cur.col >= len(l) do b.cur.col = last_col(l)
	}
}

// Selection to draw: the vim visual range, else the regular selection.
editor_selection :: proc(b: ^Buffer) -> (has: bool, lo, hi: Pos, linewise: bool) {
	if app.vim.enabled && (app.vim.mode == .Visual || app.vim.mode == .Visual_Line) && b == cur_buf() {
		lo, hi, linewise = vim_visual_range(b)
		return true, lo, hi, linewise
	}
	if app.vim.enabled && app.vim.mode == .Cmdline && (app.vim.prev_mode == .Visual || app.vim.prev_mode == .Visual_Line) {
		return false, {}, {}, false
	}
	lo, hi = sel_range(b)
	return b.has_sel, lo, hi, false
}

vim_block_cursor :: proc() -> bool {
	return app.vim.enabled && app.vim.mode != .Insert
}

vim_search_hl :: proc() -> string {
	if !app.vim.enabled || !app.vim.hl do return ""
	return app.vim.search
}

// ---- headless self-test (STUDIO_VIMTEST=1) -----------------------------------------------------------

// "<Esc>" "<CR>" "<BS>" "<Tab>" "<Del>" "<C-x>" "<lt>" are special; everything else is literal.
vim_parse_keys :: proc(s: string) -> []rune {
	out := make([dynamic]rune, context.temp_allocator)
	rs := utf8.string_to_runes(s, context.temp_allocator)
	for i := 0; i < len(rs); i += 1 {
		if rs[i] == '<' {
			end := -1
			for j in i + 1 ..< min(len(rs), i + 8) do if rs[j] == '>' {
				end = j
				break
			}
			if end > 0 {
				name := utf8.runes_to_string(rs[i + 1:end], context.temp_allocator)
				k: rune = -1
				switch name {
				case "Esc":
					k = K_ESC
				case "CR":
					k = K_CR
				case "BS":
					k = K_BS
				case "Tab":
					k = K_TAB
				case "Del":
					k = K_DEL
				case "Up":
					k = K_UP
				case "Down":
					k = K_DOWN
				case "Left":
					k = K_LEFT
				case "Right":
					k = K_RIGHT
				case "lt":
					k = '<'
				case:
					if len(name) == 3 && name[:2] == "C-" do k = ctrl_key(rune(name[2]))
				}
				if k != -1 {
					append(&out, k)
					i = end
					continue
				}
			}
		}
		append(&out, rs[i])
	}
	return out[:]
}

@(private = "file")
Vim_Case :: struct {
	name, before, keys, after: string,
}

// '|' marks the cursor in `before` (default 0:0) and, when present, in `after`.
@(private = "file")
VIM_CASES := [?]Vim_Case {
	{"x", "abc", "x", "|bc"},
	{"count x", "abcdef", "3x", "|def"},
	{"dw", "foo bar baz", "dw", "|bar baz"},
	{"d2w", "foo bar baz", "d2w", "|baz"},
	{"2dw", "foo bar baz", "2dw", "|baz"},
	{"dw last word", "foo |bar\nbaz", "dw", "foo| \nbaz"},
	{"de", "foo bar", "de", "| bar"},
	{"db from end", "foo bar", "$db", "foo |r"},
	{"cw", "foo bar", "cwxyz<Esc>", "xy|z bar"},
	{"ciw", "val |name = 1", "ciwtitle<Esc>", "val titl|e = 1"},
	{"diw", "one tw|o three", "diw", "one | three"},
	{"daw", "one tw|o three", "daw", "one |three"},
	{"di(", "f(a, |b)", "di(", "f(|)"},
	{"ca(", "x = f(|a) + 1", "ca(0<Esc>", "x = f|0 + 1"},
	{"ci\"", "s = \"he|llo\"", "ci\"bye<Esc>", "s = \"by|e\""},
	{"da\"", "a \"q|q\" b", "da\"", "a |b"},
	{"di{ multiline", "if (x) {\n    |a()\n    b()\n}", "di{", "if (x) {\n|}"},
	{"di[", "arr[1|23]", "di[", "arr[|]"},
	{"dip", "a\n|b\n\nc", "dip", "|\nc"},
	{"dd", "a\n|b\nc", "dd", "a\n|c"},
	{"3dd", "1\n2\n3\n4", "3dd", "|4"},
	{"d2j", "1\n2\n3\n4", "d2j", "|4"},
	{"dk", "1\n2\n|3\n4", "dk", "1\n|4"},
	{"dG", "1\n|2\n3", "dG", "|1"},
	{"dgg", "1\n2\n|3\n4", "dgg", "|4"},
	{"yyp", "a\nb", "yyp", "a\n|a\nb"},
	{"2yy P", "1\n2\n3", "2yyGP", "1\n2\n|1\n2\n3"},
	{"yiw P", "foo bar", "yiwwP", "foo fo|obar"},
	{"xp swap", "ab", "xp", "b|a"},
	{"D", "hello |world", "D", "hello| "},
	{"C", "hello |world", "Cthere<Esc>", "hello ther|e"},
	{"s", "abc", "sX<Esc>", "|Xbc"},
	{"S keeps indent", "    foo\nbar", "Sx<Esc>", "    |x\nbar"},
	{"cc", "    foo\nbar", "ccy<Esc>", "    |y\nbar"},
	{"r", "abc", "rx", "|xbc"},
	{"3r", "abcd", "3rx", "xx|xd"},
	{"~", "abc", "~~", "AB|c"},
	{"g~w", "abc def", "g~w", "|ABC def"},
	{"gUiw", "abc def", "wgUiw", "abc |DEF"},
	{"J", "a\n   b", "J", "a| b"},
	{"3J", "a\nb\nc\nd", "3J", "a b| c\nd"},
	{">>", "a\nb", ">>", "    |a\nb"},
	{"<<", "        a", "<<", "    |a"},
	{"3>>", "a\nb\nc\nd", "3>>", "    |a\n    b\n    c\nd"},
	{"o", "a\nc", "ob<Esc>", "a\n|b\nc"},
	{"O", "    a", "Ob<Esc>", "    |b\n    a"},
	{"o indent after {", "fun f() {\n}", "ox<Esc>", "fun f() {\n    |x\n}"},
	{"I A", "  mid", "Ia<Esc>Az<Esc>", "  amid|z"},
	{"a", "ac", "ab<Esc>", "a|bc"},
	{"insert BS", "", "iab<BS>c<Esc>", "a|c"},
	{"3ihi", "", "3ihi<Esc>", "hihih|i"},
	{"3o", "a", "3ox<Esc>", "a\nx\nx\n|x"},
	{"u", "abc", "xu", "abc"},
	{"u insert", "abc", "Ahello<Esc>u", "abc"},
	{"C-r", "abc", "xu<C-r>", "|bc"},
	{"u twice", "abcd", "xxuu", "abcd"},
	{". dw", "a b c d", "dw.", "|c d"},
	{". A;", "a\nb\nc", "A;<Esc>j.", "a;\nb|;\nc"},
	{". ciw", "foo bar baz", "ciwX<Esc>w.", "X |X baz"},
	{". count", "abcdefgh", "x3.", "|efgh"},
	{". dd", "1\n2\n3\n4", "dd.", "|3\n4"},
	{"5l", "abcdefgh", "5l", "abcde|fgh"},
	{"w b e", "foo bar.baz qux", "wwwwe", "foo bar.baz qu|x"},
	{"b", "foo bar.baz qux", "$bbx", "foo bar.|az qux"},
	{"W", "a.b c.d", "W", "a.b |c.d"},
	{"$ 0 ^", "  ab cd", "$x0x^x", " |b c"},
	{"G gg", "1\n2\n3", "Gx", "1\n2\n|"},
	{"3G", "1\n2\n3\n4", "3Gx", "1\n2\n|\n4"},
	{"2gg", "1\n2\n3", "2ggdd", "1\n|3"},
	{"f", "a,b,c,d", "2f,x", "a,b|c,d"},
	{"dt", "a,b,c,d", "dt,", "|,b,c,d"},
	{"df ;", "a,b,c,d", "f,;x", "a,b|c,d"},
	{"F ;", "a,b,c,d", "$F,;x", "a,b|c,d"},
	{"f ; ,", "a,b,c,d", "f,;,x", "a|b,c,d"},
	{"t ;", "a,b,c,d", "t,;x", "a,|,c,d"},
	{"%", "(a (b) c)", "%x", "(a (b) |c"},
	{"% back", "x(a (b) c)", "$%x", "x|a (b) c)"},
	{"} {", "a\nb\n\nc\n\nd", "}}x{x", "a\nb\n|\nc\n\nd"},
	{"j k", "abc\nd\nefg", "llj jk", "abc\nd\nefg"},
	{"j keeps col", "abcd\nx\nabcd", "lllj", "abcd\n|x\nabcd"},
	{"jj col restore", "abcd\nx\nabcd", "llljjx", "abcd\nx\nab|c"},
	{"v d", "hello world", "vlld", "|lo world"},
	{"v e y P", "foo bar", "veyP", "fo|ofoo bar"},
	{"V d", "1\n2\n3", "Vjd", "|3"},
	{"V >", "a\nb", "Vj>", "    |a\n    b"},
	{"V 2<", "        a\n        b", "Vj2<", "|a\nb"},
	{"v ~", "abc", "vl~", "|ABc"},
	{"v U", "abc def", "veU", "|ABC def"},
	{"v o", "abcdef", "lllvlohd", "ab|f"},
	{"v c", "abc", "vlcX<Esc>", "|Xc"},
	{"viw d", "foo bar", "wviwd", "foo| "},
	{"vi( y p", "f(abc) ", "fbvi(y$p", "f(abc) ab|c"},
	{"v p", "foo bar", "yiwwviwp", "foo fo|o"},
	{"v J", "a\nb\nc", "VjjJ", "a b| c"},
	{"v r", "abcd", "lvlrx", "a|xxd"},
	{"V y p", "1\n2", "Vyjp", "1\n2\n|1"},
	{":%s", "a a\na", ":%s/a/b/g<CR>", "b b\nb"},
	{":s", "a a\na", ":s/a/b/<CR>", "b a\na"},
	{":s &", "foo", ":s/o/[&]/g<CR>", "f[o][o]"},
	{":'<,'>s", "a\na\na", "Vj:s/a/x/<CR>", "x\nx\na"},
	{":1,2s", "a\na\na", ":2,3s/a/y/<CR>", "a\ny\ny"},
	{":N", "1\n2\n3", ":3<CR>x", "1\n2\n|"},
	{":d", "1\n2\n3", ":2d<CR>", "1\n|3"},
	{"/ search", "foo bar foo", "/foo<CR>x", "foo bar |oo"},
	{"? search", "foo bar foo", "$?bar<CR>x", "foo |ar foo"},
	{"n N", "ab ab ab ab", "/ab<CR>nnNx", "ab ab |b ab"},
	{"*", "x y x", "*x", "x y| "},
	{"#", "x y x", "$#x", "| y x"},
	{"dn", "foo bar foo", "/foo<CR>ggdn", "|foo"},
	{"\"a register", "one two", "\"ayiww\"aP", "one on|etwo"},
	{"cw on space", "a  b", "lcwX<Esc>", "a|Xb"},
	{"c2w", "a b c", "c2wX<Esc>", "|X c"},
	{"x empty line", "\nab", "xjx", "\n|b"},
	{"p linewise count", "a", "yy2p", "a\n|a\na"},
	{"yw keeps", "foo bar", "wywP", "foo ba|rbar"},
	{"auto pair", "", "if(x<Esc>", "f(|x)"},
	{"esc in normal", "abc", "<Esc><Esc>lx", "a|c"},
}

@(private = "file")
unmark :: proc(s: string) -> (text: string, p: Pos, has: bool) {
	i := strings.index_byte(s, '|')
	if i < 0 do return s, {}, false
	before := s[:i]
	text = strings.concatenate({before, s[i + 1:]}, context.temp_allocator)
	p.line = strings.count(before, "\n")
	nl := strings.last_index_byte(before, '\n')
	p.col = len(before) - (nl + 1)
	return text, p, true
}

vim_selftest :: proc() -> bool {
	tmpdir, _ := os.lookup_env("TMPDIR", context.temp_allocator)
	if tmpdir == "" do tmpdir = "/tmp"
	tmp := fmt.tprintf("%s/kotlin-studio-vimtest-%d", tmpdir, os.get_pid())
	os.make_directory_all(tmp)
	os.set_env("STUDIO_CONFIG", fmt.tprintf("%s/config", tmp))
	app.root = strings.clone(tmp)
	app.active = -1

	b := new(Buffer)
	b.path = strings.clone(fmt.tprintf("%s/Test.kt", tmp))
	b.uri = path_to_uri(b.path)
	b.name = "Test.kt"
	buffer_set_text(b, "")

	reset :: proc(b: ^Buffer, text: string, p: Pos) {
		v := &app.vim
		v.enabled = true
		v.clipboard = false
		v.mode = .Normal
		clear(&v.pending)
		clear(&v.dot)
		v.recording = false
		v.find_kind = 0
		delete(v.search)
		v.search = ""
		for _, r in v.regs do delete(r.text)
		clear(&v.regs)
		buffer_set_text(b, text)
		b.cur = clamp_pos(b, p)
		b.want_col = vis_col(b.lines[b.cur.line][:], b.cur.col)
		b.scroll_line = 0
		for s in b.undo do delete(s)
		for s in b.redo do delete(s)
		clear(&b.undo)
		clear(&b.redo)
		b.dirty = false
		clear(&app.bufs)
		append(&app.bufs, b)
		app.active = 0
	}

	pass, fail := 0, 0
	for c, idx in VIM_CASES {
		text, p, _ := unmark(c.before)
		reset(b, text, p)
		now := f64(idx)
		for k in vim_parse_keys(c.keys) do vim_feed(b, k, now)
		want, wp, check_pos := unmark(c.after)
		got := buffer_text(b, context.temp_allocator)
		ok := got == want && (!check_pos || wp == b.cur) && app.vim.mode == .Normal
		if ok {
			pass += 1
			fmt.printfln("PASS  %-18s %q", c.name, c.keys)
		} else {
			fail += 1
			fmt.printfln("FAIL  %-18s %q\n        want %q @%v\n        got  %q @%v mode=%v", c.name, c.keys, want, wp, got, b.cur, app.vim.mode)
		}
		free_all(context.temp_allocator)
	}

	// --- cases that check app state rather than text ---
	check :: proc(name: string, ok: bool, pass, fail: ^int) {
		if ok do pass^ += 1
		else do fail^ += 1
		fmt.printfln("%s  %s", ok ? "PASS" : "FAIL", name)
	}
	feed :: proc(b: ^Buffer, keys: string) {
		for k in vim_parse_keys(keys) do vim_feed(b, k, 1000)
	}
	reset(b, "abc", {})
	feed(b, "i")
	check("i -> INSERT mode", app.vim.mode == .Insert, &pass, &fail)
	feed(b, "<Esc>v")
	check("v -> VISUAL mode", app.vim.mode == .Visual, &pass, &fail)
	feed(b, "V")
	check("V -> VISUAL LINE mode", app.vim.mode == .Visual_Line, &pass, &fail)
	feed(b, "<Esc>")
	check("Esc -> NORMAL mode", app.vim.mode == .Normal, &pass, &fail)
	feed(b, "d")
	check("pending operator shown", len(app.vim.pending) == 1, &pass, &fail)
	feed(b, "<Esc>")
	check("Esc cancels pending", len(app.vim.pending) == 0 && buffer_text(b, context.temp_allocator) == "abc", &pass, &fail)

	reset(b, "abc", {})
	feed(b, "x:q<CR>")
	check(":q refuses a modified buffer", len(app.bufs) == 1, &pass, &fail)
	feed(b, ":q!<CR>")
	check(":q! closes the tab", len(app.bufs) == 0, &pass, &fail)

	reset(b, "hello", {})
	feed(b, "x:wq<CR>")
	data, rerr := os.read_entire_file_from_path(b.path, context.temp_allocator)
	check(":wq writes and closes", rerr == nil && string(data) == "ello" && len(app.bufs) == 0, &pass, &fail)

	reset(b, "a", {})
	feed(b, ":e Other.kt<CR>")
	check(":e opens a (new) file", len(app.bufs) == 2 && app.bufs[app.active].name == "Other.kt", &pass, &fail)

	reset(b, "a b a", {})
	feed(b, "*:noh<CR>")
	check(":noh clears highlight", !app.vim.hl && app.vim.search == "a", &pass, &fail)

	reset(b, "a", {})
	feed(b, ":set novim<CR>")
	check(":set novim disables + persists", !app.vim.enabled && config_get("vim") == "0", &pass, &fail)
	app.vim.enabled = true
	feed(b, ":set vim<CR>")
	check(":set vim persists", config_get("vim") == "1", &pass, &fail)

	reset(b, "x", {})
	feed(b, ":frob<CR>")
	check("unknown ex command reports", strings.has_prefix(app.vim.msg, "E492"), &pass, &fail)

	os.remove_all(tmp)
	fmt.printfln("\nvim self-test: %d passed, %d failed", pass, fail)
	return fail == 0
}
