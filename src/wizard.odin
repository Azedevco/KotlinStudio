package studio

// New Project wizard (Android Studio style): template gallery -> form -> `kun new`.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import rl "libs:raylib"

Template :: enum {
	Compose,
	Views,
	None,
	Kmp,
}

TEMPLATE_TITLES := [Template]string {
	.Compose = "Empty Activity",
	.Views   = "Empty Views Activity",
	.None    = "No Activity",
	.Kmp     = "Kotlin Multiplatform",
}

TEMPLATE_DESCS := [Template]string {
	.Compose = "Creates an empty activity with Jetpack Compose (Material 3).",
	.Views   = "Creates an empty activity with an XML layout (android.widget views).",
	.None    = "Creates a project with only an app module and a manifest without activities.",
	.Kmp     = "Android + Desktop (JVM): shared code in shared/commonMain, with androidApp and desktopApp modules.",
}

Sdk_Level :: struct {
	api:   int,
	label: string,
}

SDK_LEVELS := [?]Sdk_Level {
	{24, "API 24: Android 7.0"},
	{26, "API 26: Android 8.0"},
	{28, "API 28: Android 9.0"},
	{30, "API 30: Android 11.0"},
	{33, "API 33: Android 13.0"},
	{34, "API 34: Android 14.0"},
}

sdk_labels :: proc() -> []string {
	out := make([]string, len(SDK_LEVELS), context.temp_allocator)
	for s, i in SDK_LEVELS do out[i] = s.label
	return out
}

Project_Spec :: struct {
	name, pkg, location: string,
	template:            Template,
	min_sdk:             int,
	compose_ui:          bool, // Kmp: Compose Multiplatform UI shared in commonMain
}

// ---- validation / derivation ---------------------------------------------------------

expand_home :: proc(p: string) -> string {
	if p == "~" || strings.has_prefix(p, "~/") {
		home, _ := os.lookup_env("HOME", context.temp_allocator)
		return strings.concatenate({home, p[1:]}, context.temp_allocator)
	}
	return p
}

validate_name :: proc(s: string) -> string {
	if strings.trim_space(s) == "" do return "A name is required"
	if s != strings.trim_space(s) do return "The name must not start or end with a space"
	if s[0] == '-' do return "The name must not start with '-'"
	for r in s {
		ok := r >= 0x80 || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == ' ' || r == '_' || r == '-' || r == '.'
		if !ok do return fmt.tprintf("The name contains an invalid character: '%r'", r)
	}
	return ""
}

RESERVED_WORDS :: []string {
	"abstract", "assert", "boolean", "break", "byte", "case", "catch", "char", "class", "const", "continue", "default", "do", "double",
	"else", "enum", "extends", "final", "finally", "float", "for", "goto", "if", "implements", "import", "instanceof", "int",
	"interface", "long", "native", "new", "package", "private", "protected", "public", "return", "short", "static", "strictfp",
	"super", "switch", "synchronized", "this", "throw", "throws", "transient", "try", "void", "volatile", "while", "true", "false",
	"null", "as", "fun", "in", "is", "object", "typealias", "typeof", "val", "var", "when",
}

validate_package :: proc(s: string) -> string {
	if s == "" do return "A package name is required"
	segs := strings.split(s, ".", context.temp_allocator)
	if len(segs) < 2 do return "The package name needs at least two segments (e.g. com.example)"
	for seg in segs {
		if seg == "" do return "The package name has an empty segment"
		for r, i in seg {
			letter := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || r == '_'
			digit := r >= '0' && r <= '9'
			if i == 0 && !letter do return fmt.tprintf("'%s' must start with a letter", seg)
			if !letter && !digit do return fmt.tprintf("'%s' contains an invalid character", seg)
		}
		for w in RESERVED_WORDS do if w == seg do return fmt.tprintf("'%s' is a reserved word", seg)
	}
	return ""
}

LOC_EXISTS :: "This folder already exists"

validate_location :: proc(s: string) -> string {
	if strings.trim_space(s) == "" do return "A location is required"
	p := expand_home(s)
	if !strings.has_prefix(p, "/") do return "The location must be an absolute path (starting with /)"
	if os.exists(p) do return LOC_EXISTS
	return ""
}

