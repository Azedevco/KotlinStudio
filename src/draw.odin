package studio

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import rl "libs:raylib"

KEYWORDS :: []string {
	"as", "break", "class", "continue", "do", "else", "false", "for", "fun", "if", "in", "interface", "is",
	"null", "object", "package", "return", "super", "this", "throw", "true", "try", "typealias", "typeof",
	"val", "var", "when", "while", "import", "by", "catch", "constructor", "finally", "get", "set", "init",
	"where", "override", "private", "public", "protected", "internal", "open", "abstract", "data", "sealed",
	"enum", "companion", "inline", "suspend", "lateinit", "const", "annotation", "inner", "value", "operator",
	"infix", "tailrec", "external", "vararg", "reified", "crossinline", "noinline", "actual", "expect",
	"out", "field", "context", "dynamic", "file",
}

// ---- drawing primitives -------------------------------------------------------------

text :: proc(s: string, x, y: f32, c: rl.Color, max_w: f32 = 1e9) -> f32 {
	cx := x
	for r in s {
		if cx - x + app.cw > max_w do break
		if is_icon(r) {
			// Nerd Font icons are squeezed into one cell in the Mono font: draw them a bit larger
			sz := app.fs * ICON_SCALE
			rl.DrawTextCodepoint(app.font, r, {cx - app.cw * (ICON_SCALE - 1) / 2, y + 2 - app.fs * (ICON_SCALE - 1) * 0.42}, sz, c)
		} else if r != ' ' {
			rl.DrawTextCodepoint(app.font, r, {cx, y + 2}, app.fs, c)
		}
		cx += app.cw
	}
	return cx
}

ICON_SCALE :: 1.3

is_icon :: #force_inline proc(r: rune) -> bool {
	return (r >= 0xE000 && r <= 0xF8FF) || r >= 0xF0000
}

rect :: proc(x, y, w, h: f32, c: rl.Color) {
	rl.DrawRectangleRec({x, y, w, h}, c)
}

// ---- syntax colouring ----------------------------------------------------------------

color_line :: proc(l: []u8, st: Lex_State, colors: []rl.Color) -> Lex_State {
	st := st
	i := 0
	n := len(l)
	for i < n {
		switch st {
		case .Block_Comment:
			s := i
			for i < n && !(l[i] == '*' && i + 1 < n && l[i + 1] == '/') do i += 1
			if i < n {
				i += 2
				st = .Code
			}
			for k in s ..< min(i, n) do colors[k] = th.comment
			continue
		case .Raw_String:
			s := i
			for i < n && !(i + 2 < n && l[i] == '"' && l[i + 1] == '"' && l[i + 2] == '"') do i += 1
			if i < n {
				i += 3
				st = .Code
			}
			for k in s ..< min(i, n) do colors[k] = th.str
			continue
		case .Code:
		}
		c := l[i]
		switch {
		case c == '/' && i + 1 < n && l[i + 1] == '/':
			for k in i ..< n do colors[k] = th.comment
			return st
		case c == '/' && i + 1 < n && l[i + 1] == '*':
			colors[i] = th.comment
			colors[i + 1] = th.comment
			i += 2
			st = .Block_Comment
		case c == '"' && i + 2 < n && l[i + 1] == '"' && l[i + 2] == '"':
			for k in i ..< i + 3 do colors[k] = th.str
			i += 3
			st = .Raw_String
		case c == '"' || c == '\'':
			s := i
			i += 1
			for i < n && l[i] != c {
				if l[i] == '\\' do i += 1
				i += 1
			}
			i = min(i + 1, n)
			for k in s ..< i do colors[k] = th.str
		case c == '@':
			s := i
			i += 1
			for i < n && (is_word(l[i]) || l[i] == '.') do i += 1
			for k in s ..< i do colors[k] = th.annot
		case c >= '0' && c <= '9':
			s := i
			for i < n && (is_word(l[i]) || l[i] == '.') do i += 1
			for k in s ..< i do colors[k] = th.number
		case is_word(c):
			s := i
			for i < n && is_word(l[i]) do i += 1
			w := string(l[s:i])
			col := th.text
			if slice.contains(KEYWORDS, w) {
				col = th.keyword
			} else if i < n && l[i] == '(' {
				col = th.func
			} else if c >= 'A' && c <= 'Z' {
				col = th.type
			}
			for k in s ..< i do colors[k] = col
		case:
			colors[i] = th.text
			i += 1
		}
	}
	return st
}


sem_color :: proc(kind: int) -> (rl.Color, bool) {
	if kind < 0 || kind >= len(app.legend) do return {}, false
	switch app.legend[kind] {
	case "class", "interface", "enum", "struct", "type":
		return th.type, true
	case "typeParameter":
		return th.type_param, true
	case "function", "method":
		return th.func, true
	case "property":
		return th.prop, true
	case "enumMember":
		return th.enum_member, true
	case "parameter":
		return th.param, true
	case "variable":
		return th.local, true
	case "namespace":
		return th.namespace, true
	case "keyword", "modifier":
		return th.keyword, true
	case "comment":
		return th.comment, true
	case "string":
		return th.str, true
	case "number":
		return th.number, true
	case "operator":
		return th.operator, true
	case "decorator":
		return th.annot, true
	}
	return {}, false
}

sev_color :: proc(s: int) -> rl.Color {
	switch s {
	case 1:
		return th.err
	case 2:
		return th.warn
	case 4:
		return th.hint
	}
	return th.info
}

// ---- buttons ---------------------------------------------------------------------------

Btn :: enum {
	Ghost, // transparent until hovered (toolbars)
	Soft, // filled surface
	Primary, // accent fill
}

btn_w :: proc(icon, label: string) -> f32 {
	w: f32 = 22
	if icon != "" do w += app.cw
	if icon != "" && label != "" do w += 7
	return w + text_w(label)
}

