package studio

// Welcome screen: New Project / Open buttons, a path field with Tab completion and
// the list of recent projects (persisted in ~/.config/kotlin-studio/recent).

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import rl "libs:raylib"

MAX_RECENT :: 10

Screen :: enum {
	Project,
	Welcome,
	Wizard,
}

Welcome :: struct {
	path:   Text_Field,
	cands:  [dynamic]string, // Tab-completion candidates (directory names)
	recent: [dynamic]string,
	error:  string,
	notice: string, // why the welcome screen was shown instead of a project
	inited: bool,
}

welcome: Welcome

recent_path :: proc() -> string {
	cfg := config_path()
	return strings.concatenate({dir_of(cfg), "/recent"}, context.temp_allocator)
}

recent_load :: proc() {
	for p in welcome.recent do delete(p)
	clear(&welcome.recent)
	data, err := os.read_entire_file_from_path(recent_path(), context.temp_allocator)
	if err != nil do return
	for line in strings.split_lines(string(data), context.temp_allocator) {
		l := strings.trim_space(line)
		if l == "" || !os.is_directory(l) do continue
		append(&welcome.recent, strings.clone(l))
		if len(welcome.recent) >= MAX_RECENT do break
	}
}

// Puts `path` first (removing duplicates), trims to MAX_RECENT and saves.
recent_add :: proc(path: string) {
	recent_load()
	for i := len(welcome.recent) - 1; i >= 0; i -= 1 {
		if welcome.recent[i] == path {
			delete(welcome.recent[i])
			ordered_remove(&welcome.recent, i)
		}
	}
	inject_at(&welcome.recent, 0, strings.clone(path))
	for len(welcome.recent) > MAX_RECENT {
		delete(welcome.recent[len(welcome.recent) - 1])
		pop(&welcome.recent)
	}
	if config_read_only() do return
	sb := strings.builder_make(context.temp_allocator)
	for p in welcome.recent {
		strings.write_string(&sb, p)
		strings.write_byte(&sb, '\n')
	}
	os.make_directory_all(dir_of(recent_path()))
	_ = os.write_entire_file(recent_path(), transmute([]u8)strings.to_string(sb))
}

welcome_open :: proc() {
	recent_load()
	clear(&welcome.cands)
	welcome.error = ""
	if !welcome.inited {
		welcome.inited = true
		home, _ := os.lookup_env("HOME", context.temp_allocator)
		field_set(&welcome.path, strings.concatenate({home, "/"}, context.temp_allocator))
	}
	ui_focus = rawptr(&welcome.path)
	app.screen = .Welcome
}

// Tab completion for directory paths. Returns the new text and the candidate names
// (all directories that match the prefix, hidden ones only when the prefix starts with '.').
complete_path :: proc(input: string, allocator := context.temp_allocator) -> (result: string, cands: []string) {
	slash := strings.last_index_byte(input, '/')
	dir_part := slash >= 0 ? input[:slash + 1] : "./"
	prefix := slash >= 0 ? input[slash + 1:] : input
	if input == "~" do return "~/", nil
	list_dir := expand_home(dir_part)
	infos, err := os.read_all_directory_by_path(list_dir, context.temp_allocator)
	if err != nil do return input, nil
	names := make([dynamic]string, context.temp_allocator)
	for fi in infos {
		if fi.name == "." || fi.name == ".." do continue
		is_dir := fi.type == .Directory
		if fi.type == .Symlink {
			full := strings.concatenate({list_dir, "/", fi.name}, context.temp_allocator)
			is_dir = os.is_directory(full)
		}
		if !is_dir do continue
		if !strings.has_prefix(fi.name, prefix) do continue
		if strings.has_prefix(fi.name, ".") && !strings.has_prefix(prefix, ".") do continue
		append(&names, strings.clone(fi.name, allocator))
	}
	slice.sort(names[:])
	if len(names) == 0 do return input, nil
	base := slash >= 0 ? input[:slash + 1] : ""
	if len(names) == 1 {
		return strings.concatenate({base, names[0], "/"}, allocator), names[:]
	}
	// longest common prefix
	lcp := names[0]
	for n in names[1:] {
		k := 0
		for k < len(lcp) && k < len(n) && lcp[k] == n[k] do k += 1
		// never cut a multi-byte rune ("Proçes"/"Pröje" share the lead byte of ç/ö)
		for k > 0 && k < len(lcp) && lcp[k] & 0xC0 == 0x80 do k -= 1
		lcp = lcp[:k]
	}
	return strings.concatenate({base, lcp}, allocator), names[:]
}

// Tab in the path field: complete in place, list the alternatives when ambiguous.
welcome_tab :: proc() {
	res, cands := complete_path(field_text(&welcome.path))
	field_set(&welcome.path, res)
	clear(&welcome.cands)
	if len(cands) > 1 do for c in cands do append(&welcome.cands, strings.clone(c))
	welcome.error = ""
}

