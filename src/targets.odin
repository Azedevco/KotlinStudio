package studio

// Run configurations (toolbar dropdown) detected from the project's Gradle modules:
// Android application modules, JVM/Desktop modules with a main class (Compose Desktop
// `application { mainClass }` or the `application` plugin) and a custom Gradle task.
// Also: Kotlin Multiplatform source sets (commonMain, androidMain, …) for the tree and
// the status bar.

import "core:fmt"
import "core:os"
import "core:strings"
import rl "libs:raylib"

Run_Kind :: enum {
	Android,
	Desktop,
	Gradle,
}

Run_Target :: struct {
	kind:       Run_Kind,
	module:     string, // Gradle path without the leading ':' ("androidApp", "app:desktopApp"); "" = root project
	dir:        string, // module directory relative to the root ("app/desktopApp")
	label:      string,
	app_id:     string, // Android: applicationId
	jvm_target: string, // Desktop in a KMP module: the jvm target's name ("jvm", "desktop"); "" = plain JVM module
	compose:    bool, // Desktop: Compose Desktop application
	task:       string, // Gradle: the task line ("test", ":desktopApp:packageDeb --info")
}

Run_Menu :: struct {
	targets: [dynamic]Run_Target,
	sel:     int,
	open:    bool,
	fresh:   bool, // opened this frame (the click that opened it must not close it)
	hl:      int, // keyboard highlight in the open menu
	field:   Text_Field, // custom Gradle task
	focus:   rawptr, // widget focus to restore
	btn:     rl.Rectangle, // the toolbar combo (the menu opens under it; Alt+Shift+F10)
}
runs: Run_Menu

// ---- detection ---------------------------------------------------------------------

read_text :: proc(path: string) -> (string, bool) {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return "", false
	return string(data), true
}

// Gradle paths from `include(...)` lines of settings.gradle(.kts): include(":a", ":b"),
// include ':a', include(":app:shared"). includeBuild / includeGroup… are not includes.
settings_modules :: proc(root: string, allocator := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, allocator)
	for name in ([]string{"settings.gradle.kts", "settings.gradle"}) {
		s, ok := read_text(fmt.tprintf("%s/%s", root, name))
		if !ok do continue
		for line in strings.split_lines(s, context.temp_allocator) {
			t := strings.trim_space(line)
			if !strings.has_prefix(t, "include") || len(t) < 8 do continue
			if c := t[7]; c != '(' && c != ' ' && c != '"' && c != '\'' do continue
			if ci := strings.index(t, "//"); ci > 0 do t = t[:ci]
			rest := t[7:]
			for {
				q := strings.index_any(rest, "\"'")
				if q < 0 do break
				e := strings.index_byte(rest[q + 1:], rest[q])
				if e < 0 do break
				m := strings.trim_left(rest[q + 1:q + 1 + e], ":")
				rest = rest[q + 1 + e + 1:]
				if m == "" do continue
				dup := false
				for x in out do if x == m do dup = true
				if !dup do append(&out, strings.clone(m, allocator))
			}
		}
		break
	}
	return out
}

module_build_text :: proc(root, dir: string) -> (string, bool) {
	base := dir == "" ? root : fmt.tprintf("%s/%s", root, dir)
	for f in ([]string{"build.gradle.kts", "build.gradle"}) {
		if s, ok := read_text(fmt.tprintf("%s/%s", base, f)); ok do return strip_line_comments(s), true
	}
	return "", false
}

