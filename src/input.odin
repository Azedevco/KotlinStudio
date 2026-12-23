package studio

import "core:fmt"
import "core:strings"
import rl "libs:raylib"

// True while a modal overlay (the theme picker) owns the keyboard and mouse: widgets
// underneath see no key presses and a far-away mouse.
ui_modal: bool

hit :: proc(k: rl.KeyboardKey) -> bool {
	return !ui_modal && (rl.IsKeyPressed(k) || rl.IsKeyPressedRepeat(k))
}

key_pressed :: proc(k: rl.KeyboardKey) -> bool {
	return !ui_modal && rl.IsKeyPressed(k)
}

// Injected click for tests (STUDIO_CLICK): goes through the same hit-testing as a real one.
fake_mouse: rl.Vector2
fake_press: bool

mouse_pressed :: proc() -> bool {
	return fake_press || rl.IsMouseButtonPressed(.LEFT)
}

mouse :: proc() -> rl.Vector2 {
	if fake_press do return fake_mouse
	return ui_modal ? {-1e5, -1e5} : rl.GetMousePosition()
}

// Ctrl+Shift+T opens the theme picker (works on every screen).
theme_shortcut :: proc() -> bool {
	ctrl := rl.IsKeyDown(.LEFT_CONTROL) || rl.IsKeyDown(.RIGHT_CONTROL)
	shift := rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT)
	return ctrl && shift && rl.IsKeyPressed(.T)
}