// Latin letters with diacritics -> ASCII for package names ("Sınaq App" -> sinaqapp).
fold_ascii :: proc(r: rune) -> rune {
	switch r {
	case 'ı', 'İ', 'í', 'ì', 'î', 'ï', 'Í', 'Î':
		return 'i'
	case 'ə', 'Ə':
		return 'e'
	case 'á', 'à', 'â', 'ä', 'ã', 'å', 'Ä', 'Á', 'Â':
		return 'a'
	case 'ş', 'Ş', 'ș', 'Ș':
		return 's'
	case 'ç', 'Ç', 'ć', 'č':
		return 'c'
	case 'ğ', 'Ğ':
		return 'g'
	case 'ö', 'Ö', 'ó', 'ò', 'ô', 'õ', 'Ó':
		return 'o'
	case 'ü', 'Ü', 'ú', 'ù', 'û', 'Ú':
		return 'u'
	case 'é', 'è', 'ê', 'ë', 'É':
		return 'e'
	case 'ñ', 'Ñ':
		return 'n'
	}
	return r
}

derive_package :: proc(name: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r0 in name {
		r := fold_ascii(r0)
		if r >= 'A' && r <= 'Z' do r += 'a' - 'A'
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '_' do strings.write_rune(&b, r)
	}
	seg := strings.to_string(b)
	if len(seg) > 0 && seg[0] >= '0' && seg[0] <= '9' do seg = strings.concatenate({"app", seg}, context.temp_allocator)
	return strings.concatenate({"com.example.", seg}, context.temp_allocator)
}

default_location :: proc(name: string) -> string {
	home, _ := os.lookup_env("HOME", context.temp_allocator)
	dir, _ := strings.replace_all(name, " ", "", context.temp_allocator)
	return strings.concatenate({home, "/AndroidStudioProjects/", dir}, context.temp_allocator)
}

// ---- wizard state ----------------------------------------------------------------------

Wizard :: struct {
	step:        int, // 0 = template gallery, 1 = form
	tmpl:        Template,
	name:        Text_Field,
	pkg:         Text_Field,
	loc:         Text_Field,
	pkg_auto:    bool,
	loc_auto:    bool,
	touched:     [3]bool,
	sdk:         Combo,
	build_after: bool,
	compose_ui:  bool, // Kotlin Multiplatform: Compose Multiplatform UI in commonMain
	error:       string,
	busy:        bool, // kun creates the project
}

wiz: Wizard

// The running `kun new`; it outlives the wizard when the user leaves meanwhile.
@(private = "file")
creating: struct {
	thread: ^thread.Thread,
	spec:   Project_Spec,
	build:  bool,
	mu:     sync.Mutex,
	done:   bool,
	err:    string,
}

wizard_open :: proc() {
	wiz = {}
	wiz.step = 0
	wiz.tmpl = .Compose
	wiz.pkg_auto = true
	wiz.loc_auto = true
	wiz.build_after = true
	wiz.compose_ui = true
	field_set(&wiz.name, "My Application")
	field_set(&wiz.pkg, derive_package("My Application"))
	field_set(&wiz.loc, default_location("My Application"))
	wiz.sdk.sel = 0
	ui_focus = nil
	app.screen = .Wizard
	if v, ok := os.lookup_env("STUDIO_WIZARD_TEMPLATE", context.temp_allocator); ok {
		for t in Template do if strings.to_lower(fmt.tprint(t), context.temp_allocator) == strings.to_lower(v, context.temp_allocator) do wiz.tmpl = t
	}
	if _, ok := os.lookup_env("STUDIO_WIZARD_NOCOMPOSE", context.temp_allocator); ok do wiz.compose_ui = false
	if s, ok := os.lookup_env("STUDIO_WIZARD", context.temp_allocator); ok && s == "2" do wizard_to_form()
	if v, ok := os.lookup_env("STUDIO_WIZARD_NAME", context.temp_allocator); ok {
		field_set(&wiz.name, v)
		wizard_name_changed()
		wiz.touched = true
	}
	if v, ok := os.lookup_env("STUDIO_WIZARD_PKG", context.temp_allocator); ok {
		field_set(&wiz.pkg, v)
		wiz.pkg_auto = false
	}
	if v, ok := os.lookup_env("STUDIO_WIZARD_LOC", context.temp_allocator); ok {
		field_set(&wiz.loc, v)
		wiz.loc_auto = false
	}
}