// Gradle project = a settings or build script at the root.
is_gradle_project :: proc(dir: string) -> bool {
	for f in ([]string{"settings.gradle.kts", "settings.gradle", "build.gradle.kts", "build.gradle"}) {
		if os.exists(strings.concatenate({dir, "/", f}, context.temp_allocator)) do return true
	}
	return false
}

// $HOME and / are never opened as a project (the LSP would index everything below).
is_too_broad :: proc(dir: string) -> bool {
	d := strings.trim_right(dir, "/")
	if d == "" do return true
	home, _ := os.lookup_env("HOME", context.temp_allocator)
	return d == strings.trim_right(home, "/")
}

welcome_try_open :: proc() {
	raw := strings.trim_space(field_text(&welcome.path))
	if raw == "" {
		welcome.error = "Enter the path of a project folder"
		return
	}
	p := expand_home(raw)
	if !os.is_directory(p) {
		welcome.error = strings.concatenate({"Not a folder: ", raw})
		return
	}
	if is_too_broad(p) {
		welcome.error = "The home directory is not a project — select the project's own folder"
		return
	}
	if !open_project(p) do welcome.error = "Could not open the project"
}

avatar_color :: proc(name: string) -> rl.Color {
	cols := [?]rl.Color{th.blue, th.purple, th.green, th.orange, th.pink, th.cyan, th.yellow, th.red}
	h: u32 = 2166136261
	for c in transmute([]u8)name do h = (h ~ u32(c)) * 16777619
	return cols[h % len(cols)]
}

// A large clickable card with an icon badge, a title and a one-line description.
action_card :: proc(r: rl.Rectangle, icon, title, desc: string, primary: bool, icol: rl.Color) -> bool {
	m := mouse()
	hov := rl.CheckCollisionPointRec(m, r)
	t := hover_t(ui_id(title, r.x, r.y), hov)
	if t > 0 do soft_shadow(r, 14, 0.6 * t)
	fill := mix(th.mantle, th.surface, t * 0.8)
	border := primary ? mix(alpha(th.accent, 0.55), th.accent, t) : mix(th.border, th.surface_hi, t)
	rbox(r, 14, fill, border)
	b := rl.Rectangle{r.x + 18, r.y + (r.height - 44) / 2, 44, 44}
	rrect(b, 12, primary ? th.accent : alpha(icol, 0.18))
	isz := app.fs * 2
	text_sz(icon, b.x + (44 - app.cw * 2) / 2, b.y + (44 - isz) / 2 - 1, isz, primary ? th.accent_fg : icol)
	text_sz(title, r.x + 78, r.y + r.height / 2 - 24, app.fs + 2, th.text)
	text(desc, r.x + 78, r.y + r.height / 2 + 2, th.dim, r.width - 92)
	if hov do rl.SetMouseCursor(.POINTING_HAND)
	return hov && rl.IsMouseButtonPressed(.LEFT)
}