// Pill button with an optional Nerd Font icon; the hover state fades in/out.
// disabled: drawn dimmed, never clicks, still shows its tooltip (why it is disabled).
tbutton :: proc(icon, label: string, x, y, h: f32, active := false, icon_col: rl.Color = {}, style := Btn.Ghost, tip := "", disabled := false) -> (clicked: bool, w: f32) {
	w = btn_w(icon, label)
	r := rl.Rectangle{x, y, w, h}
	hov := rl.CheckCollisionPointRec(mouse(), r)
	id := ui_id(label, x, f32(len(icon)) + y * 3)
	t := hover_t(id, hov && !disabled)
	if disabled {
		ty := y + (h - app.lh) / 2
		tx := x + 11
		if icon != "" {
			text(icon, tx, ty, alpha(th.dim, 0.55))
			tx += app.cw + 7
		}
		if label != "" do text(label, tx, ty, alpha(th.dim, 0.7))
		if hov && tip != "" do tooltip(id, tip, r)
		return false, w
	}
	fill: rl.Color
	fg := th.subtext
	switch style {
	case .Ghost:
		fill = alpha(th.surface_hi, t * 0.85)
		if t > 0 do fg = mix(th.subtext, th.text, t)
		if active {
			fill = alpha(th.accent, 0.16 + 0.10 * t)
			fg = th.accent
		}
	case .Soft:
		fill = mix(th.surface, th.surface_hi, t)
		fg = th.text
		if active {
			fill = alpha(th.accent, 0.20 + 0.10 * t)
			fg = th.accent
		}
	case .Primary:
		fill = mix(th.accent, th.light ? rl.BLACK : rl.WHITE, 0.12 * t)
		fg = th.accent_fg
	}
	rrect(r, min(h / 2, 9), fill)
	if style == .Soft && !active do rbox(r, min(h / 2, 9), fill, mix(th.border, th.surface_hi, t))
	ty := y + (h - app.lh) / 2
	tx := x + 11
	if icon != "" {
		ic := icon_col.a > 0 ? icon_col : fg
		if style == .Primary do ic = fg
		text(icon, tx, ty, ic)
		tx += app.cw + 7
	}
	if label != "" do text(label, tx, ty, fg)
	if hov {
		rl.SetMouseCursor(.POINTING_HAND)
		if tip != "" do tooltip(id, tip, r)
	}
	return hov && mouse_pressed(), w
}

// Small rounded keyboard-shortcut badge; returns the end x.
kbd :: proc(s: string, x, y: f32) -> f32 {
	w := text_w(s) + 12
	rbox({x, y, w, app.lh}, 5, th.surface, th.border)
	text(s, x + 6, y, th.subtext)
	return x + w
}

// Count badge (problems); returns the end x.
badge :: proc(s: string, x, y: f32, c: rl.Color) -> f32 {
	w := text_w(s) + 12
	rrect({x, y + 2, w, app.lh - 4}, (app.lh - 4) / 2, alpha(c, 0.18))
	text(s, x + 6, y - 1, c)
	return x + w
}

// ---- main layout ----------------------------------------------------------------------

TOOL_H :: 46
STATUS_H :: 28
TAB_H :: 38
PANEL_HEAD :: 34
SCROLLBAR_W :: 10

row_h :: proc() -> f32 {return app.lh + 4}

draw_ui :: proc(now: f64) {
	FW := f32(rl.GetScreenWidth())
	W := FW
	H := f32(rl.GetScreenHeight())

	app.bottom_h = clamp(app.bottom_h, 90, H * 0.6)
	app.tree_w = clamp(app.tree_w, 140, W * 0.5)
	main_y: f32 = TOOL_H
	if mir.open {
		mir.w = clamp(mir.w, 220, max(220, FW * 0.5))
		W = FW - mir.w // everything else makes room for the device panel
	}
	main_h := H - TOOL_H - STATUS_H - app.bottom_h

	draw_tree({0, main_y, app.tree_w, main_h})
	draw_tabs({app.tree_w, main_y, W - app.tree_w, TAB_H})
	app.editor_rect = {app.tree_w + 1, main_y + TAB_H + 4, W - app.tree_w - 1, main_h - TAB_H - 4}
	rect(app.tree_w + 1, main_y + TAB_H, W - app.tree_w - 1, 4, th.bg)
	draw_editor(app.editor_rect, now)
	draw_bottom({0, main_y + main_h, W, app.bottom_h})
	if mir.open do draw_mirror({W, main_y, mir.w, H - main_y - STATUS_H}, now)
	draw_splitters(W, H, main_y, main_h)
	draw_toolbar(FW, TOOL_H)
	draw_status({0, H - STATUS_H, FW, STATUS_H}, now)
	draw_popup()
	draw_hover()
	draw_find()
}

draw_splitters :: proc(W, H, main_y, main_h: f32) {
	@(static) dragging: int
	m := mouse()
	vr := rl.Rectangle{app.tree_w - 3, main_y, 6, main_h}
	hr := rl.Rectangle{0, main_y + main_h - 3, W, 6}
	if rl.IsMouseButtonPressed(.LEFT) {
		if rl.CheckCollisionPointRec(m, vr) do dragging = 1
		else if rl.CheckCollisionPointRec(m, hr) do dragging = 2
	}
	dr := rl.Rectangle{W - 3, main_y, 6, H - main_y - STATUS_H}
	if rl.IsMouseButtonPressed(.LEFT) && mir.open && rl.CheckCollisionPointRec(m, dr) do dragging = 3
	if !rl.IsMouseButtonDown(.LEFT) {
		if dragging == 3 do config_set("device_w", fmt.tprint(int(mir.w)))
		dragging = 0
	}
	if dragging == 3 do mir.w = f32(rl.GetScreenWidth()) - m.x
	if mir.open {
		hd := dragging == 3 || (dragging == 0 && rl.CheckCollisionPointRec(m, dr))
		rect(W, main_y, 1, H - main_y - STATUS_H, hd ? th.accent : th.border)
		if hd do rl.SetMouseCursor(.RESIZE_EW)
	}
	if dragging == 1 do app.tree_w = m.x
	if dragging == 2 do app.bottom_h = (H - STATUS_H) - m.y
	hv := dragging == 1 || (dragging == 0 && rl.CheckCollisionPointRec(m, vr))
	hh := dragging == 2 || (dragging == 0 && rl.CheckCollisionPointRec(m, hr))
	rect(app.tree_w, main_y, 1, main_h, hv ? th.accent : th.border)
	rect(0, main_y + main_h, W, 1, hh ? th.accent : th.border)
	if hv do rl.SetMouseCursor(.RESIZE_EW)
	if hh do rl.SetMouseCursor(.RESIZE_NS)
}