wizard_to_form :: proc() {
	wiz.step = 1
	ui_focus = rawptr(&wiz.name)
	wiz.name.cur = len(wiz.name.buf)
}

wizard_name_changed :: proc() {
	n := field_text(&wiz.name)
	if wiz.pkg_auto do field_set(&wiz.pkg, derive_package(n))
	if wiz.loc_auto do field_set(&wiz.loc, default_location(n))
}

wizard_errors :: proc() -> (name_err, pkg_err, loc_err: string) {
	return validate_name(field_text(&wiz.name)), validate_package(field_text(&wiz.pkg)), validate_location(field_text(&wiz.loc))
}

wizard_finish :: proc() {
	ne, pe, le := wizard_errors()
	if ne != "" || pe != "" || le != "" {
		wiz.touched = true
		return
	}
	if creating.thread != nil do return
	if app.kun == "" {
		wiz.error = KUN_MISSING
		return
	}
	creating.spec = {
		name     = strings.clone(field_text(&wiz.name)),
		pkg      = strings.clone(field_text(&wiz.pkg)),
		location = strings.clone(strings.trim_right(expand_home(field_text(&wiz.loc)), "/")),
		template = wiz.tmpl,
		min_sdk  = SDK_LEVELS[wiz.sdk.sel].api,
		compose_ui = wiz.tmpl == .Kmp && wiz.compose_ui,
	}
	creating.build = wiz.build_after
	creating.done = false
	wiz.error = ""
	wiz.busy = true
	creating.thread = thread.create_and_start(proc() {
			err := strings.clone(kun_new(app.kun, creating.spec))
			free_all(context.temp_allocator)
			sync.mutex_lock(&creating.mu)
			creating.err = err
			creating.done = true
			sync.mutex_unlock(&creating.mu)
		})
}

// Every loop iteration: opens the project once it is created. True = something changed.
wizard_tick :: proc() -> bool {
	if creating.thread == nil do return false
	sync.mutex_lock(&creating.mu)
	done := creating.done
	sync.mutex_unlock(&creating.mu)
	if !done do return false
	thread.join(creating.thread)
	thread.destroy(creating.thread)
	creating.thread = nil
	spec, err := creating.spec, creating.err
	defer {
		delete(spec.name)
		delete(spec.pkg)
		delete(spec.location)
		delete(err)
	}
	waiting := app.screen == .Wizard && wiz.busy // else the user has left meanwhile
	wiz.busy = false
	switch {
	case err != "":
		if waiting do wiz.error = strings.clone(err)
		else do set_status(fmt.tprintf("Project '%s' was not created: %s", spec.name, err))
	case !waiting:
		set_status(fmt.tprintf("Project '%s' created in %s", spec.name, spec.location))
	case !open_project(spec.location):
		wiz.error = "The project was created but could not be opened"
	case:
		set_status(fmt.tprintf("Project '%s' created", spec.name))
		if creating.build do do_build()
	}
	return true
}

// ---- drawing -----------------------------------------------------------------------------

