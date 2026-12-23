package studio

// Small immediate-mode widgets shared by the welcome screen and the New Project
// wizard: text field, combo box, checkbox, button. Widgets handle their own input
// (they are called from the draw pass), so a screen is just a list of calls.

import "core:strings"
import "core:unicode/utf8"
import rl "libs:raylib"

// Pointer of the widget that owns the keyboard (nil = none).
ui_focus: rawptr

// ---- text helpers ---------------------------------------------------------------

text_w :: proc(s: string, size: f32 = 0) -> f32 {
	sz := size == 0 ? app.fs : size
	return f32(strings.rune_count(s)) * app.cw * sz / app.fs
}

// Draws monospaced text at an arbitrary font size; returns the end x.
text_sz :: proc(s: string, x, y: f32, size: f32, c: rl.Color) -> f32 {
	adv := app.cw * size / app.fs
	cx := x
	for r in s {
		if r != ' ' do rl.DrawTextCodepoint(app.font, r, {cx, y}, size, c)
		cx += adv
	}
	return cx
}

// Cuts a string to at most n runes, adding an ellipsis in the middle-left.
fit_text :: proc(s: string, max_px: f32) -> string {
	n := int(max_px / app.cw)
	rc := strings.rune_count(s)
	if rc <= n || n < 4 do return s
	skip := rc - n + 1
	i := 0
	for _, bi in s {
		if i == skip {
			return strings.concatenate({"…", s[bi:]}, context.temp_allocator)
		}
		i += 1
	}
	return s
}


// ---- text field -----------------------------------------------------------------

Text_Field :: struct {
	buf:    [dynamic]u8,
	cur:    int, // byte index of the caret
	scroll: int, // first visible rune
}

Field_Event :: enum {
	Changed, // the user edited the text
	Enter,
	Tab,
	Backtab,
	Clicked,
}
Field_Events :: bit_set[Field_Event]

field_text :: proc(f: ^Text_Field) -> string {
	return string(f.buf[:])
}

field_set :: proc(f: ^Text_Field, s: string) {
	clear(&f.buf)
	append(&f.buf, s)
	f.cur = len(f.buf)
}

field_insert :: proc(f: ^Text_Field, s: string) {
	inject_at(&f.buf, f.cur, ..transmute([]u8)s)
	f.cur += len(s)
}

field_prev :: proc(f: ^Text_Field, from: int) -> int {
	i := max(0, from - 1)
	for i > 0 && (f.buf[i] & 0xC0) == 0x80 do i -= 1
	return i
}

field_next :: proc(f: ^Text_Field, from: int) -> int {
	i := min(len(f.buf), from + 1)
	for i < len(f.buf) && (f.buf[i] & 0xC0) == 0x80 do i += 1
	return i
}

field_backspace :: proc(f: ^Text_Field, word: bool) {
	if f.cur == 0 do return
	s := field_prev(f, f.cur)
	if word {
		for s > 0 && !is_word(f.buf[s]) do s = field_prev(f, s)
		for s > 0 && is_word(f.buf[field_prev(f, s)]) do s = field_prev(f, s)
	}
	remove_range(&f.buf, s, f.cur)
	f.cur = s
}

// Applies this frame's keyboard input to a focused field.
field_input :: proc(f: ^Text_Field) -> (ev: Field_Events) {
	ctrl := rl.IsKeyDown(.LEFT_CONTROL) || rl.IsKeyDown(.RIGHT_CONTROL)
	shift := rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT)
	if hit(.LEFT) do f.cur = field_prev(f, f.cur)
	if hit(.RIGHT) do f.cur = field_next(f, f.cur)
	if hit(.HOME) do f.cur = 0
	if hit(.END) do f.cur = len(f.buf)
	if hit(.BACKSPACE) {
		field_backspace(f, ctrl)
		ev += {.Changed}
	}
	if hit(.DELETE) && f.cur < len(f.buf) {
		e := field_next(f, f.cur)
		remove_range(&f.buf, f.cur, e)
		ev += {.Changed}
	}
	if ctrl && hit(.V) {
		if c := rl.GetClipboardText(); c != nil {
			s, _ := strings.replace_all(string(c), "\n", "", context.temp_allocator)
			s, _ = strings.replace_all(s, "\r", "", context.temp_allocator)
			if len(s) > 0 {
				field_insert(f, s)
				ev += {.Changed}
			}
		}
	}
	if ctrl && hit(.U) && len(f.buf) > 0 { 	// clear line (readline style)
		remove_range(&f.buf, 0, f.cur)
		f.cur = 0
		ev += {.Changed}
	}
	if key_pressed(.ENTER) || key_pressed(.KP_ENTER) do ev += {.Enter}
	if key_pressed(.TAB) do ev += shift ? {.Backtab} : {.Tab}
	if ctrl {
		drain_chars()
	} else {
		for r := get_char(); r != 0; r = get_char() {
			if r < 0x20 || r == 0x7F do continue
			bytes, n := utf8.encode_rune(r)
			field_insert(f, string(bytes[:n]))
			ev += {.Changed}
		}
	}
	return
}