draw_welcome :: proc(now: f64) {
	W := f32(rl.GetScreenWidth())
	H := f32(rl.GetScreenHeight())
	rect(0, 0, W, H, th.bg)
	m := mouse()
	cw := min(W - 80, 780)
	cx := (W - cw) / 2
	y: f32 = max(40, H * 0.07)

	// top-right: theme; top-left: back to the open project
	if c, _ := tbutton(IC_PALETTE, th.name, W - btn_w(IC_PALETTE, th.name) - 16, 14, 32, icon_col = th.pink, tip = "Theme  (Ctrl+Shift+T)"); c do picker_open()
	if app.tree != nil {
		if c, _ := tbutton("\uea9b", fmt.tprintf("Back to %s", app.tree.name), 16, 14, 32, tip = "Esc"); c || key_pressed(.ESCAPE) {
			app.screen = .Project
			ui_focus = nil
		}
	}

	logo := rl.Rectangle{cx, y, 64, 64}
	soft_shadow(logo, 18, 0.8)
	rrect(logo, 18, th.accent)
	text_sz("K", logo.x + 18, logo.y + 10, 40, th.accent_fg)
	text_sz("Kotlin Studio", cx + 84, y + 4, 32, th.text)
	text("Lightweight Android / Kotlin IDE", cx + 86, y + 42, th.dim)
	y += 100

	if welcome.notice != "" {
		nr := rl.Rectangle{cx, y, cw, 40}
		rbox(nr, 10, alpha(th.warn, 0.12), alpha(th.warn, 0.45))
		text(IC_INFO, nr.x + 14, nr.y + 9, th.warn)
		text(welcome.notice, nr.x + 14 + app.cw * 2, nr.y + 9, th.text, nr.width - 40)
		y += 56
	}

	gap: f32 = 16
	card_w := (cw - gap) / 2
	if action_card({cx, y, card_w, 84}, IC_PLUS, "New Project", "Create an Android app from a template", true, th.accent) do wizard_open()
	open_clicked := action_card({cx + card_w + gap, y, card_w, 84}, IC_FOLDER_OPEN_BIG, "Open Folder", "Open an existing Gradle project", false, th.blue)
	y += 84 + 30

	text("Project path", cx, y, th.subtext)
	hint := "Tab completes · Enter opens"
	text(hint, cx + cw - text_w(hint), y, th.dim)
	y += 28
	fr := rl.Rectangle{cx, y, cw - 96, 40}
	ev := ui_field(&welcome.path, fr, "/path/to/project", welcome.error == "")
	if ui_button("Open", {cx + cw - 84, y, 84, 40}, true) do open_clicked = true
	if .Changed in ev {
		clear(&welcome.cands)
		welcome.error = ""
	}
	if .Tab in ev {
		welcome_tab()
	}
	if .Enter in ev do welcome_try_open()
	if open_clicked {
		if len(strings.trim_space(field_text(&welcome.path))) > 0 do welcome_try_open()
		else do ui_focus = rawptr(&welcome.path)
	}
	if welcome.error != "" do text(welcome.error, cx + 2, y + 46, th.err, cw)
	y += 80

	text_sz("Recent projects", cx, y, app.fs + 3, th.text)
	y += 34
	if len(welcome.recent) == 0 {
		er := rl.Rectangle{cx, y, cw, 60}
		rbox(er, 12, th.bg, th.border)
		s := "No projects yet — start with “New Project”"
		text(s, cx + (cw - text_w(s)) / 2, y + 19, th.dim)
	}
	clicked_path := ""
	RH: f32 = 54
	max_rows := max(1, int((H - y - 16) / RH))
	for p, i in welcome.recent {
		if i >= max_rows do break
		r := rl.Rectangle{cx - 8, y + f32(i) * RH, cw + 16, RH - 6}
		hov := rl.CheckCollisionPointRec(m, r) && len(welcome.cands) <= 1
		t := hover_t(ui_id(p, 7, 7), hov)
		if t > 0 do rrect(r, 12, alpha(th.surface_hi, 0.55 * t))
		if hov do rl.SetMouseCursor(.POINTING_HAND)
		name := p[strings.last_index_byte(p, '/') + 1:]
		ac := avatar_color(name)
		av := rl.Rectangle{r.x + 10, r.y + (r.height - 34) / 2, 34, 34}
		rrect(av, 10, alpha(ac, 0.2))
		initial := strings.to_upper(name[:min(1, len(name))], context.temp_allocator)
		text(initial, av.x + (34 - app.cw) / 2, av.y + 6, ac)
		text(name, r.x + 58, r.y + 4, th.text, r.width - 70)
		text(fit_text(p, r.width - 70), r.x + 58, r.y + 24, th.dim, r.width - 70)
		if hov do text(IC_CHEV_R, r.x + r.width - 28, r.y + (r.height - app.lh) / 2, th.dim)
		if hov && rl.IsMouseButtonPressed(.LEFT) do clicked_path = p
	}
	if clicked_path != "" {
		if !open_project(clicked_path) do welcome.error = "Could not open the project"
		return
	}

	// completion candidates overlay under the path field
	if len(welcome.cands) > 1 {
		shown := min(len(welcome.cands), 8)
		lr := rl.Rectangle{fr.x, fr.y + fr.height + 4, fr.width, f32(shown) * 28 + 10 + (len(welcome.cands) > shown ? 24 : 0)}
		soft_shadow(lr, 10)
		rbox(lr, 10, th.surface, th.border)
		for c, i in welcome.cands[:shown] {
			rr := rl.Rectangle{lr.x + 5, lr.y + 5 + f32(i) * 28, lr.width - 10, 28}
			hov := rl.CheckCollisionPointRec(m, rr)
			if hov do rrect(rr, 7, alpha(th.surface_hi, 0.7))
			text(IC_FOLDER, rr.x + 8, rr.y + 3, th.blue)
			text(strings.concatenate({c, "/"}, context.temp_allocator), rr.x + 8 + app.cw * 2, rr.y + 3, th.text, rr.width - 16 - app.cw * 2)
			if hov && rl.IsMouseButtonPressed(.LEFT) {
				s := field_text(&welcome.path)
				base := s[:strings.last_index_byte(s, '/') + 1]
				field_set(&welcome.path, strings.concatenate({base, c, "/"}, context.temp_allocator))
				clear(&welcome.cands)
				ui_focus = rawptr(&welcome.path)
				break
			}
		}
		if len(welcome.cands) > shown {
			text(
				fmt.tprintf("… %d more", len(welcome.cands) - shown),
				lr.x + 14,
				lr.y + 5 + f32(shown) * 28,
				th.dim,
			)
		}
	}
}