draw_toolbar :: proc(W: f32, h: f32) {
	rect(0, 0, W, h, th.crust)
	rect(0, h - 1, W, 1, th.border)
	BH :: 32
	// labels give way to icons (with tooltips) as the window narrows, right group first
	need := text_w(app.tree.name) + (cur_target() != nil ? text_w(cur_target().label) : 0) + app.cw * 50 + 420
	lbl_r :: proc(s: string, on: bool) -> string {return on ? s : ""}
	wide_r := W > need + app.cw * 16
	wide_l := W > need
	by := (h - BH) / 2
	x: f32 = 10
	// project switcher: logo + project name + chevron -> Welcome screen
	logo := rl.Rectangle{x, by + 3, 26, 26}
	rrect(logo, 8, th.accent)
	text_sz("K", logo.x + 7, logo.y + 2, app.fs + 2, th.accent_fg)
	x += 34
	if c, w := tbutton("", fmt.tprintf("%s  %s", app.tree.name, IC_CHEV_D), x, by, BH, tip = "Projects (Welcome)"); true {
		if c do welcome_open()
		x += w + 8
	}
	rrect({x, by + 7, 1, BH - 14}, 0, th.border)
	x += 9
	x += draw_target_button(x, by, BH) + 6
	if c, w := tbutton(IC_PLAY, "Run", x, by, BH, icon_col = th.green, tip = "Run  (Shift+F10)"); true {
		if c do do_run()
		x += w + 2
	}
	if c, w := tbutton(IC_HAMMER, "Build", x, by, BH, icon_col = th.blue, tip = "Build  (Ctrl+F9)"); true {
		if c do do_build()
		x += w + 2
	}
	if build_busy() {
		if c, w := tbutton(IC_STOP, "Stop", x, by, BH, icon_col = th.red, tip = "Stop the process"); true {
			if c do build_stop()
			x += w + 2
		}
	}
	rrect({x + 4, by + 7, 1, BH - 14}, 0, th.border)
	x += 11
	// Apply Changes / hot reload are Android-only and done by kun (hotreload.odin)
	no_hr := !target_is_android()
	why := "Hot reload only works with an Android target"
	kun_tip := app.kun == "" ? "  — needs kun" : ""
	if c, w := tbutton(IC_BOLT, lbl_r("Apply", wide_l), x, by, BH, icon_col = th.yellow, tip = no_hr ? why : fmt.tprintf("%s%s", "Apply Code Changes  (Ctrl+Alt+F10)", kun_tip), disabled = no_hr); true {
		if c do hr_start(.Apply_Code)
		x += w + 2
	}
	if c, w := tbutton(IC_RESTART, lbl_r("Apply & Restart", wide_l), x, by, BH, icon_col = th.cyan, tip = no_hr ? why : fmt.tprintf("%s%s", "Apply Changes and Restart Activity  (Ctrl+F10)", kun_tip), disabled = no_hr); true {
		if c do hr_start(.Apply_Restart)
		x += w + 2
	}
	if c, w := tbutton(IC_FIRE, lbl_r("Hot reload", wide_l), x, by, BH, hr.auto && !no_hr, icon_col = th.orange, tip = no_hr ? why : fmt.tprintf("%s%s", "Apply automatically on save", kun_tip), disabled = no_hr); true {
		if c do hr_toggle_auto()
		x += w + 2
	}

	// right side, laid out from the right edge
	lsp_ok := app.lsp.ready
	lsp_col := lsp_ok ? th.ok : app.lsp.alive ? th.warn : th.err
	lsp_label := "LSP"
	lw := btn_w(IC_DOT, lsp_label)
	rx := W - 10 - lw
	lr := rl.Rectangle{rx, by, lw, BH}
	rrect(lr, 9, alpha(lsp_col, 0.12))
	text(IC_DOT, rx + 11, by + (BH - app.lh) / 2, lsp_col)
	text(lsp_label, rx + 11 + app.cw + 7, by + (BH - app.lh) / 2, th.subtext)
	if rl.CheckCollisionPointRec(mouse(), lr) {
		tip := lsp_ok ? app.lsp.name : app.lsp.alive ? "The language server is starting…" : "The language server is not running"
		tooltip(ui_id("lsp", 0, 0), tip, lr)
	}
	rx -= 8
	rw := btn_w(IC_PALETTE, "")
	rx -= rw
	if c, _ := tbutton(IC_PALETTE, "", rx, by, BH, icon_col = th.pink, tip = fmt.tprintf("Theme: %s  (Ctrl+Shift+T)", th.name)); c do picker_open()
	rw = btn_w(IC_VIM, lbl_r("Vim", wide_r))
	rx -= rw + 2
	if c, _ := tbutton(IC_VIM, lbl_r("Vim", wide_r), rx, by, BH, app.vim.enabled, icon_col = th.green, tip = "Vim mode  (Ctrl+Alt+V)"); c do vim_set_enabled(!app.vim.enabled)
	rw = btn_w(IC_BUG, lbl_r("Logcat", wide_r))
	rx -= rw + 2
	if c, _ := tbutton(IC_BUG, lbl_r("Logcat", wide_r), rx, by, BH, app.logcat.running, icon_col = th.purple, tip = "Logcat  (Alt+6)"); c do toggle_logcat()
	rw = btn_w(IC_PHONE, lbl_r("Device", wide_r))
	rx -= rw + 2
	if c, _ := tbutton(IC_PHONE, lbl_r("Device", wide_r), rx, by, BH, mir.open, icon_col = th.green, tip = "Device screen (scrcpy)  (Alt+7)"); c do mirror_toggle()
	if app.app_id != "" && target_is_android() {
		aw := text_w(app.app_id)
		if rx - aw - 16 > x do text(app.app_id, rx - aw - 14, by + (BH - app.lh) / 2, th.dim)
	}
}