handle_input :: proc(now: f64) {
	ctrl := rl.IsKeyDown(.LEFT_CONTROL) || rl.IsKeyDown(.RIGHT_CONTROL)
	shift := rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT)
	alt := rl.IsKeyDown(.LEFT_ALT) || rl.IsKeyDown(.RIGHT_ALT)
	b := cur_buf()

	// --- global shortcuts (Android Studio keymap) ---
	if ctrl && alt && rl.IsKeyPressed(.V) {
		vim_set_enabled(!app.vim.enabled)
		drain_chars()
		return
	}
	if ctrl && rl.IsKeyPressed(.F9) do do_build()
	if alt && shift && rl.IsKeyPressed(.F10) {
		runs_open(runs.btn.x, runs.btn.y + runs.btn.height + 4) // run-target chooser
		drain_chars()
		return
	}
	if shift && !ctrl && rl.IsKeyPressed(.F10) do do_run()
	if ctrl && alt && rl.IsKeyPressed(.F10) do hr_start(.Apply_Code) // Apply Code Changes
	if ctrl && !alt && !shift && rl.IsKeyPressed(.F10) do hr_start(.Apply_Restart) // Apply Changes and Restart Activity
	if alt && rl.IsKeyPressed(.SIX) do toggle_logcat()
	if alt && rl.IsKeyPressed(.SEVEN) do mirror_toggle()
	if ctrl && rl.IsKeyPressed(.S) {
		hr_on_save(save_all())
		set_status("Saved")
	}
	if ctrl && rl.IsKeyPressed(.TAB) && len(app.bufs) > 0 {
		app.active = (app.active + (shift ? len(app.bufs) - 1 : 1)) % len(app.bufs)
		app.pop.kind = .None
	}
	if ctrl && rl.IsKeyPressed(.F4) && b != nil {
		close_buffer(app.active)
		return
	}
	if mir.focus {
		mirror_keys(ctrl, shift, alt)
		return
	}
	if b != nil && b.binary {
		// binary placeholder: read-only, nothing to edit or search
		app.find_open = false
		app.pop.kind = .None
		drain_chars()
		return
	}
	if ctrl && rl.IsKeyPressed(.F) {
		app.find_open = true
		if b != nil && b.has_sel {
			clear(&app.find_query)
			append(&app.find_query, ..transmute([]u8)sel_text(b))
		}
	}
	if b == nil {
		drain_chars()
		return
	}

	// --- find bar captures typing ---
	esc_eaten := false // an Esc that closed a popup/bar must not also leave vim's insert mode
	if app.find_open {
		if rl.IsKeyPressed(.ESCAPE) {
			app.find_open = false
			esc_eaten = true
		}
		if hit(.ENTER) || hit(.F3) do find_next(b, shift)
		if hit(.BACKSPACE) && len(app.find_query) > 0 do pop(&app.find_query)
		for r := get_char(); r != 0; r = get_char() {
			s := fmt.tprint(r)
			append(&app.find_query, ..transmute([]u8)s)
		}
		if app.find_open do return
	}
	if hit(.F3) do find_next(b, shift)

	// --- popup navigation ---
	if app.pop.kind != .None {
		pop_filter(b)
	}
	if app.pop.kind != .None {
		n := len(app.pop.visible)
		if hit(.DOWN) {
			app.pop.sel = (app.pop.sel + 1) % n
			return
		}
		if hit(.UP) {
			app.pop.sel = (app.pop.sel - 1 + n) % n
			return
		}
		if hit(.PAGE_DOWN) do app.pop.sel = min(n - 1, app.pop.sel + 10)
		if hit(.PAGE_UP) do app.pop.sel = max(0, app.pop.sel - 10)
		if rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) || rl.IsKeyPressed(.TAB) {
			pop_accept(b, now)
			drain_chars()
			return
		}
		if rl.IsKeyPressed(.ESCAPE) {
			app.pop.kind = .None
			return
		}
	}
	// Esc closes popups first (vim mode: a hover popup swallows the Esc)
	if rl.IsKeyPressed(.ESCAPE) {
		if app.hover_text != "" do esc_eaten = true
		if !app.vim.enabled do b.has_sel = false
		delete(app.hover_text)
		app.hover_text = ""
	}

	// --- language features ---
	if ctrl && rl.IsKeyPressed(.SPACE) {
		request_completion(b)
		drain_chars()
		return
	}
	if alt && rl.IsKeyPressed(.ENTER) {
		request_code_actions(b)
		drain_chars()
		return
	}
	if (ctrl && rl.IsKeyPressed(.B)) || rl.IsKeyPressed(.F12) do request_definition(b)
	if ctrl && rl.IsKeyPressed(.Q) do request_hover(b)
	if ctrl && alt && rl.IsKeyPressed(.L) {
		format_document(b, now)
		drain_chars()
		return
	}

	if app.vim.enabled {
		vim_handle_input(b, now, ctrl, alt, esc_eaten)
		handle_mouse(b, now, ctrl)
		vim_after_mouse(b)
		return
	}

	// --- clipboard / undo ---
	if ctrl && rl.IsKeyPressed(.A) {
		b.anchor = {0, 0}
		b.cur = {len(b.lines) - 1, len(b.lines[len(b.lines) - 1])}
		b.has_sel = true
	}
	if ctrl && (rl.IsKeyPressed(.C) || rl.IsKeyPressed(.X)) {
		t := b.has_sel ? sel_text(b) : strings.concatenate({string(b.lines[b.cur.line][:]), "\n"}, context.temp_allocator)
		rl.SetClipboardText(strings.clone_to_cstring(t, context.temp_allocator))
		if rl.IsKeyPressed(.X) {
			push_undo(b, now, true)
			if b.has_sel {
				delete_selection(b)
			} else if len(b.lines) > 1 {
				delete(b.lines[b.cur.line])
				ordered_remove(&b.lines, b.cur.line)
				b.cur = clamp_pos(b, {b.cur.line, 0})
			} else {
				clear(&b.lines[0])
				b.cur = {0, 0}
			}
			mark_changed(b, now)
		}
	}
	if ctrl && hit(.V) {
		if c := rl.GetClipboardText(); c != nil {
			push_undo(b, now, true)
			insert_text(b, string(c))
			mark_changed(b, now)
			ensure_cursor_visible(b)
		}
	}
	if ctrl && hit(.Z) do undo_step(b, now, shift)
	if ctrl && hit(.D) {
		push_undo(b, now, true)
		if b.has_sel {
			t := strings.clone(sel_text(b), context.temp_allocator)
			_, hi := sel_range(b)
			b.has_sel = false
			b.cur = hi
			insert_text(b, t)
		} else {
			dup := make([dynamic]u8)
			append(&dup, ..b.lines[b.cur.line][:])
			inject_at(&b.lines, b.cur.line + 1, dup)
			b.cur.line += 1
		}
		mark_changed(b, now)
	}
	if ctrl && rl.IsKeyPressed(.SLASH) do toggle_comment(b, now)

	// --- navigation ---
	line := b.lines[b.cur.line][:]
	if hit(.LEFT) {
		if b.has_sel && !shift {
			lo, _ := sel_range(b)
			move_cursor(b, lo, false)
		} else if ctrl {
			c := b.cur.col
			for c > 0 && !is_word(line[c - 1]) do c -= 1
			for c > 0 && is_word(line[c - 1]) do c -= 1
			move_cursor(b, {b.cur.line, c}, shift)
		} else if b.cur.col > 0 {
			c := b.cur.col - 1
			for c > 0 && (line[c] & 0xC0) == 0x80 do c -= 1
			move_cursor(b, {b.cur.line, c}, shift)
		} else if b.cur.line > 0 {
			move_cursor(b, {b.cur.line - 1, len(b.lines[b.cur.line - 1])}, shift)
		}
		b.want_col = vis_col(b.lines[b.cur.line][:], b.cur.col)
	}
	if hit(.RIGHT) {
		if b.has_sel && !shift {
			_, hi := sel_range(b)
			move_cursor(b, hi, false)
		} else if ctrl {
			c := b.cur.col
			for c < len(line) && !is_word(line[c]) do c += 1
			for c < len(line) && is_word(line[c]) do c += 1
			move_cursor(b, {b.cur.line, c}, shift)
		} else if b.cur.col < len(line) {
			c := b.cur.col + 1
			for c < len(line) && (line[c] & 0xC0) == 0x80 do c += 1
			move_cursor(b, {b.cur.line, c}, shift)
		} else if b.cur.line + 1 < len(b.lines) {
			move_cursor(b, {b.cur.line + 1, 0}, shift)
		}
		b.want_col = vis_col(b.lines[b.cur.line][:], b.cur.col)
	}
	vertical :: proc(b: ^Buffer, dl: int, shift: bool) {
		nl := clamp(b.cur.line + dl, 0, len(b.lines) - 1)
		move_cursor(b, {nl, byte_col(b.lines[nl][:], b.want_col)}, shift)
	}
	if hit(.UP) do vertical(b, -1, shift)
	if hit(.DOWN) do vertical(b, 1, shift)
	if hit(.PAGE_UP) do vertical(b, -visible_lines(), shift)
	if hit(.PAGE_DOWN) do vertical(b, visible_lines(), shift)
	if hit(.HOME) {
		if ctrl {
			move_cursor(b, {0, 0}, shift)
		} else {
			ind := leading_spaces(line)
			move_cursor(b, {b.cur.line, b.cur.col == ind ? 0 : ind}, shift)
		}
		b.want_col = vis_col(b.lines[b.cur.line][:], b.cur.col)
	}
	if hit(.END) {
		if ctrl do move_cursor(b, {len(b.lines) - 1, len(b.lines[len(b.lines) - 1])}, shift)
		else do move_cursor(b, {b.cur.line, len(line)}, shift)
		b.want_col = vis_col(b.lines[b.cur.line][:], b.cur.col)
	}

	// --- editing ---
	if hit(.ENTER) || hit(.KP_ENTER) {
		push_undo(b, now, true)
		insert_newline(b)
		mark_changed(b, now)
		ensure_cursor_visible(b)
	}
	if hit(.BACKSPACE) {
		push_undo(b, now)
		if ctrl && !b.has_sel {
			s := word_start(b, b.cur)
			if s == b.cur.col do backspace(b)
			else do delete_range(b, {b.cur.line, s}, b.cur)
		} else {
			backspace_pair(b)
		}
		mark_changed(b, now)
		ensure_cursor_visible(b)
	}
	if hit(.DELETE) {
		push_undo(b, now)
		delete_forward(b)
		mark_changed(b, now)
	}
	if hit(.TAB) {
		push_undo(b, now, true)
		if shift {
			ind := leading_spaces(b.lines[b.cur.line][:])
			n := min(4, ind)
			if n > 0 {
				remove_range(&b.lines[b.cur.line], 0, n)
				b.cur.col = max(0, b.cur.col - n)
			}
		} else {
			insert_tab(b)
		}
		mark_changed(b, now)
	}

	typed := false
	trigger := false
	if !ctrl {
		for r := get_char(); r != 0; r = get_char() {
			push_undo(b, now)
			if type_char(b, r) do trigger = true
			typed = true
		}
	} else {
		drain_chars()
	}
	if typed {
		mark_changed(b, now)
		ensure_cursor_visible(b)
		delete(app.hover_text)
		app.hover_text = ""
		if trigger do request_completion(b)
	}

	handle_mouse(b, now, ctrl)
}