// A tiny phone mock-up used for the template cards.
draw_phone :: proc(r: rl.Rectangle, tmpl: Template, selected: bool) {
	pw: f32 = 92
	ph: f32 = 150
	p := rl.Rectangle{r.x + (r.width - pw) / 2, r.y + 22, pw, ph}
	if tmpl == .Kmp {
		// a desktop window behind a smaller phone: one codebase, two platforms
		win := rl.Rectangle{r.x + r.width / 2 - 34, r.y + 34, 118, 92}
		rbox(win, 8, th.crust, selected ? th.accent : th.surface_hi)
		for i in 0 ..< 3 do rl.DrawCircleV({win.x + 10 + f32(i) * 9, win.y + 8}, 2.6, [3]rl.Color{th.red, th.yellow, th.green}[i])
		ws := rl.Rectangle{win.x + 6, win.y + 16, win.width - 12, win.height - 22}
		rrect(ws, 4, th.bg)
		rrect({ws.x, ws.y, ws.width, 10}, 4, th.blue)
		rrect({ws.x + 30, ws.y + 40, ws.width - 40, 10}, 5, alpha(th.text, 0.3))
		rrect({win.x + win.width / 2 - 16, win.y + win.height, 32, 10}, 2, th.surface_hi)
		pw, ph = 64, 112
		p = {r.x + r.width / 2 - 78, r.y + 66, pw, ph}
	}
	rbox(p, 16, th.crust, selected ? th.accent : th.surface_hi)
	scr := rl.Rectangle{p.x + 6, p.y + 14, p.width - 12, p.height - 28}
	rrect(scr, 6, th.bg)
	rrect({p.x + pw / 2 - 12, p.y + 5, 24, 4}, 2, th.surface_hi)
	switch tmpl {
	case .Kmp:
		rrect({scr.x, scr.y, scr.width, 12}, 5, th.purple)
		c := rl.Vector2{scr.x + scr.width / 2, scr.y + scr.height / 2 + 4}
		rl.DrawCircleV(c, 15, alpha(th.purple, 0.85))
		text("K", c.x - app.cw / 2, c.y - app.lh / 2, th.crust)
	case .Compose:
		rrect({scr.x, scr.y, scr.width, 16}, 6, th.purple)
		rl.DrawCircleV({scr.x + scr.width / 2, scr.y + 56}, 19, alpha(th.green, 0.85))
		text_sz("</>", scr.x + scr.width / 2 - 14, scr.y + 46, 16, th.crust)
		rrect({scr.x + 14, scr.y + 88, scr.width - 28, 12}, 6, alpha(th.text, 0.35))
	case .Views:
		rrect({scr.x, scr.y, scr.width, 16}, 6, th.orange)
		for i in 0 ..< 3 do rrect({scr.x + 10, scr.y + 28 + f32(i) * 12, scr.width - 20 - f32(i) * 12, 5}, 2.5, alpha(th.text, 0.35))
		rrect({scr.x + 14, scr.y + 80, scr.width - 28, 18}, 9, th.blue)
	case .None:
		c := rl.Vector2{scr.x + scr.width / 2, scr.y + scr.height / 2}
		rl.DrawRing(c, 14, 16, 0, 360, 32, th.dim)
		rl.DrawLineEx({c.x - 10, c.y + 10}, {c.x + 10, c.y - 10}, 2, th.dim)
	}
}

// Step indicator: "1 Template — 2 Settings".
draw_steps :: proc(x, y: f32, step: int) -> f32 {
	x := x
	names := [2]string{"Template", "Settings"}
	for n, i in names {
		on := i <= step
		c := on ? th.accent : th.surface_hi
		rl.DrawCircleV({x + 11, y + 11}, 11, c)
		num := fmt.tprint(i + 1)
		text(num, x + 11 - app.cw / 2, y, on ? th.accent_fg : th.dim)
		x = text(n, x + 28, y, i == step ? th.text : th.dim) + 12
		if i == 0 {
			rrect({x, y + 10, 36, 2}, 1, step > 0 ? th.accent : th.surface_hi)
			x += 48
		}
	}
	return x
}