draw_tree :: proc(r: rl.Rectangle) {
	rect(r.x, r.y, r.width, r.height, th.mantle)
	text("PROJECT", r.x + 14, r.y + (PANEL_HEAD - app.lh) / 2 + 1, th.dim)
	rows := make([dynamic]Row, context.temp_allocator)
	tree_rows(app.tree, 0, &rows)
	m := mouse()
	RH := row_h()
	body := rl.Rectangle{r.x, r.y + PANEL_HEAD, r.width, r.height - PANEL_HEAD}
	if rl.CheckCollisionPointRec(m, body) {
		app.tree_scroll -= rl.GetMouseWheelMove() * 3
	}
	app.tree_scroll = clamp(app.tree_scroll, 0, max(0, f32(len(rows)) - body.height / RH + 1))
	rl.BeginScissorMode(i32(body.x), i32(body.y), i32(body.width), i32(body.height))
	defer rl.EndScissorMode()
	active_path := ""
	if b := cur_buf(); b != nil do active_path = b.path
	first := int(app.tree_scroll)
	INDENT := app.cw * 1.8
	for i in first ..< len(rows) {
		y := body.y + f32(i - first) * RH
		if y > body.y + body.height do break
		row := rows[i]
		rr := rl.Rectangle{body.x + 6, y, body.width - 12, RH - 2}
		hov := rl.CheckCollisionPointRec(m, rr)
		t := hover_t(u64(uintptr(row.n)), hov)
		if row.n.path == active_path do rrect(rr, 7, alpha(th.accent, 0.18))
		else if t > 0 do rrect(rr, 7, alpha(th.surface_hi, 0.7 * t))
		// indent guides
		for d in 1 ..< row.depth + 1 {
			gx := body.x + 14 + f32(d - 1) * INDENT + app.cw / 2
			rect(gx, y, 1, RH, alpha(th.border, 0.9))
		}
		x := body.x + 14 + f32(row.depth) * INDENT
		ty := y + (RH - 2 - app.lh) / 2
		if row.n.is_dir do text(row.n.open ? IC_CHEV_D : IC_CHEV_R, x, ty, th.dim)
		ic, icol := file_icon(row.n.name, row.n.is_dir, row.n.open)
		col := row.n.path == active_path ? th.text : th.subtext
		// KMP source sets (<module>/src/commonMain, androidMain, iosMain, …): own icon, colour and tag
		ss, is_ss := Source_Set_Style{}, false
		if row.n.is_dir && strings.has_suffix(dir_of(row.n.path), "/src") do ss, is_ss = source_set_style(row.n.name)
		if is_ss {
			ic, icol = ss.icon, ss.color
			col = mix(th.subtext, ss.color, 0.45)
		}
		text(ic, x + app.cw * 1.7, ty, icol)
		if diag_count(path_to_uri(row.n.path), 1) > 0 do col = th.err
		name_end := text(row.n.name, x + app.cw * 3.4, ty, col, body.width - (x - body.x) - app.cw * 4.4)
		if is_ss && name_end + text_w(ss.tag) + 16 < body.x + body.width - 8 {
			tw := text_w(ss.tag) + 12
			rrect({name_end + 8, ty + 2, tw, app.lh - 4}, (app.lh - 4) / 2, alpha(ss.color, 0.14))
			text(ss.tag, name_end + 14, ty, alpha(ss.color, 0.9))
		}
		if hov && rl.IsMouseButtonPressed(.LEFT) {
			if row.n.is_dir do row.n.open = !row.n.open
			else do open_file(row.n.path)
		}
	}
}

diag_count :: proc(uri: string, sev: int) -> int {
	n := 0
	for d in diags_of(uri) do if d.severity == sev do n += 1
	return n
}

draw_tabs :: proc(r: rl.Rectangle) {
	rect(r.x, r.y, r.width, r.height, th.mantle)
	x := r.x + 6
	m := mouse()
	close_idx := -1
	rl.BeginScissorMode(i32(r.x), i32(r.y), i32(r.width), i32(r.height))
	defer rl.EndScissorMode()
	for b, i in app.bufs {
		ic, icol := file_icon(b.name, false, false)
		w := f32(strings.rune_count(b.name) + 6) * app.cw + 18
		tr := rl.Rectangle{x, r.y + 5, w, r.height - 10}
		hov := rl.CheckCollisionPointRec(m, tr)
		t := hover_t(u64(uintptr(b)), hov)
		act := i == app.active
		if act {
			rrect(tr, 9, th.bg)
			rrect({tr.x + 12, tr.y + tr.height - 3, tr.width - 24, 3}, 1.5, th.accent)
		} else if t > 0 {
			rrect(tr, 9, alpha(th.surface_hi, 0.6 * t))
		}
		ty := tr.y + (tr.height - app.lh) / 2 - 1
		text(ic, x + 10, ty, icol)
		col := act ? th.text : mix(th.dim, th.subtext, t)
		if diag_count(b.uri, 1) > 0 do col = th.err
		text(b.name, x + 10 + app.cw * 2, ty, col)
		cx := x + w - app.cw - 12
		xr := rl.Rectangle{cx - 4, tr.y + 5, app.cw + 8, tr.height - 10}
		over_x := rl.CheckCollisionPointRec(m, xr)
		if b.dirty && !hov {
			text("●", cx, ty, th.accent)
		} else if hov || act {
			if over_x do rrect(xr, 5, th.surface_hi)
			text(IC_CLOSE, cx, ty, over_x ? th.text : th.dim)
		}
		if hov && rl.IsMouseButtonPressed(.LEFT) {
			if over_x do close_idx = i
			else {
				app.active = i
				app.pop.kind = .None
			}
		}
		if hov && rl.IsMouseButtonPressed(.MIDDLE) do close_idx = i
		x += w + 4
	}
	if close_idx >= 0 do close_buffer(close_idx)
}

fmt_bytes :: proc(n: i64) -> string {
	// "1 234 567" (Azerbaijani thousands separator: space)
	s := fmt.tprint(n)
	sb := strings.builder_make(context.temp_allocator)
	for c, i in s {
		if i > 0 && (len(s) - i) % 3 == 0 do strings.write_byte(&sb, ' ')
		strings.write_rune(&sb, c)
	}
	return strings.to_string(sb)
}

draw_binary :: proc(r: rl.Rectangle, b: ^Buffer) {
	cw: f32 = 460
	ch: f32 = 200
	card := rl.Rectangle{r.x + (r.width - cw) / 2, r.y + max(20, (r.height - ch) / 2 - 30), cw, ch}
	rbox(card, 14, th.mantle, th.border)
	ic, icol := file_icon(b.name, false, false)
	if ic == IC_FILE do ic = IC_BINARY
	badge_r := rl.Rectangle{card.x + (cw - 56) / 2, card.y + 24, 56, 56}
	rrect(badge_r, 14, alpha(icol, 0.16))
	text_sz(ic, badge_r.x + (56 - app.cw * 1.8) / 2, badge_r.y + 11, app.fs * 1.8, icol)
	t1 := fmt.tprintf("Binary file — %s bytes", fmt_bytes(b.size))
	text_sz(t1, card.x + (cw - text_w(t1, app.fs + 2)) / 2, card.y + 98, app.fs + 2, th.text)
	t2 := "Not a text file: editing and saving are disabled"
	text(t2, card.x + (cw - text_w(t2)) / 2, card.y + 132, th.dim)
	t3 := fit_text(b.name, cw - 40)
	text(t3, card.x + (cw - text_w(t3)) / 2, card.y + 158, th.subtext)
}