// Types one character with the IDE's auto-pairing; true if completion should pop up.
type_char :: proc(b: ^Buffer, r: rune) -> (trigger: bool) {
	l := b.lines[b.cur.line][:]
	next: u8 = b.cur.col < len(l) ? l[b.cur.col] : 0
	if (r == ')' || r == ']' || r == '}' || r == '"') && next == u8(r) && !b.has_sel {
		b.cur.col += 1
	} else if r == '(' || r == '[' || (r == '{') || (r == '"' && !is_word(next)) {
		close: rune = r == '(' ? ')' : r == '[' ? ']' : r == '{' ? '}' : '"'
		if b.has_sel {
			// wrap selection
			t := strings.clone(sel_text(b), context.temp_allocator)
			insert_text(b, fmt.tprintf("%r%s%r", r, t, close))
		} else {
			insert_text(b, fmt.tprintf("%r%r", r, close))
			b.cur.col -= 1
		}
	} else {
		insert_text(b, fmt.tprint(r))
	}
	if r == '.' || r == ':' || r == '@' do trigger = true
	if app.pop.kind == .None && is_word(u8(min(r, 0x7f))) && r < 0x80 {
		// auto-popup after 2 identifier characters, like Android Studio
		ws := word_start(b, b.cur)
		if b.cur.col - ws == 2 do trigger = true
	}
	return
}