@(private = "file")
strip_line_comments :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for line in strings.split_lines(s, context.temp_allocator) {
		t := strings.trim_space(line)
		if strings.has_prefix(t, "//") || strings.has_prefix(t, "*") || strings.has_prefix(t, "/*") do continue
		strings.write_string(&b, line)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

// The first "key = \"value\"" / "key \"value\"" string literal assigned to `key`.
gradle_string :: proc(s, key: string) -> string {
	for line in strings.split_lines(s, context.temp_allocator) {
		t := strings.trim_space(line)
		if !strings.has_prefix(t, key) || len(t) == len(key) do continue
		if c := t[len(key)]; c != ' ' && c != '=' && c != '"' && c != '(' do continue
		q1 := strings.index_byte(t, '"')
		if q1 < 0 do continue
		q2 := strings.index_byte(t[q1 + 1:], '"')
		if q2 < 0 do continue
		return t[q1 + 1:q1 + 1 + q2]
	}
	return ""
}

is_android_app_build :: proc(s: string) -> bool {
	return strings.contains(s, "com.android.application") || strings.contains(s, "android.application") || strings.contains(s, "androidApplication") || strings.contains(s, "android-application")
}

// The Kotlin Multiplatform plugin (not the Compose Multiplatform one, which a plain
// Kotlin/JVM desktop module also applies).
is_kmp_build :: proc(s: string) -> bool {
	for k in ([]string{"kotlin.multiplatform", "kotlin(\"multiplatform\")", "kotlinMultiplatform", "kotlin-multiplatform", "kotlin.plugin.multiplatform"}) {
		if strings.contains(s, k) do return true
	}
	return false
}

// The KMP jvm target's name: jvm() -> "jvm", jvm("desktop") -> "desktop"; "" if none.
kmp_jvm_target :: proc(s: string) -> string {
	i := strings.index(s, "jvm(")
	for i >= 0 {
		before := i == 0 ? u8(' ') : s[i - 1]
		if !is_word(before) && before != '.' {
			rest := s[i + 4:]
			cl := strings.index_byte(rest, ')')
			if cl >= 0 {
				arg := strings.trim_space(rest[:cl])
				if len(arg) >= 2 && arg[0] == '"' && arg[len(arg) - 1] == '"' do return arg[1:len(arg) - 1]
			}
			return "jvm"
		}
		n := strings.index(s[i + 4:], "jvm(")
		if n < 0 do break
		i += 4 + n
	}
	return ""
}

detect_run_targets :: proc(root: string, allocator := context.allocator) -> [dynamic]Run_Target {
	out := make([dynamic]Run_Target, allocator)
	mods := settings_modules(root, context.temp_allocator)
	if len(mods) == 0 {
		// single-module project: the root itself, or a conventional app/ module
		append(&mods, "")
		if os.exists(fmt.tprintf("%s/app/build.gradle.kts", root)) || os.exists(fmt.tprintf("%s/app/build.gradle", root)) do append(&mods, "app")
	}
	desktops := make([dynamic]Run_Target, context.temp_allocator)
	for m in mods {
		dir, _ := strings.replace_all(m, ":", "/", context.temp_allocator)
		s, ok := module_build_text(root, dir)
		if !ok do continue
		short := m == "" ? "root" : m[strings.last_index_byte(m, ':') + 1:]
		if is_android_app_build(s) {
			id := gradle_string(s, "applicationId")
			if id == "" do id = gradle_string(s, "namespace")
			append(&out, Run_Target{kind = .Android, module = strings.clone(m, allocator), dir = strings.clone(dir, allocator), label = strings.clone(short, allocator), app_id = strings.clone(id, allocator)})
		}
		if strings.contains(s, "mainClass") {
			kmp := is_kmp_build(s)
			jt := kmp ? kmp_jvm_target(s) : ""
			if kmp && jt == "" do continue // a KMP module without a jvm target cannot run on the desktop
			compose := strings.contains(s, "compose.desktop")
			append(&desktops, Run_Target{kind = .Desktop, module = strings.clone(m, allocator), dir = strings.clone(dir, allocator), label = strings.clone(short, allocator), jvm_target = strings.clone(jt, allocator), compose = compose})
		}
	}
	append(&out, ..desktops[:])
	return out
}

// ---- Gradle commands for a target ------------------------------------------------------

gradle_task :: proc(module, task: string) -> string {
	if module == "" do return task
	return fmt.tprintf(":%s:%s", module, task)
}

target_build_task :: proc(t: Run_Target) -> string {
	switch t.kind {
	case .Android:
		return gradle_task(t.module, "assembleDebug")
	case .Desktop:
		return gradle_task(t.module, t.jvm_target != "" ? fmt.tprintf("%sJar", t.jvm_target) : "jar")
	case .Gradle:
		return t.task
	}
	return ""
}

target_run_task :: proc(t: Run_Target) -> string {
	switch t.kind {
	case .Android:
		return gradle_task(t.module, "installDebug")
	case .Desktop:
		return gradle_task(t.module, "run")
	case .Gradle:
		return t.task
	}
	return ""
}

target_icon :: proc(t: Run_Target) -> (string, rl.Color) {
	switch t.kind {
	case .Android:
		return IC_ANDROID, th.green
	case .Desktop:
		return IC_DESKTOP, th.orange
	case .Gradle:
		return IC_GRADLE, th.cyan
	}
	return IC_FILE, th.dim
}

target_kind_name :: proc(t: Run_Target) -> string {
	switch t.kind {
	case .Android:
		return "Android"
	case .Desktop:
		return t.compose ? "Desktop" : "JVM"
	case .Gradle:
		return "Gradle"
	}
	return ""
}

cur_target :: proc() -> ^Run_Target {
	if runs.sel < 0 || runs.sel >= len(runs.targets) do return nil
	return &runs.targets[runs.sel]
}

// True when Apply Changes / hot reload make sense (an Android app is the selected target,
// or the project has no detected targets and uses the classic app/ module).
target_is_android :: proc() -> bool {
	t := cur_target()
	return t == nil ? app.app_id != "" : t.kind == .Android
}

// The Android module used by Run / Apply Changes (gradle path and directory).
android_module :: proc() -> (module, dir: string) {
	if t := cur_target(); t != nil && t.kind == .Android do return t.module, t.dir
	for &t in runs.targets do if t.kind == .Android do return t.module, t.dir
	return "app", "app"
}

// ---- project lifecycle -----------------------------------------------------------------

@(private = "file")
free_target :: proc(t: ^Run_Target) {
	delete(t.module)
	delete(t.dir)
	delete(t.label)
	delete(t.app_id)
	delete(t.jvm_target)
	delete(t.task)
}

runs_reset :: proc() {
	for &t in runs.targets do free_target(&t)
	delete(runs.targets)
	runs.targets = {}
	runs.sel = -1
	runs.open = false
}

// Detects the targets of the freshly opened project and restores the saved selection.
runs_load :: proc(root: string) {
	runs_reset()
	runs.targets = detect_run_targets(root)
	if task := config_get(fmt.tprintf("run_task@%s", root)); task != "" do runs_add_task(task, false)
	runs.sel = len(runs.targets) > 0 ? 0 : -1
	want := config_get(fmt.tprintf("run_target@%s", root))
	if v, ok := os.lookup_env("STUDIO_RUN_TARGET", context.temp_allocator); ok do want = v // tests
	if want != "" {
		for t, i in runs.targets do if target_key(t) == want || strings.contains(target_key(t), want) {
			runs.sel = i
			break
		}
	}
	runs_selected()
}

target_key :: proc(t: Run_Target) -> string {
	return t.kind == .Gradle ? fmt.tprintf("gradle:%s", t.task) : fmt.tprintf("%v:%s", t.kind, t.module)
}

// Applies the selection: the Android target's applicationId drives Run / Apply Changes.
runs_selected :: proc() {
	if t := cur_target(); t != nil && t.kind == .Android && t.app_id != "" {
		delete(app.app_id)
		app.app_id = strings.clone(t.app_id)
	}
}

runs_select :: proc(i: int) {
	if i < 0 || i >= len(runs.targets) do return
	if i != runs.sel do hr_reset() // another module: the device baseline no longer applies
	runs.sel = i
	runs_selected()
	config_set(fmt.tprintf("run_target@%s", app.root), target_key(runs.targets[i]))
	t := runs.targets[i]
	set_status(fmt.tprintf("Run target: %s (%s)", t.kind == .Gradle ? t.task : t.label, target_kind_name(t)))
}

// Adds (or replaces) the custom Gradle task target; returns its index.
runs_add_task :: proc(task: string, save := true) -> int {
	task := strings.trim_space(task)
	if task == "" do return -1
	if save do config_set(fmt.tprintf("run_task@%s", app.root), task)
	for &t, i in runs.targets do if t.kind == .Gradle {
		delete(t.task)
		t.task = strings.clone(task)
		return i
	}
	append(&runs.targets, Run_Target{kind = .Gradle, label = strings.clone("Gradle"), task = strings.clone(task)})
	return len(runs.targets) - 1
}

// ---- toolbar widget + dropdown ---------------------------------------------------------

// The run-configuration combo in the toolbar; returns its width.
draw_target_button :: proc(x, y, h: f32) -> f32 {
	t := cur_target()
	label := "No target"
	icon, icol := IC_GRADLE, th.dim
	if t != nil {
		icon, icol = target_icon(t^)
		label = t.kind == .Gradle ? clip_end(t.task, 180) : t.label
	}
	tip := t == nil ? "Run target (no module found)" : fmt.tprintf("Run: %s  ·  Build: %s", target_run_task(t^), target_build_task(t^))
	c, w := tbutton(icon, fmt.tprintf("%s  %s", label, IC_CHEV_D), x, y, h, runs.open, icol, .Soft, fmt.tprintf("%s  (Alt+Shift+F10)", tip))
	runs.btn = {x, y, w, h}
	if c do runs_open(x, y + h + 4)
	return w
}

// Cuts a label at the end ("tasks --group…") to fit max_px.
clip_end :: proc(s: string, max_px: f32) -> string {
	if text_w(s) <= max_px do return s
	n := 0
	for _, i in s {
		if text_w(s[:i]) + app.cw > max_px do break
		n = i
	}
	return fmt.tprintf("%s…", s[:n])
}

@(private = "file")
menu_at: rl.Vector2

runs_open :: proc(x, y: f32) {
	runs.open = true
	runs.fresh = true
	runs.hl = max(runs.sel, 0)
	menu_at = {x, y}
	runs.focus = ui_focus
	ui_focus = nil
	app.pop.kind = .None
	for t in runs.targets do if t.kind == .Gradle do field_set(&runs.field, t.task)
}

runs_close :: proc() {
	runs.open = false
	ui_focus = runs.focus
}

// Drawn last (over everything); owns the keyboard and mouse while open.
draw_run_menu :: proc() {
	if !runs.open do return
	n := len(runs.targets)
	RH: f32 = app.lh + 14
	w: f32 = 470
	fixed := 0
	for t in runs.targets do if t.kind != .Gradle do fixed += 1
	h := 40 + RH * f32(fixed) + 92
	x := min(menu_at.x, f32(rl.GetScreenWidth()) - w - 8)
	y := menu_at.y
	card := rl.Rectangle{x, y, w, h}
	soft_shadow(card, 12, 1.2)
	rbox(card, 12, th.surface, th.border)
	text("RUN TARGET", x + 16, y + 10, th.dim)
	m := rl.GetMousePosition()
	clicked := -1
	ry := y + 36
	field_focused := ui_focus == rawptr(&runs.field)
	for t, i in runs.targets {
		if t.kind == .Gradle do continue
		rr := rl.Rectangle{x + 8, ry, w - 16, RH - 2}
		hov := rl.CheckCollisionPointRec(m, rr)
		ht := hover_t(ui_id("runtarget", f32(i), 7), hov)
		if i == runs.hl && !field_focused do rrect(rr, 8, alpha(th.accent, 0.16))
		else if ht > 0 do rrect(rr, 8, alpha(th.surface_hi, ht))
		ic, icol := target_icon(t)
		ty := rr.y + (rr.height - app.lh) / 2
		text(ic, rr.x + 10, ty, icol)
		nx := text(t.label, rr.x + 12 + app.cw * 2, ty, th.text)
		kx := text(target_kind_name(t), nx + 10, ty, th.subtext)
		room := rr.x + rr.width - 30 - (kx + 16)
		cmd := clip_end(target_run_task(t), room)
		if room > app.cw * 4 do text(cmd, rr.x + rr.width - 30 - text_w(cmd), ty, th.dim)
		if i == runs.sel do text(IC_CHECK, rr.x + rr.width - 22, ty, th.accent)
		if hov {
			rl.SetMouseCursor(.POINTING_HAND)
			if rl.IsMouseButtonPressed(.LEFT) do clicked = i
		}
		ry += RH
	}
	if fixed == 0 {
		text("No Android / Desktop module found", x + 18, ry + 4, th.dim)
		ry += RH
	}
	rect(x + 12, ry + 4, w - 24, 1, th.border)
	ry += 12
	gi := -1
	for t, i in runs.targets do if t.kind == .Gradle do gi = i
	text(IC_GRADLE, x + 18, ry + 2, th.cyan)
	text("Gradle task", x + 18 + app.cw * 2, ry + 2, th.subtext)
	if gi >= 0 && gi == runs.sel do text(IC_CHECK, x + w - 30, ry + 2, th.accent)
	ry += app.lh + 6
	// the field reads input through hit()/key_pressed(), which a modal blocks: lift it here
	ui_modal = false
	ev := ui_field(&runs.field, {x + 14, ry, w - 28, 34}, ":desktopApp:run, test, …")
	ui_modal = true
	if .Enter in ev {
		if i := runs_add_task(field_text(&runs.field)); i >= 0 {
			runs_select(i)
			runs_close()
			drain_chars()
			return
		}
	}
	field_focused = ui_focus == rawptr(&runs.field)
	if !field_focused {
		hit_ :: proc(k: rl.KeyboardKey) -> bool {return rl.IsKeyPressed(k) || rl.IsKeyPressedRepeat(k)}
		if hit_(.DOWN) && n > 0 do for k in 1 ..= n {
			j := (runs.hl + k) % n
			if runs.targets[j].kind != .Gradle {runs.hl = j;break}
		}
		if hit_(.UP) && n > 0 do for k in 1 ..= n {
			j := (runs.hl + n * 2 - k) % n
			if runs.targets[j].kind != .Gradle {runs.hl = j;break}
		}
		if rl.IsKeyPressed(.TAB) do ui_focus = rawptr(&runs.field)
		if (rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER)) && runs.hl >= 0 && runs.hl < n && runs.targets[runs.hl].kind != .Gradle do clicked = runs.hl
		drain_chars()
	}
	if rl.IsKeyPressed(.ESCAPE) {
		runs_close()
		return
	}
	if runs.fresh {
		runs.fresh = false
	} else if clicked >= 0 {
		runs_select(clicked)
		runs_close()
	} else if rl.IsMouseButtonPressed(.LEFT) && !rl.CheckCollisionPointRec(m, card) {
		runs_close()
	}
}