draw_editor :: proc(r: rl.Rectangle, now: f64) {
	rect(r.x, r.y, r.width, r.height, th.bg)
	b := cur_buf()
	if b == nil {
		cy := r.y + r.height / 2 - 150
		cx := r.x + r.width / 2
		logo := rl.Rectangle{cx - 30, cy, 60, 60}
		rrect(logo, 16, alpha(th.accent, 0.16))
		text_sz("K", logo.x + 17, logo.y + 10, 38, th.accent)
		title := "Kotlin Studio"
		text_sz(title, cx - text_w(title, 24) / 2, cy + 74, 24, th.text)
		sub := "Select a file in the Project panel to open it"
		text(sub, cx - text_w(sub) / 2, cy + 110, th.dim)
		Hint :: struct {
			k, v: string,
		}
		hints := [?]Hint {
			{"Ctrl+Space", "completion"},
			{"Alt+Enter", "quick fixes"},
			{"Ctrl+B", "go to definition"},
			{"Ctrl+Q", "documentation"},
			{"Ctrl+Alt+L", "reformat code"},
			{"Ctrl+F", "find"},
			{"Ctrl+F9", "build"},
			{"Shift+F10", "run"},
			{"Ctrl+Alt+F10", "apply code"},
			{"Ctrl+Shift+T", "theme"},
		}
		colw: f32 = 300
		cols := r.width < colw * 2 + 20 ? 1 : 2 // one column in a narrow editor
		x0 := cols == 2 ? cx - colw : cx - 160
		for h, i in hints {
			hx0 := x0 + f32(i % cols) * colw + 20
			hy := cy + 150 + f32(i / cols) * (app.lh + 12)
			e := kbd(h.k, hx0 + 120 - text_w(h.k) - 12, hy)
			text(h.v, e + 10, hy, th.subtext)
		}
		return
	}
	if b.binary {
		draw_binary(r, b)
		return
	}
	digits := len(fmt.tprint(len(b.lines)))
	gutter := f32(max(digits, 3) + 3) * app.cw
	app.text_left = r.x + gutter + 6
	text_w_px := r.width - SCROLLBAR_W

	first := int(b.scroll_line)
	vis := int(r.height / app.lh) + 2
	last := min(len(b.lines), first + vis)

	// lexer state at the first visible line (cached per buffer)
	st := lex_state_at(b, first)

	diags := diags_of(b.uri)
	has_sel, lo, hi, sel_lines := editor_selection(b)
	search_hl := vim_search_hl()
	// first semantic token at/after `first` (tokens are sorted by line)
	sem_i, sem_hi := 0, len(b.sem)
	for sem_i < sem_hi {
		mid := (sem_i + sem_hi) / 2
		if b.sem[mid].line < first do sem_i = mid + 1
		else do sem_hi = mid
	}

	rl.BeginScissorMode(i32(r.x), i32(r.y), i32(text_w_px), i32(r.height))
	for ln in first ..< last {
		y := r.y + f32(ln - first) * app.lh
		l := b.lines[ln][:]
		if ln == b.cur.line do rect(r.x, y, text_w_px, app.lh, th.curline)

		// vim search matches
		if search_hl != "" {
			for from := 0; from < len(l); {
				i := strings.index(string(l[from:]), search_hl)
				if i < 0 do break
				s := vis_col(l, from + i)
				rrect({app.text_left + f32(s) * app.cw - b.scroll_x, y + 1, f32(strings.rune_count(search_hl)) * app.cw, app.lh - 2}, 4, th.search)
				from += i + max(1, len(search_hl))
			}
		}

		// selection
		if has_sel && ln >= lo.line && ln <= hi.line {
			s := ln == lo.line ? vis_col(l, lo.col) : 0
			e := ln == hi.line && !sel_lines ? vis_col(l, hi.col) : vis_col(l, len(l)) + 1
			if e > s do rrect({app.text_left + f32(s) * app.cw - b.scroll_x, y, f32(e - s) * app.cw, app.lh}, 3, th.sel)
		}

		colors := make([]rl.Color, len(l), context.temp_allocator)
		st = color_line(l, st, colors)
		for sem_i < len(b.sem) && b.sem[sem_i].line == ln {
			t := b.sem[sem_i]
			if c, ok := sem_color(t.kind); ok {
				for k in t.col ..< min(t.col + t.len, len(l)) do colors[k] = c
			}
			sem_i += 1
		}

		// text
		x := app.text_left - b.scroll_x
		for ch, bi in string(l) {
			if x > r.x + text_w_px do break
			if x >= app.text_left - app.cw && ch != ' ' {
				rl.DrawTextCodepoint(app.font, ch, {x, y + 2}, app.fs, colors[bi])
			}
			x += app.cw
		}

		// diagnostics: squiggle underline
		for d in diags {
			if ln < d.start.line || ln > d.end.line do continue
			sc := ln == d.start.line ? utf16_to_col(b, ln, d.start.col) : 0
			ec := ln == d.end.line ? utf16_to_col(b, ln, d.end.col) : len(l)
			s := vis_col(l, sc)
			e := max(vis_col(l, ec), s + 1)
			x0 := app.text_left + f32(s) * app.cw - b.scroll_x
			x1 := app.text_left + f32(e) * app.cw - b.scroll_x
			c := sev_color(d.severity)
			if d.severity == 4 {
				// "unnecessary": dim the text instead
				rect(x0, y, x1 - x0, app.lh, alpha(th.bg, 0.45))
				continue
			}
			yy := y + app.lh - 3
			for xx := x0; xx < x1; xx += 4 {
				rl.DrawLineV({xx, yy}, {xx + 2, yy + 2}, c)
				rl.DrawLineV({xx + 2, yy + 2}, {xx + 4, yy}, c)
			}
		}
	}

	// gutter on top so horizontally scrolled text does not bleed into it
	rect(r.x, r.y, gutter + 6, r.height, th.bg)
	for ln in first ..< last {
		y := r.y + f32(ln - first) * app.lh
		if ln == b.cur.line do rect(r.x, y, gutter + 6, app.lh, th.curline)
		num := fmt.tprint(ln + 1)
		text(num, r.x + gutter - f32(len(num) + 1) * app.cw, y, ln == b.cur.line ? th.lineno_cur : th.lineno)
		worst := 0
		for d in diags do if d.start.line == ln && d.severity <= 2 && (worst == 0 || d.severity < worst) do worst = d.severity
		if worst > 0 do rl.DrawCircleV({r.x + 9, y + app.lh / 2}, 3.5, sev_color(worst))
	}

	// caret
	if int(now * 2) % 2 == 0 || now - b.last_edit < 0.5 {
		cl := b.lines[b.cur.line][:]
		cx := app.text_left + f32(vis_col(cl, b.cur.col)) * app.cw - b.scroll_x
		cy := r.y + (f32(b.cur.line) - b.scroll_line) * app.lh
		if cx >= app.text_left {
			if vim_block_cursor() do rrect({cx, cy + 1, app.cw, app.lh - 2}, 2, alpha(th.caret, 0.6))
			else do rect(cx, cy + 1, 2, app.lh - 2, th.caret)
		}
	}
	rl.EndScissorMode()
	draw_scrollbar(r, b)
}