// Draws a field (and processes input when focused). `ok=false` paints a red border.
ui_field :: proc(f: ^Text_Field, r: rl.Rectangle, placeholder := "", ok := true) -> (ev: Field_Events) {
	m := mouse()
	hov := rl.CheckCollisionPointRec(m, r)
	focused := ui_focus == rawptr(f)
	if hov && rl.IsMouseButtonPressed(.LEFT) {
		ui_focus = rawptr(f)
		focused = true
		ev += {.Clicked}
	}
	if focused do ev += field_input(f)
	if hov do rl.SetMouseCursor(.IBEAM)

	t := hover_t(u64(uintptr(f)), hov || focused)
	border := !ok ? th.err : focused ? th.accent : mix(th.border, th.surface_hi, t)
	if focused || !ok do rrect({r.x - 3, r.y - 3, r.width + 6, r.height + 6}, 11, alpha(border, 0.22))
	rbox(r, 9, th.bg, border)

	pad: f32 = 12
	vis := max(1, int((r.width - pad * 2) / app.cw))
	runes := utf8.rune_count(f.buf[:])
	cur_rune := utf8.rune_count(f.buf[:f.cur])
	if cur_rune < f.scroll do f.scroll = cur_rune
	if cur_rune > f.scroll + vis - 1 do f.scroll = cur_rune - vis + 1
	f.scroll = clamp(f.scroll, 0, max(0, runes))
	ty := r.y + (r.height - app.fs) / 2 - 2
	if len(f.buf) == 0 && !focused {
		text(placeholder, r.x + pad, ty, th.dim, r.width - pad * 2)
	} else {
		// slice from rune index `scroll`
		start := 0
		i := 0
		for _, bi in string(f.buf[:]) {
			if i == f.scroll {
				start = bi
				break
			}
			i += 1
		}
		if f.scroll >= runes do start = len(f.buf)
		text(string(f.buf[start:]), r.x + pad, ty, th.text, f32(vis) * app.cw)
	}
	if focused && int(rl.GetTime() * 2) % 2 == 0 {
		cx := r.x + pad + f32(cur_rune - f.scroll) * app.cw
		rect(cx, r.y + 8, 2, r.height - 16, th.caret)
	}
	if .Clicked in ev {
		// place the caret where the user clicked
		col := clamp(int((m.x - r.x - pad) / app.cw + 0.5) + f.scroll, 0, runes)
		f.cur = byte_col(f.buf[:], col)
	}
	return
}

// ---- combo box ------------------------------------------------------------------

Combo :: struct {
	sel:  int,
	open: bool,
}

// Dropdown list that must be painted after everything else (so it overlays the form).
Combo_Overlay :: struct {
	active: bool,
	combo:  ^Combo,
	r:      rl.Rectangle,
	items:  []string,
}
combo_overlay: Combo_Overlay

ui_combo :: proc(c: ^Combo, items: []string, r: rl.Rectangle) -> (changed: bool) {
	m := mouse()
	hov := rl.CheckCollisionPointRec(m, r)
	focused := ui_focus == rawptr(c)
	if hov && rl.IsMouseButtonPressed(.LEFT) {
		ui_focus = rawptr(c)
		focused = true
		c.open = !c.open
	}
	if focused {
		if hit(.DOWN) && !c.open && c.sel + 1 < len(items) {
			c.sel += 1
			changed = true
		}
		if hit(.UP) && !c.open && c.sel > 0 {
			c.sel -= 1
			changed = true
		}
		if key_pressed(.SPACE) || key_pressed(.ENTER) do c.open = !c.open
		if key_pressed(.ESCAPE) do c.open = false
		if c.open {
			if hit(.DOWN) do c.sel = min(len(items) - 1, c.sel + 1)
			if hit(.UP) do c.sel = max(0, c.sel - 1)
			changed = changed || hit(.DOWN) || hit(.UP)
		}
		drain_chars()
	} else do c.open = false
	t := hover_t(u64(uintptr(c)), hov || focused)
	if focused do rrect({r.x - 3, r.y - 3, r.width + 6, r.height + 6}, 11, alpha(th.accent, 0.22))
	rbox(r, 9, mix(th.bg, th.surface, t * 0.5), focused ? th.accent : mix(th.border, th.surface_hi, t))
	text(items[c.sel], r.x + 12, r.y + (r.height - app.fs) / 2 - 2, th.text, r.width - 40)
	text(c.open ? "\ueab7" : IC_CHEV_D, r.x + r.width - 26, r.y + (r.height - app.fs) / 2 - 2, th.dim)
	if c.open do combo_overlay = {true, c, r, items}
	return
}