draw_wizard :: proc(now: f64) {
	W := f32(rl.GetScreenWidth())
	H := f32(rl.GetScreenHeight())
	rect(0, 0, W, H, th.bg)
	rect(0, 0, W, 64, th.crust)
	rect(0, 64, W, 1, th.border)
	text_sz("New Project", 28, 18, 24, th.text)
	steps_w: f32 = 28 + text_w("Template") + 12 + 48 + 28 + text_w("Settings") + 12
	draw_steps(W - steps_w - 28, 21, wiz.step)

	card_w := min(W - 80, 960)
	cx := (W - card_w) / 2
	bar_y := H - 62
	rect(0, H - 78, W, 1, th.border)
	rect(0, H - 77, W, 77, th.mantle)
	m := mouse()
	keys_enter := key_pressed(.ENTER) || key_pressed(.KP_ENTER)

	if wiz.step == 0 {
		text_sz("Templates", cx, 92, 20, th.text)
		text("Phone, tablet and desktop", cx, 122, th.dim)
		NT :: len(Template)
		gap: f32 = 22
		tw: f32 = min(240, (card_w - gap * (NT - 1)) / NT)
		th_: f32 = 250
		gx := cx + (card_w - (tw * NT + gap * (NT - 1))) / 2
		for t in Template {
			i := int(t)
			r := rl.Rectangle{gx + f32(i) * (tw + gap), 160, tw, th_}
			hov := rl.CheckCollisionPointRec(m, r)
			sel := wiz.tmpl == t
			ht := hover_t(ui_id("tmpl", f32(i), 0), hov)
			if sel || ht > 0 do soft_shadow(r, 16, sel ? 0.8 : 0.5 * ht)
			fill := sel ? mix(th.mantle, th.accent, 0.08) : mix(th.mantle, th.surface, ht * 0.7)
			if sel {
				rrect({r.x - 2, r.y - 2, r.width + 4, r.height + 4}, 18, th.accent)
				rrect(r, 16, fill)
			} else {
				rbox(r, 16, fill, mix(th.border, th.surface_hi, ht))
			}
			if sel {
				rl.DrawCircleV({r.x + r.width - 20, r.y + 20}, 10, th.accent)
				text(IC_CHECK, r.x + r.width - 20 - app.cw / 2, r.y + 9, th.accent_fg)
			}
			draw_phone(r, t, sel)
			title := TEMPLATE_TITLES[t]
			text(title, r.x + (r.width - text_w(title)) / 2, r.y + th_ - 58, th.text)
			subs := [Template]string {
				.Compose = "Jetpack Compose",
				.Views   = "XML layout",
				.None    = "app module only",
				.Kmp     = "Android + Desktop",
			}
			sub := subs[t]
			text(sub, r.x + (r.width - text_w(sub)) / 2, r.y + th_ - 34, th.dim)
			if hov do rl.SetMouseCursor(.POINTING_HAND)
			if hov && rl.IsMouseButtonPressed(.LEFT) {
				@(static) last_click: f64
				if wiz.tmpl == t && now - last_click < 0.4 {
					wizard_to_form() // double click = Next
					return
				}
				last_click = now
				wiz.tmpl = t
			}
		}
		dy: f32 = 160 + th_ + 34
		text_sz(TEMPLATE_TITLES[wiz.tmpl], cx, dy, 20, th.text)
		text(TEMPLATE_DESCS[wiz.tmpl], cx, dy + 34, th.subtext, card_w)
		text("Language: Kotlin   •   Build configuration: Kotlin DSL", cx, dy + 62, th.dim)
		if hit(.LEFT) do wiz.tmpl = Template((int(wiz.tmpl) + NT - 1) % NT)
		if hit(.RIGHT) do wiz.tmpl = Template((int(wiz.tmpl) + 1) % NT)
		drain_chars()
		bx := cx + card_w
		if ui_button("Next", {bx - 120, bar_y, 120, 38}, true) || keys_enter do wizard_to_form()
		if ui_button("Cancel", {bx - 120 - 132, bar_y, 120, 38}) || key_pressed(.ESCAPE) do wizard_cancel()
		return
	}

	// ---- step 2: form
	text_sz(TEMPLATE_TITLES[wiz.tmpl], cx, 88, 20, th.text)
	label_x := cx
	fx := cx + 230
	fw := min(card_w - 230, 620)
	y: f32 = 138
	RH :: 62
	fh: f32 = 38
	ne, pe, le := wizard_errors()
	sdk_was_open := wiz.sdk.open

	row :: proc(label: string, y, lx: f32) {
		text(label, lx, y + 8, th.subtext)
	}
	err_line :: proc(msg: string, x, y: f32, show: bool) {
		if show && msg != "" do text(msg, x + 2, y + 41, th.err)
	}

	row("Name", y, label_x)
	ev := ui_field(&wiz.name, {fx, y, fw, fh}, "Name", !(wiz.touched[0] && ne != ""))
	if .Changed in ev {
		wiz.touched[0] = true
		wizard_name_changed()
	}
	err_line(ne, fx, y, wiz.touched[0])
	y += RH

	row("Package name", y, label_x)
	ev2 := ui_field(&wiz.pkg, {fx, y, fw, fh}, "com.example.app", !(wiz.touched[1] && pe != ""))
	if .Changed in ev2 {
		wiz.touched[1] = true
		wiz.pkg_auto = false
	}
	err_line(pe, fx, y, wiz.touched[1])
	y += RH

	row("Location", y, label_x)
	loc_show := wiz.touched[2] || le == LOC_EXISTS
	ev3 := ui_field(&wiz.loc, {fx, y, fw, fh}, "/path/to/project", !(loc_show && le != ""))
	if .Changed in ev3 {
		wiz.touched[2] = true
		wiz.loc_auto = false
	}
	err_line(le, fx, y, loc_show)
	y += RH

	row("Minimum SDK", y, label_x)
	sdk_r := rl.Rectangle{fx, y, min(fw, 300), fh}
	ui_combo(&wiz.sdk, sdk_labels(), sdk_r)
	text("and newer Android versions", sdk_r.x + sdk_r.width + 16, y + 8, th.dim, fw - sdk_r.width - 16)
	y += RH

	row("Language", y, label_x)
	fixed_r := rl.Rectangle{fx, y, min(fw, 300), fh}
	rbox(fixed_r, 9, th.mantle, th.border)
	text("Kotlin", fixed_r.x + 12, y + 8, th.dim)
	y += RH

	row("Build configuration", y, label_x)
	fixed_r.y = y
	rbox(fixed_r, 9, th.mantle, th.border)
	text("Kotlin DSL (build.gradle.kts)", fixed_r.x + 12, y + 8, th.dim, fixed_r.width - 24)
	y += RH

	if wiz.tmpl == .Kmp {
		ui_checkbox("Compose Multiplatform UI (shared in commonMain)", fx, y + 4, &wiz.compose_ui)
		y += RH - 18
	}
	ui_checkbox("Run gradle assembleDebug after creating", fx, y + 4, &wiz.build_after)
	y += RH - 8

	if wiz.error != "" do text(wiz.error, fx, y, th.err, fw)

	// keyboard: Tab order, Enter finishes
	order := make([dynamic]rawptr, context.temp_allocator)
	append(&order, rawptr(&wiz.name), rawptr(&wiz.pkg), rawptr(&wiz.loc), rawptr(&wiz.sdk))
	if wiz.tmpl == .Kmp do append(&order, rawptr(&wiz.compose_ui))
	append(&order, rawptr(&wiz.build_after))
	if key_pressed(.TAB) {
		shift := rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT)
		ui_focus_move(order[:], shift)
		wiz.sdk.open = false
	}
	if key_pressed(.ESCAPE) && !sdk_was_open do wizard_cancel()
	enter_in_field := Field_Event.Enter in ev || Field_Event.Enter in ev2 || Field_Event.Enter in ev3
	enter_on_check := (ui_focus == rawptr(&wiz.build_after) || ui_focus == rawptr(&wiz.compose_ui)) && keys_enter

	valid := ne == "" && pe == "" && le == ""
	bx := cx + card_w
	fin := ui_button(wiz.busy ? "Creating…" : "Create", {bx - 120, bar_y, 120, 38}, true, valid && !wiz.busy)
	if ui_button("Back", {bx - 120 - 132, bar_y, 120, 38}) do wiz.step = 0
	if ui_button("Cancel", {bx - 120 - 264, bar_y, 120, 38}) do wizard_cancel()
	if fin || enter_in_field || enter_on_check do wizard_finish()
	ui_combo_overlay()
}

wizard_cancel :: proc() {
	ui_focus = nil
	app.screen = .Welcome
}