// Thin rounded scrollbar on the editor's right edge (draggable), with problem ticks.
draw_scrollbar :: proc(r: rl.Rectangle, b: ^Buffer) {
	@(static) drag: bool
	@(static) drag_off: f32
	n := f32(len(b.lines))
	vis := r.height / app.lh
	track := rl.Rectangle{r.x + r.width - SCROLLBAR_W, r.y, SCROLLBAR_W, r.height}
	m := mouse()
	over := rl.CheckCollisionPointRec(m, track)
	// problem ticks, one per pixel row (a file can have thousands of warnings)
	if ds := diags_of(b.uri); len(ds) > 0 && track.height > 4 {
		marks := make([]u8, int(track.height) + 1, context.temp_allocator)
		for d in ds {
			if d.severity > 2 do continue
			py := int(f32(d.start.line) / max(n, 1) * track.height)
			if py >= 0 && py < len(marks) && (marks[py] == 0 || u8(d.severity) < marks[py]) do marks[py] = u8(d.severity)
		}
		for sev, py in marks {
			if sev == 0 || (py > 0 && marks[py - 1] == sev) do continue // 2px ticks: skip the row below a tick
			rect(track.x + 2, track.y + f32(py), SCROLLBAR_W - 4, 2, sev_color(int(sev)))
		}
	}
	if n <= vis - 1 {
		drag = false
		return
	}
	th_h := max(24, track.height * vis / (n + vis - 1))
	th_y := track.y + (track.height - th_h) * clamp(b.scroll_line / max(1, n - 1), 0, 1)
	thumb := rl.Rectangle{track.x + 2, th_y, SCROLLBAR_W - 4, th_h}
	if over && rl.IsMouseButtonPressed(.LEFT) {
		drag = true
		drag_off = rl.CheckCollisionPointRec(m, thumb) ? m.y - th_y : th_h / 2
	}
	if !rl.IsMouseButtonDown(.LEFT) do drag = false
	if drag {
		f := (m.y - drag_off - track.y) / max(1, track.height - th_h)
		b.scroll_line = clamp(f32(int(clamp(f, 0, 1) * (n - 1))), 0, n - 1)
		th_y = track.y + (track.height - th_h) * clamp(b.scroll_line / max(1, n - 1), 0, 1)
		thumb.y = th_y
	}
	t := hover_t(ui_id("sb", 0, 0), over || drag)
	rrect(thumb, 3, alpha(th.text, 0.14 + 0.16 * t))
}

draw_bottom :: proc(r: rl.Rectangle) {
	rect(r.x, r.y, r.width, r.height, th.mantle)
	x := r.x + 8
	errs, warns := 0, 0
	for _, list in app.diags {
		for d in list {
			if d.severity == 1 do errs += 1
			if d.severity == 2 do warns += 1
		}
	}
	by := r.y + 4
	BH: f32 = 28
	{
		c, w := tbutton(IC_WARN, "Problems", x, by, BH, app.bottom == .Problems, icon_col = th.warn)
		if c do app.bottom = .Problems
		x += w + 2
		if errs > 0 do x = badge(fmt.tprint(errs), x, by + (BH - app.lh) / 2, th.err) + 4
		if warns > 0 do x = badge(fmt.tprint(warns), x, by + (BH - app.lh) / 2, th.warn) + 4
		x += 6
	}
	if c, w := tbutton(IC_HAMMER, build_busy() ? "Build ●" : "Build", x, by, BH, app.bottom == .Build, icon_col = th.blue); true {
		if c do app.bottom = .Build
		x += w + 6
	}
	if c, w := tbutton(IC_BUG, app.logcat.running ? "Logcat ●" : "Logcat", x, by, BH, app.bottom == .Logcat, icon_col = th.purple); true {
		if c do app.bottom = .Logcat
		x += w + 6
	}

	body := rl.Rectangle{r.x, r.y + PANEL_HEAD + 2, r.width, r.height - PANEL_HEAD - 2}
	m := mouse()
	over := rl.CheckCollisionPointRec(m, body)
	rl.BeginScissorMode(i32(body.x), i32(body.y), i32(body.width), i32(body.height))
	defer rl.EndScissorMode()
	RH := row_h()
	rows := int(body.height / RH)

	switch app.bottom {
	case .Problems:
		Item :: struct {
			uri: string,
			d:   Diag,
		}
		items := make([dynamic]Item, context.temp_allocator)
		for uri, list in app.diags do for d in list do if d.severity <= 2 do append(&items, Item{uri, d})
		slice.sort_by(items[:], proc(a, b: Item) -> bool {
			if a.d.severity != b.d.severity do return a.d.severity < b.d.severity
			if a.uri != b.uri do return a.uri < b.uri
			return a.d.start.line < b.d.start.line
		})
		if over do app.bottom_scroll -= rl.GetMouseWheelMove() * 3
		app.bottom_scroll = clamp(app.bottom_scroll, 0, max(0, f32(len(items) - rows)))
		if len(items) == 0 {
			if app.lsp.ready {
				text(IC_CHECK, body.x + 18, body.y + 6, th.ok)
				text("No problems", body.x + 18 + app.cw * 2, body.y + 6, th.dim)
			} else do text("Waiting for the LSP…", body.x + 18, body.y + 6, th.dim)
		}
		for i in int(app.bottom_scroll) ..< len(items) {
			y := body.y + f32(i - int(app.bottom_scroll)) * RH
			if y > body.y + body.height do break
			it := items[i]
			rr := rl.Rectangle{body.x + 6, y, body.width - 12, RH - 2}
			hov := rl.CheckCollisionPointRec(m, rr)
			t := hover_t(ui_id(it.uri, f32(it.d.start.line), f32(it.d.start.col)), hov)
			if t > 0 do rrect(rr, 7, alpha(th.surface_hi, 0.7 * t))
			if hov && rl.IsMouseButtonPressed(.LEFT) do goto_location(it.uri, it.d.start)
			path := uri_to_path(it.uri)
			rel := strings.trim_prefix(strings.trim_prefix(path, app.root), "/")
			ty := y + (RH - 2 - app.lh) / 2
			xx := text(it.d.severity == 1 ? IC_ERROR : IC_WARN, body.x + 16, ty, sev_color(it.d.severity)) + app.cw
			name := rel[strings.last_index_byte(rel, '/') + 1:]
			xx = text(name, xx, ty, th.text) + app.cw
			xx = text(fmt.tprintf(":%d:%d", it.d.start.line + 1, it.d.start.col + 1), xx - app.cw, ty, th.dim) + app.cw * 2
			msg, _ := strings.replace_all(it.d.message, "\n", " ", context.temp_allocator)
			xx = text(msg, xx, ty, th.subtext, body.width - xx - 20)
			dir := rel[:max(0, strings.last_index_byte(rel, '/'))]
			if dir != "" && xx + app.cw * 3 < body.width - 40 {
				text(dir, xx + app.cw * 2, ty, alpha(th.dim, 0.8), body.width - xx - app.cw * 2 - 20)
			}
		}
	case .Build, .Logcat:
		run := app.bottom == .Build ? &app.build : &app.logcat
		sync.mutex_lock(&run.mu)
		defer sync.mutex_unlock(&run.mu)
		n := len(run.lines)
		lrows := int(body.height / app.lh)
		if over {
			w := rl.GetMouseWheelMove()
			if w != 0 {
				run.follow = false
				run.scroll -= w * 3
			}
		}
		if run.follow do run.scroll = f32(n - lrows)
		run.scroll = clamp(run.scroll, 0, max(0, f32(n - lrows)))
		if run.scroll >= f32(n - lrows) do run.follow = true
		if n == 0 {
			hint := app.bottom == .Build ? "Press Ctrl+F9 to build" : "Press Alt+6 to start logcat (requires adb)"
			text(hint, body.x + 18, body.y + 6, th.dim)
		}
		for i in int(run.scroll) ..< n {
			y := body.y + 2 + f32(i - int(run.scroll)) * app.lh
			if y > body.y + body.height do break
			l := run.lines[i]
			col := th.text
			switch {
			case strings.has_prefix(l, "\uf057"):
				col = th.err
			case strings.has_prefix(l, "\uf00c"):
				col = th.ok
			case strings.has_prefix(l, "⚡"):
				col = th.yellow
			case strings.has_prefix(l, "e: ") || strings.contains(l, "FAILED") || strings.has_prefix(l, "E/"):
				col = th.err
			case strings.has_prefix(l, "w: ") || strings.has_prefix(l, "W/"):
				col = th.warn
			case strings.contains(l, "BUILD SUCCESSFUL") || strings.has_prefix(l, "I/"):
				col = th.ok
			case strings.has_prefix(l, "$ ") || strings.has_prefix(l, "> Task") || strings.has_prefix(l, "D/"):
				col = th.dim
			}
			rr := rl.Rectangle{body.x + 6, y, body.width - 12, app.lh}
			if strings.contains(l, "file://") && rl.CheckCollisionPointRec(m, rr) {
				rrect(rr, 6, alpha(th.surface_hi, 0.7))
				rl.SetMouseCursor(.POINTING_HAND)
				if mouse_pressed() do jump_from_build_line(l)
			}
			text(l, body.x + 16, y, col, body.width - 32)
		}
	}
}