// Paints the open dropdown (call last) and handles picking an entry.
ui_combo_overlay :: proc() -> (changed: bool) {
	defer combo_overlay.active = false
	if !combo_overlay.active do return
	co := combo_overlay
	rh: f32 = 30
	list := rl.Rectangle{co.r.x, co.r.y + co.r.height + 4, co.r.width, rh * f32(len(co.items)) + 10}
	soft_shadow(list, 10)
	rbox(list, 10, th.surface, th.border)
	m := mouse()
	for it, i in co.items {
		rr := rl.Rectangle{list.x + 5, list.y + 5 + f32(i) * rh, list.width - 10, rh}
		hov := rl.CheckCollisionPointRec(m, rr)
		if i == co.combo.sel do rrect(rr, 7, alpha(th.accent, 0.22))
		else if hov do rrect(rr, 7, alpha(th.surface_hi, 0.7))
		text(it, rr.x + 8, rr.y + (rh - app.lh) / 2, i == co.combo.sel ? th.text : th.subtext, rr.width - 16)
		if hov && rl.IsMouseButtonPressed(.LEFT) {
			co.combo.sel = i
			co.combo.open = false
			changed = true
		}
	}
	// a click outside closes it
	if rl.IsMouseButtonPressed(.LEFT) && !rl.CheckCollisionPointRec(m, list) && !rl.CheckCollisionPointRec(m, co.r) do co.combo.open = false
	return
}

// ---- checkbox / button ----------------------------------------------------------

ui_checkbox :: proc(label: string, x, y: f32, v: ^bool) -> (toggled: bool) {
	box := rl.Rectangle{x, y, 20, 20}
	w := 20 + 10 + text_w(label)
	hov := rl.CheckCollisionPointRec(mouse(), {x, y, w, 20})
	focused := ui_focus == rawptr(v)
	if hov && rl.IsMouseButtonPressed(.LEFT) {
		v^ = !v^
		toggled = true
		ui_focus = rawptr(v)
		focused = true
	}
	if focused && key_pressed(.SPACE) {
		v^ = !v^
		toggled = true
	}
	if focused do rrect({box.x - 3, box.y - 3, box.width + 6, box.height + 6}, 8, alpha(th.accent, 0.22))
	if v^ do rrect(box, 6, th.accent)
	else do rbox(box, 6, th.bg, hov ? th.surface_hi : th.border)
	if v^ do text(IC_CHECK, x + 3, y - 1, th.accent_fg)
	text(label, x + 30, y - 1, th.text)
	return
}

// Rectangle button; `primary` paints it in the accent colour, `enabled=false` greys it.
ui_button :: proc(label: string, r: rl.Rectangle, primary := false, enabled := true) -> (clicked: bool) {
	hov := enabled && rl.CheckCollisionPointRec(mouse(), r)
	t := hover_t(ui_id(label, r.x, r.y), hov)
	rad := min(r.height / 2, 10)
	fg := th.text
	if !enabled {
		rbox(r, rad, th.mantle, th.border)
		fg = th.dim
	} else if primary {
		rrect({r.x, r.y + 2, r.width, r.height}, rad, alpha(th.accent, 0.25 * t)) // glow
		rrect(r, rad, mix(th.accent, th.light ? rl.BLACK : rl.WHITE, 0.12 * t))
		fg = th.accent_fg
	} else {
		rbox(r, rad, mix(th.surface, th.surface_hi, t), mix(th.border, th.surface_hi, t))
	}
	if hov do rl.SetMouseCursor(.POINTING_HAND)
	tw := text_w(label)
	text(label, r.x + (r.width - tw) / 2, r.y + (r.height - app.fs) / 2 - 2, fg)
	return hov && mouse_pressed()
}

// Moves keyboard focus through `order` (Tab / Shift+Tab).
ui_focus_move :: proc(order: []rawptr, back: bool) {
	idx := -1
	for p, i in order do if p == ui_focus do idx = i
	n := len(order)
	if idx < 0 do idx = back ? 0 : n - 1
	ui_focus = order[(idx + (back ? n - 1 : 1)) % n]
}