// ---- Kotlin Multiplatform source sets ---------------------------------------------------

Source_Set_Style :: struct {
	icon:  string,
	color: rl.Color,
	tag:   string, // short platform label ("common", "Android", "iOS", …)
	test:  bool,
}

// commonMain, androidMain, iosMain, jvmMain, desktopMain, wasmJsMain, commonTest,
// androidUnitTest, …: a "<platform>Main" / "<platform>…Test" folder name. Plain Android
// "main" / "test" are not KMP source sets and return ok=false.
source_set_style :: proc(name: string) -> (st: Source_Set_Style, ok: bool) {
	base := ""
	if strings.has_suffix(name, "Main") && len(name) > 4 {
		base = name[:len(name) - 4]
	} else if strings.has_suffix(name, "Test") && len(name) > 4 {
		st.test = true
		base = name[:len(name) - 4]
		for suf in ([]string{"Unit", "Instrumented", "Host", "Device", "Integration"}) {
			if strings.has_suffix(base, suf) && len(base) > len(suf) {
				base = base[:len(base) - len(suf)]
				break
			}
		}
	} else {
		return {}, false
	}
	for c in transmute([]u8)base do if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') do return {}, false
	if base[0] < 'a' || base[0] > 'z' do return {}, false
	low := strings.to_lower(base, context.temp_allocator)
	switch {
	case low == "common":
		st.icon, st.color, st.tag = IC_SHARE, th.purple, "common"
	case low == "android":
		st.icon, st.color, st.tag = IC_ANDROID, th.green, "Android"
	case strings.has_prefix(low, "ios"):
		st.icon, st.color, st.tag = IC_APPLE, th.text, "iOS"
	case strings.has_prefix(low, "apple") || strings.has_prefix(low, "macos") || strings.has_prefix(low, "tvos") || strings.has_prefix(low, "watchos") || strings.has_prefix(low, "darwin"):
		st.icon, st.color, st.tag = IC_APPLE, th.text, "Apple"
	case low == "jvm" || low == "desktop":
		st.icon, st.color, st.tag = IC_DESKTOP, th.orange, low == "jvm" ? "JVM" : "Desktop"
	case strings.has_prefix(low, "wasm"):
		st.icon, st.color, st.tag = IC_GLOBE, th.yellow, "Wasm"
	case low == "js" || low == "web" || low == "browser":
		st.icon, st.color, st.tag = IC_GLOBE, th.yellow, "Web"
	case low == "native" || strings.has_prefix(low, "linux") || strings.has_prefix(low, "mingw") || strings.has_prefix(low, "posix"):
		st.icon, st.color, st.tag = IC_CHIP, th.cyan, "Native"
	case:
		st.icon, st.color, st.tag = IC_LAYERS, th.blue, base
	}
	if st.test {
		st.icon = IC_FLASK
		st.tag = fmt.tprintf("%s test", st.tag)
	}
	return st, true
}

// Module directory and source set of a file under <module>/src/<set>/…; set "" if none.
source_set_of :: proc(path: string) -> (module, set: string) {
	rel := path
	if app.root != "" && strings.has_prefix(path, app.root) do rel = strings.trim_left(path[len(app.root):], "/")
	i := strings.last_index(rel, "/src/")
	start := 0
	if i < 0 {
		if !strings.has_prefix(rel, "src/") do return "", ""
		i = -1
		start = 4
	} else {
		start = i + 5
	}
	rest := rel[start:]
	sl := strings.index_byte(rest, '/')
	if sl <= 0 do return "", ""
	return i < 0 ? "" : rel[:i], rest[:sl]
}