// Backspace that also removes an auto-inserted closing pair: "(|)"
backspace_pair :: proc(b: ^Buffer) {
	l := b.lines[b.cur.line][:]
	c := b.cur.col
	if !b.has_sel && c > 0 && c < len(l) && is_pair(l[c - 1], l[c]) do delete_range(b, b.cur, {b.cur.line, c + 1})
	backspace(b)
}

insert_tab :: proc(b: ^Buffer) {
	n := 4 - vis_col(b.lines[b.cur.line][:], b.cur.col) % 4
	insert_text(b, strings.repeat(" ", n, context.temp_allocator))
}

// One undo (or redo) step; false when the stack is empty.
undo_step :: proc(b: ^Buffer, now: f64, redo: bool) -> bool {
	from, to := &b.undo, &b.redo
	if redo do from, to = &b.redo, &b.undo
	if len(from) == 0 do return false
	append(to, buffer_text(b))
	t := pop(from)
	cur := b.cur
	buffer_set_text(b, t)
	delete(t)
	b.cur = clamp_pos(b, cur)
	mark_changed(b, now)
	b.last_undo_at = 0
	ensure_cursor_visible(b)
	return true
}

request_definition :: proc(b: ^Buffer) {
	if app.lsp.ready do lsp_request(&app.lsp, "textDocument/definition", doc_pos_params(b, b.cur))
}

request_hover :: proc(b: ^Buffer) {
	if !app.lsp.ready do return
	app.hover_req = lsp_request(&app.lsp, "textDocument/hover", doc_pos_params(b, b.cur))
	app.hover_at = {app.text_left + f32(vis_col(b.lines[b.cur.line][:], b.cur.col)) * app.cw - b.scroll_x, app.editor_rect.y + (f32(b.cur.line) - b.scroll_line + 1) * app.lh}
}