draw_status :: proc(r: rl.Rectangle, now: f64) {
	rect(r.x, r.y, r.width, r.height, th.crust)
	rect(r.x, r.y, r.width, 1, th.border)
	msg := app.status
	b := cur_buf()
	if b != nil && !b.binary {
		// diagnostic under cursor takes priority, like the IDE's status line
		for d in diags_of(b.uri) {
			sc := utf16_to_col(b, d.start.line, d.start.col)
			ec := utf16_to_col(b, d.end.line, d.end.col)
			if pos_less(b.cur, {d.start.line, sc}) || pos_less({d.end.line, ec}, b.cur) do continue
			msg = d.message
			break
		}
	}
	if app.progress != "" do msg = fmt.tprintf("%s   [%s]", msg, app.progress)
	ty := r.y + (r.height - app.lh) / 2 + 1
	x := r.x + 8
	if app.vim.enabled {
		if app.vim.mode == .Cmdline {
			// the vim command line replaces the message
			cmd := fmt.tprintf("%r%s", app.vim.cmd_kind, string(app.vim.cmd[:]))
			end := text(cmd, x + 4, ty, th.text, r.width * 0.7)
			rect(end, ty + 2, 2, app.lh - 4, th.caret)
			msg = ""
		} else {
			label := vim_mode_label()
			c := th.blue
			#partial switch app.vim.mode {
			case .Insert:
				c = th.green
			case .Visual, .Visual_Line:
				c = th.purple
			}
			bw := text_w(label) + 16
			rrect({x, r.y + 4, bw, r.height - 7}, (r.height - 7) / 2, alpha(c, 0.2))
			text(label, x + 8, ty, c)
			x += bw + 10
		}
	}
	msg_right := r.x + r.width * 0.68
	defer text(msg, x + 2, ty, th.subtext, msg_right - x - 2)
	if b != nil && !b.binary {
		pos := fmt.tprintf("%d:%d    UTF-8    LF    4 spaces", b.cur.line + 1, vis_col(b.lines[b.cur.line][:], b.cur.col) + 1)
		px := r.x + r.width - f32(strings.rune_count(pos) + 2) * app.cw
		text(pos, px, ty, th.dim)
		if cx := draw_source_set_chip(b.path, px - 12, x + 2 + min(text_w(msg), r.width * 0.3) + 16, r); cx < px - 12 {
			msg_right = min(msg_right, cx - 12)
			px = cx
		}
		if app.vim.enabled && len(app.vim.pending) > 0 {
			sc := strings.builder_make(context.temp_allocator)
			for k in app.vim.pending {
				if k < 0x20 do fmt.sbprintf(&sc, "^%r", k + 64)
				else if k < 0xE000 do strings.write_rune(&sc, k)
			}
			pend := strings.to_string(sc)
			text(pend, px - f32(strings.rune_count(pend) + 3) * app.cw, ty, th.text)
		}
	} else if b != nil {
		text("Read-only", r.x + r.width - text_w("Read-only") - 16, ty, th.dim)
	}
}

// "shared › commonMain" chip (right-aligned, ending at `right`) for a file inside a module's
// src/<set>/; returns the chip's left x (or `right` when the file is in no source set).
// `min_x`: the chip is left out rather than drawn left of it (the status message needs room).
draw_source_set_chip :: proc(path: string, right, min_x: f32, r: rl.Rectangle) -> f32 {
	mod, set := source_set_of(path)
	if set == "" do return right
	ss, ok := source_set_style(set)
	icon, col := IC_FOLDER, th.subtext
	if ok do icon, col = ss.icon, ss.color
	label := mod != "" ? fmt.tprintf("%s › %s", mod, set) : set
	w := app.cw * 2 + text_w(label) + 20
	x := right - w
	if x < min_x do return right // no room next to the message
	ty := r.y + (r.height - app.lh) / 2 + 1
	rrect({x, r.y + 4, w, r.height - 7}, (r.height - 7) / 2, alpha(col, 0.15))
	text(icon, x + 9, ty, col)
	text(label, x + 9 + app.cw * 2, ty, ok ? mix(th.text, col, 0.35) : th.subtext)
	return x
}