// Whole-file formatting through the LSP (result arrives in handle_lsp).
format_document :: proc(b: ^Buffer, now: f64) -> bool {
	if !app.lsp.ready do return false
	sync_buffers(now + 1)
	lsp_request(&app.lsp, "textDocument/formatting", fmt.tprintf(`{{"textDocument":{{"uri":%s}},"options":{{"tabSize":4,"insertSpaces":true}}}}`, jstr(b.uri)))
	return true
}

is_pair :: proc(a, b: u8) -> bool {
	return (a == '(' && b == ')') || (a == '[' && b == ']') || (a == '{' && b == '}') || (a == '"' && b == '"')
}

// Characters peeked by the idle detector are kept here so typing is never lost.
char_stash: [dynamic]rune

get_char :: proc() -> rune {
	if len(char_stash) > 0 do return pop_front(&char_stash)
	return rl.GetCharPressed()
}

// Pulls pending characters into the stash; true if there were any.
stash_chars :: proc() -> bool {
	got := false
	for r := rl.GetCharPressed(); r != 0; r = rl.GetCharPressed() {
		append(&char_stash, r)
		got = true
	}
	return got
}

drain_chars :: proc() {
	for get_char() != 0 {}
}

handle_mouse :: proc(b: ^Buffer, now: f64, ctrl: bool) {
	m := rl.GetMousePosition()
	er := app.editor_rect
	in_editor := rl.CheckCollisionPointRec(m, er)
	wheel := rl.GetMouseWheelMove()
	if in_editor && wheel != 0 && app.pop.kind == .None {
		if rl.IsKeyDown(.LEFT_SHIFT) {
			b.scroll_x = max(0, b.scroll_x - wheel * app.cw * 6)
		} else {
			b.scroll_line = clamp(b.scroll_line - wheel * 3, 0, f32(len(b.lines) - 1))
		}
	}
	if in_editor {
		rl.SetMouseCursor(m.x > app.text_left ? .IBEAM : .DEFAULT)
		if rl.IsMouseButtonPressed(.LEFT) && m.x >= er.x {
			app.pop.kind = .None
			p := pos_from_mouse(b, m)
			if ctrl {
				b.cur = p
				b.has_sel = false
				if app.lsp.ready do lsp_request(&app.lsp, "textDocument/definition", doc_pos_params(b, p))
			} else if rl.IsKeyDown(.LEFT_SHIFT) {
				move_cursor(b, p, true)
			} else {
				// double-click selects word
				@(static) last_click: f64
				if now - last_click < 0.35 && p == b.cur {
					b.anchor = {p.line, word_start(b, p)}
					b.cur = {p.line, word_end(b, p)}
					b.has_sel = true
				} else {
					b.cur = p
					b.anchor = p
					b.has_sel = true
					app.selecting = true
				}
				last_click = now
			}
			b.want_col = vis_col(b.lines[b.cur.line][:], b.cur.col)
		}
	}
	if app.selecting {
		if rl.IsMouseButtonDown(.LEFT) {
			b.cur = pos_from_mouse(b, m)
			if m.y > er.y + er.height do b.scroll_line = min(f32(len(b.lines) - 1), b.scroll_line + 0.5)
			if m.y < er.y do b.scroll_line = max(0, b.scroll_line - 0.5)
		} else {
			app.selecting = false
			if b.cur == b.anchor do b.has_sel = false
		}
	}

	// hover after the mouse rests on code
	if m != app.mouse_last {
		app.mouse_last = m
		app.mouse_still = now
		app.hover_sent = false
		if app.hover_text != "" && rl.Vector2Distance(m, app.hover_at) > 40 {
			delete(app.hover_text)
			app.hover_text = ""
		}
	} else if in_editor && !app.hover_sent && now - app.mouse_still > 0.6 && app.lsp.ready && m.x > app.text_left && app.pop.kind == .None {
		app.hover_sent = true
		p := pos_from_mouse(b, m)
		l := b.lines[p.line][:]
		if p.col < len(l) && is_word(l[p.col]) {
			app.hover_req = lsp_request(&app.lsp, "textDocument/hover", doc_pos_params(b, p))
			app.hover_at = m
		}
	}
}