kind_icon :: proc(k: int) -> (string, rl.Color) {
	switch k {
	case 2, 3:
		return IC_K_METHOD, th.func
	case 4, 7, 22, 25:
		return IC_K_CLASS, th.type
	case 5:
		return IC_K_FIELD, th.prop
	case 6:
		return IC_K_VAR, th.param
	case 8:
		return IC_K_IFACE, th.type
	case 9:
		return IC_K_MODULE, th.namespace
	case 10:
		return IC_K_PROP, th.prop
	case 13, 20:
		return IC_K_ENUM, th.enum_member
	case 14:
		return IC_K_KEYWORD, th.keyword
	case 15:
		return IC_K_SNIPPET, th.str
	case 21:
		return IC_K_CONST, th.number
	}
	return IC_K_VAR, th.dim
}

draw_popup :: proc() {
	b := cur_buf()
	if b == nil || app.pop.kind == .None do return
	pop_filter(b)
	if app.pop.kind == .None do return
	n := len(app.pop.visible)
	MAXR :: 12
	RH := app.lh + 4
	rows := min(n, MAXR)
	if app.pop.sel < app.pop.top do app.pop.top = app.pop.sel
	if app.pop.sel >= app.pop.top + rows do app.pop.top = app.pop.sel - rows + 1
	maxw := 24
	for i in app.pop.visible {
		it := app.pop.items[i]
		maxw = max(maxw, strings.rune_count(it.label) + strings.rune_count(it.detail) + 7)
	}
	maxw = min(maxw, 90)
	w := f32(maxw) * app.cw + 24
	h := f32(rows) * RH + 12
	at := app.pop.at
	x := app.text_left + f32(vis_col(b.lines[at.line][:], at.col)) * app.cw - b.scroll_x - app.cw * 2 - 12
	y := app.editor_rect.y + (f32(at.line) - b.scroll_line + 1) * app.lh + 4
	W := f32(rl.GetScreenWidth())
	H := f32(rl.GetScreenHeight())
	if x + w > W do x = W - w - 8
	x = max(x, 4)
	if y + h > H - 30 do y -= h + app.lh + 8
	pr := rl.Rectangle{x, y, w, h}
	soft_shadow(pr, 10)
	rbox(pr, 10, th.surface, th.border)
	m := mouse()
	for k in 0 ..< rows {
		vi := app.pop.top + k
		it := app.pop.items[app.pop.visible[vi]]
		yy := y + 6 + f32(k) * RH
		rr := rl.Rectangle{x + 6, yy, w - 12, RH}
		hov := rl.CheckCollisionPointRec(m, rr)
		if vi == app.pop.sel do rrect(rr, 7, alpha(th.accent, 0.22))
		else if hov do rrect(rr, 7, alpha(th.surface_hi, 0.6))
		if hov && rl.IsMouseButtonPressed(.LEFT) {
			app.pop.sel = vi
			pop_accept(b, rl.GetTime())
			return
		}
		ty := yy + (RH - app.lh) / 2
		lx := x + 14
		if app.pop.kind == .Completion {
			ic, icol := kind_icon(it.kind)
			text(ic, lx, ty, icol)
			lx += app.cw * 2
		} else {
			text(IC_BOLT, lx, ty, th.yellow)
			lx += app.cw * 2
		}
		text(it.label, lx, ty, vi == app.pop.sel ? th.text : th.subtext, w - (lx - x) - 12)
		if it.detail != "" {
			dw := f32(strings.rune_count(it.detail)) * app.cw
			lw := f32(strings.rune_count(it.label) + 2) * app.cw
			if lw + dw < w - (lx - x) - 14 do text(it.detail, x + w - dw - 14, ty, th.dim)
		}
	}
	if app.pop.kind == .Actions {
		cap := "Alt+Enter · quick fixes"
		text(cap, x + 4, y - app.lh - 2, th.dim)
	}
}

draw_hover :: proc() {
	if app.hover_text == "" do return
	lines := strings.split_lines(app.hover_text, context.temp_allocator)
	maxc := 10
	for l in lines do maxc = max(maxc, strings.rune_count(l))
	maxc = min(maxc, 100)
	rows := min(len(lines), 18)
	w := f32(maxc) * app.cw + 28
	h := f32(rows) * app.lh + 18
	x := app.hover_at.x
	y := app.hover_at.y + app.lh
	W := f32(rl.GetScreenWidth())
	if x + w > W do x = W - w - 6
	if y + h > f32(rl.GetScreenHeight()) do y = app.hover_at.y - h - 6
	pr := rl.Rectangle{x, y, w, h}
	soft_shadow(pr, 10)
	rbox(pr, 10, th.surface, th.border)
	for i in 0 ..< rows {
		ly := y + 9 + f32(i) * app.lh
		if i == 0 {
			// the signature line is Kotlin: colour it with the lexer
			l := transmute([]u8)lines[0]
			colors := make([]rl.Color, len(l), context.temp_allocator)
			color_line(l, .Code, colors)
			cx := x + 14
			for ch, bi in lines[0] {
				if cx > x + w - 14 do break
				if ch != ' ' do rl.DrawTextCodepoint(app.font, ch, {cx, ly + 2}, app.fs, colors[bi])
				cx += app.cw
			}
			if rows > 2 && strings.trim_space(lines[1]) == "" do rect(x + 12, ly + app.lh * 1.5 + 2, w - 24, 1, th.surface_hi)
			continue
		}
		text(lines[i], x + 14, ly + 4, th.subtext, w - 28)
	}
}

draw_find :: proc() {
	if !app.find_open do return
	r := app.editor_rect
	w: f32 = 440
	h: f32 = 38
	x := r.x + r.width - w - 22
	y := r.y + 8
	fr := rl.Rectangle{x, y, w, h}
	soft_shadow(fr, 10)
	rbox(fr, 10, th.surface, th.accent)
	ty := y + (h - app.lh) / 2
	tx := text(IC_SEARCH, x + 12, ty, th.accent) + app.cw
	q := string(app.find_query[:])
	end := tx
	if q == "" do text("Axtar…", tx, ty, th.dim)
	else do end = text(q, tx, ty, th.text, w - 170)
	rect(end, ty + 2, 2, app.lh - 4, th.caret)
	hint := "Enter ↓  ⇧Enter ↑  Esc"
	text(hint, x + w - text_w(hint) - 12, ty, th.dim)
}
