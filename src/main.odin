package studio

// Kotlin Studio — a lightweight Android/Kotlin IDE in Odin.
// Layout follows Android Studio: toolbar, Project tool window (left),
// editor tabs (center), bottom tool windows (Problems / Build / Logcat), status bar.
// kun (kun.odin) is the engine behind it: language server, Run / Apply Changes, new projects.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"
import rl "libs:raylib"

// ---- state --------------------------------------------------------------------

Node :: struct {
	name, path: string,
	is_dir:     bool,
	open:       bool,
	loaded:     bool,
	children:   [dynamic]^Node,
}

Edit :: struct {
	uri:        string,
	start, end: Pos, // LSP (UTF-16) positions
	text:       string,
}

Pop_Kind :: enum {
	None,
	Completion,
	Actions,
}

Pop_Item :: struct {
	label, detail, insert, filter: string,
	kind:                          int, // LSP CompletionItemKind
	has_range:                     bool,
	range_start:                   Pos, // UTF-16
	edits:                         [dynamic]Edit,
}

Popup :: struct {
	kind:    Pop_Kind,
	items:   [dynamic]Pop_Item,
	visible: [dynamic]int,
	sel:     int,
	top:     int,
	req:     int,
	at:      Pos,
}

Bottom :: enum {
	Problems,
	Build,
	Logcat,
}

App :: struct {
	root:          string,
	font:          rl.Font,
	fs, cw, lh:    f32,
	tree:          ^Node,
	tree_scroll:   f32,
	tree_w:        f32,
	bufs:          [dynamic]^Buffer,
	active:        int,
	lsp:           Lsp,
	kun:           string, // the kun binary, "" = not found
	lsp_cmd:       []string,
	legend:        [dynamic]string,
	diags:         map[string][dynamic]Diag, // uri -> diagnostics
	build:         Runner,
	logcat:        Runner,
	bottom:        Bottom,
	bottom_h:      f32,
	bottom_scroll: f32,
	pop:           Popup,
	hover_text:    string,
	hover_at:      rl.Vector2,
	hover_req:     int,
	hover_sent:    bool,
	mouse_last:    rl.Vector2,
	mouse_still:   f64,
	status:        string,
	status_time:   f64,
	progress:      string,
	selecting:     bool,
	find_open:     bool,
	find_query:    [dynamic]u8,
	sem_req:       map[int]string, // request id -> uri
	editor_rect:   rl.Rectangle,
	text_left:     f32,
	app_id:        string,
	vim:           Vim,
	screen:        Screen,
}

app: App

// A no-op handler (not SIG_IGN, which children would inherit across exec): a write to a
// dead language server / kun / adb pipe then fails with EPIPE instead of killing the IDE.
@(private = "file")
on_sigpipe :: proc "c" (_: posix.Signal) {}

// Ctrl+C in the terminal / kill: leave through the normal shutdown, which stops the LSP,
// the device mirror and headless emulators.
@(private = "file")
quit_signal: bool
@(private = "file")
on_quit :: proc "c" (_: posix.Signal) {quit_signal = true}

main :: proc() {
	posix.signal(.SIGPIPE, on_sigpipe)
	// STUDIO_VIMTEST=1 runs the vim engine self-test headlessly and exits
	if _, ok := os.lookup_env("STUDIO_VIMTEST", context.temp_allocator); ok {
		os.exit(vim_selftest() ? 0 : 1)
	}
	// STUDIO_UITEST=1 runs the wizard/welcome logic self-test headlessly and exits
	if _, ok := os.lookup_env("STUDIO_UITEST", context.temp_allocator); ok {
		os.exit(ui_selftest() ? 0 : 1)
	}
	// STUDIO_NEWPROJECT="Name|pkg|compose|views|none|minsdk|location" generates a project headlessly and exits
	if v, ok := os.lookup_env("STUDIO_NEWPROJECT", context.temp_allocator); ok do os.exit(headless_new_project(v))
	// STUDIO_LISTTARGETS=<dir> prints the detected run targets of a project and exits
	if v, ok := os.lookup_env("STUDIO_LISTTARGETS", context.temp_allocator); ok {
		for t in detect_run_targets(v) do fmt.printfln("%-8v %-24s build=%s run=%s%s", t.kind, t.module, target_build_task(t), target_run_task(t), t.app_id != "" ? fmt.tprintf(" id=%s", t.app_id) : "")
		os.exit(0)
	}
	vim_init()
	theme_load()
	root := len(os.args) > 1 ? os.args[1] : ""
	_, want_wizard := os.lookup_env("STUDIO_WIZARD", context.temp_allocator)
	if root == "" && !want_wizard {
		// no project argument: the welcome screen (STUDIO_OPEN keeps the old "open cwd" behaviour for smoke tests)
		if _, ok := os.lookup_env("STUDIO_OPEN", context.temp_allocator); ok {
			root, _ = os.get_working_directory(context.allocator)
		}
	}
	app.tree_w = 260
	app.bottom_h = 200
	app.active = -1
	app.build.title = "Build"
	app.logcat.title = "Logcat"

	flags := rl.ConfigFlags{.WINDOW_RESIZABLE, .MSAA_4X_HINT, .VSYNC_HINT}
	if _, ok := os.lookup_env("STUDIO_NOVSYNC", context.temp_allocator); ok do flags -= {.VSYNC_HINT} // benchmarks
	rl.SetConfigFlags(flags)
	rl.SetTraceLogLevel(.WARNING)
	win := [2]i32{1400, 860}
	if v, ok := os.lookup_env("STUDIO_SIZE", context.temp_allocator); ok { 	// "956x860" (layout tests)
		if i := strings.index_byte(v, 'x'); i > 0 do win = {i32(strconv_atoi(v[:i])), i32(strconv_atoi(v[i + 1:]))}
	}
	rl.InitWindow(win.x, win.y, "Kotlin Studio")
	rl.SetExitKey(.KEY_NULL)
	load_font(17)
	app.kun = kun_find()
	app.lsp_cmd = lsp_command(app.kun)
	// a directory that is not a Gradle project (e.g. launched at $HOME) shows the
	// Welcome screen with that directory pre-filled instead of indexing it
	_, smoke_open := os.lookup_env("STUDIO_OPEN", context.temp_allocator) // smoke tests may open any directory
	if root != "" && os.is_directory(root) && ((!is_gradle_project(root) && !smoke_open) || is_too_broad(root)) {
		welcome_open()
		abs, err := filepath.abs(root, context.temp_allocator)
		if err != nil do abs = root
		field_set(&welcome.path, strings.concatenate({strings.trim_right(abs, "/"), "/"}, context.temp_allocator))
		welcome.notice = is_too_broad(abs) ? "Opened in the home directory — select a project or create a new one" : "This folder is not a Gradle project — press Enter to open it anyway"
		root = ""
	}
	if root != "" && open_project(root) {
	} else {
		if app.screen != .Welcome do welcome_open()
		if want_wizard do wizard_open()
	}

	_, smoke := os.lookup_env("STUDIO_SHOT", context.temp_allocator)
	first_frame_done := false
	bench_scroll, _ := os.lookup_env("STUDIO_SCROLL", context.temp_allocator)
	draw_total, cpu_total: f64
	draw_frames: int
	idle := Idle_Tracker{last_activity = rl.GetTime(), last_draw = -1e9}
	posix.signal(.SIGINT, on_quit)
	posix.signal(.SIGTERM, on_quit)
	for !rl.WindowShouldClose() && !quit_signal {
		now := rl.GetTime()
		lsp_got := handle_lsp(now)
		sync_buffers(now)
		hr_tick()
		mir_new := mirror_tick(now)
		wiz_new := wizard_tick()
		redraw := idle_check(&idle, now, lsp_got || mir_new || wiz_new) || smoke || anim_busy
		ui_modal = picker.open || runs.open
		if picker.open {
			picker_input()
		} else if runs.open {
			// the run-target dropdown handles its own keys while drawing
		} else if theme_shortcut() {
			picker_open()
			drain_chars()
			redraw = true
		} else if app.screen == .Project {
			handle_input(now)
		}
		if !redraw {
			// Nothing to show: skip drawing entirely and sleep. The wait is short
			// right after activity (clicks/keys are never missed) and longer when
			// the editor has been untouched for a while.
			rl.PollInputEvents()
			quiet := now - idle.last_activity
			time.sleep(quiet < 2 ? 8 * time.Millisecond : quiet < 10 ? 30 * time.Millisecond : 50 * time.Millisecond)
			if smoke_test(rl.GetTime()) do break
			continue
		}
		idle.last_draw = now
		fake_press = false
		if smoke do smoke_click(now)
		if bench_scroll != "" do if b := cur_buf(); b != nil do b.scroll_line = f32((int(b.scroll_line) + 7) % max(1, len(b.lines) - 40)) // STUDIO_SCROLL=1 benchmark
		anim_frame_begin(now)
		rl.BeginDrawing()
		rl.ClearBackground(th.bg)
		switch app.screen {
		case .Project:
			draw_ui(now)
		case .Welcome:
			draw_welcome(now)
		case .Wizard:
			draw_wizard(now)
		}
		if app.screen == .Project do draw_run_menu()
		else do runs.open = false
		draw_picker()
		draw_tooltip()
		cpu_total += rl.GetTime() - now
		rl.EndDrawing()
		// characters nobody consumed this frame (no focused field, a combo/checkbox has
		// focus, …) are dropped like raylib's own per-frame queue, so they cannot surface
		// later in whatever field or buffer gets focus next
		clear(&char_stash)
		free_all(context.temp_allocator)
		draw_total += rl.GetTime() - now
		draw_frames += 1
		if !first_frame_done {
			first_frame_done = true
			// STUDIO_TIMING=1 prints the wall-clock time of the first frame (unix ms) for startup measurements
			if _, ok := os.lookup_env("STUDIO_TIMING", context.temp_allocator); ok {
				fmt.eprintfln("first-frame-unix-ms %d", time.to_unix_nanoseconds(time.now()) / 1_000_000)
			}
		}
		if smoke_test(now) do break
		// cap at ~60 fps even if vsync is unavailable (no busy loop)
		if spent := rl.GetTime() - now; spent < 1.0 / 60 do time.sleep(time.Duration((1.0 / 60 - spent) * f64(time.Second)))
	}
	if _, ok := os.lookup_env("STUDIO_TIMING", context.temp_allocator); ok && draw_frames > 0 {
		fmt.eprintfln("frames %d, avg frame (draw+present) %.2f ms, draw calls only %.2f ms", draw_frames, draw_total / f64(draw_frames) * 1000, cpu_total / f64(draw_frames) * 1000)
	}
	if _, ok := os.lookup_env("STUDIO_TIMING", context.temp_allocator); ok do fmt.eprintfln("device frames %d", mirror_frames())
	runner_stop(&app.build)
	runner_stop(&app.logcat)
	hr_reset()
	mirror_shutdown()
	lsp_shutdown(&app.lsp) // also kills a server already marked dead (e.g. hung after a broken pipe)
	rl.CloseWindow()
	hr_shutdown() // kun may need a moment to stop Gradle
}

// Switches the IDE to another project: saves and closes everything, restarts the LSP
// with the new root, rebuilds the tree and updates the window title.
open_project :: proc(root_in: string) -> bool {
	root := root_in
	if !strings.has_prefix(root, "/") {
		abs, err := filepath.abs(root, context.allocator)
		if err != nil do abs = root
		root = abs
	}
	root = strings.trim_right(root, "/")
	if root == "" || !os.is_directory(root) {
		set_status(fmt.tprintf("Project folder not found: %s", root_in))
		return false
	}
	root = strings.clone(root)
	if app.tree != nil {
		save_all()
		for r in ([]^Runner{&app.build, &app.logcat}) {
			runner_stop(r)
			for i := 0; i < 300 && r.running; i += 1 do time.sleep(10 * time.Millisecond)
		}
		runner_clear(&app.build)
		runner_clear(&app.logcat)
	}
	hr_reset()
	lsp_shutdown(&app.lsp)
	for b in app.bufs {
		delete(b.uri)
		delete(b.path)
	}
	clear(&app.bufs)
	app.active = -1
	app.selecting = false
	pop_clear()
	app.pop.kind = .None
	for k, v in app.diags {
		for d in v {
			delete(d.message)
			delete(d.code)
		}
		delete(v)
	}
	clear(&app.diags)
	clear(&app.sem_req)
	for l in app.legend do delete(l)
	clear(&app.legend)
	delete(app.hover_text)
	app.hover_text = ""
	app.find_open = false
	app.progress = ""
	app.tree_scroll = 0

	app.root = root
	welcome.notice = ""
	app.app_id = find_application_id(root)
	mirror_init()
	runs_load(root) // run targets (may replace app_id with the selected Android module's)
	app.tree = new(Node)
	app.tree.name = root[strings.last_index_byte(root, '/') + 1:]
	app.tree.path = root
	app.tree.is_dir = true
	app.tree.open = true
	tree_load(app.tree)

	if lsp_start(&app.lsp, app.lsp_cmd, root) {
		set_status("Starting the language server…")
	} else {
		set_status("No language server: " + KUN_MISSING)
	}
	rl.SetWindowTitle(fmt.ctprintf("Kotlin Studio — %s", root))
	recent_add(root)
	app.screen = .Project
	ui_focus = nil
	return true
}

// STUDIO_NEWPROJECT="Name|pkg|template|minsdk|location" (template: compose, views, none,
// kmp = Kotlin Multiplatform with Compose UI in commonMain, kmp-plain = KMP without Compose).
headless_new_project :: proc(v: string) -> int {
	parts := strings.split(v, "|", context.temp_allocator)
	if len(parts) != 5 {
		fmt.eprintln("STUDIO_NEWPROJECT format: Name|pkg|template|minsdk|location")
		return 2
	}
	spec := Project_Spec {
		name     = parts[0],
		pkg      = parts[1],
		min_sdk  = strconv_atoi(parts[3]),
		location = strings.trim_right(expand_home(parts[4]), "/"),
	}
	switch strings.to_lower(parts[2], context.temp_allocator) {
	case "compose", "empty activity":
		spec.template = .Compose
	case "views", "empty views activity":
		spec.template = .Views
	case "none", "no activity":
		spec.template = .None
	case "kmp", "kotlin multiplatform":
		spec.template = .Kmp
		spec.compose_ui = true
	case "kmp-plain":
		spec.template = .Kmp
	case:
		fmt.eprintfln("unknown template '%s'", parts[2])
		return 2
	}
	if e := validate_name(spec.name); e != "" {
		fmt.eprintln(e)
		return 1
	}
	if e := validate_package(spec.pkg); e != "" {
		fmt.eprintln(e)
		return 1
	}
	if e := validate_location(spec.location); e != "" {
		fmt.eprintln(e)
		return 1
	}
	if e := kun_new(kun_find(), spec); e != "" {
		fmt.eprintln(e)
		return 1
	}
	fmt.printfln("generated %s", spec.location)
	return 0
}

// STUDIO_OPEN=<file> opens a file at start; STUDIO_SHOT=<png> takes a screenshot
// after a few seconds and exits (used for headless smoke tests).
smoke_test :: proc(now: f64) -> bool {
	@(static) opened: bool
	@(static) step: int
	if !opened {
		opened = true
		if p, ok := os.lookup_env("STUDIO_OPEN", context.temp_allocator); ok && app.screen == .Project {
			if b := open_file(p); b != nil {
				if l, ok2 := os.lookup_env("STUDIO_LINE", context.temp_allocator); ok2 {
					b.cur = clamp_pos(b, {strconv_atoi(l) - 1, 0})
					b.cur.col = len(b.lines[b.cur.line])
					center_cursor(b)
				}
			}
		}
	}
	shot, ok := os.lookup_env("STUDIO_SHOT", context.temp_allocator)
	if !ok do return false
	@(static) extra_done: bool
	if !extra_done && app.screen == .Project && now > 1.0 {
		extra_done = true
		// STUDIO_EXPAND="shared/src,androidApp/src/main" opens those folders in the tree (screenshots)
		if v, k := os.lookup_env("STUDIO_EXPAND", context.temp_allocator); k {
			for rel in strings.split(v, ",", context.temp_allocator) do tree_reveal(fmt.tprintf("%s/%s", app.root, strings.trim_space(rel)))
		}
		// STUDIO_RUN_MENU=1 opens the run-target dropdown under its toolbar button
		if _, k := os.lookup_env("STUDIO_RUN_MENU", context.temp_allocator); k do runs_open(runs.btn.x, runs.btn.y + runs.btn.height + 4)
		// STUDIO_ACTION=build|run presses Build / Run for the selected target
		if v, k := os.lookup_env("STUDIO_ACTION", context.temp_allocator); k {
			if v == "build" do do_build()
			if v == "run" do do_run()
			if v == "device" do mirror_open()
		}
	}
	// STUDIO_HRTEST drives Run + Apply Changes end to end (hotreload.odin)
	if spec, k := os.lookup_env("STUDIO_HRTEST", context.temp_allocator); k && app.screen == .Project do return hr_selftest_step(now, spec, shot)
	// STUDIO_WELCOME_TYPE=<text> fills the welcome path field, STUDIO_WELCOME_TAB=1 then presses Tab (screenshots)
	if step == 0 && now > 1.5 && app.screen == .Welcome {
		if v, k := os.lookup_env("STUDIO_WELCOME_TYPE", context.temp_allocator); k {
			step = 2
			field_set(&welcome.path, v)
			if _, t := os.lookup_env("STUDIO_WELCOME_TAB", context.temp_allocator); t do welcome_tab()
			// STUDIO_WELCOME_OPEN=1 presses Enter in the field (switches the project at runtime)
			if _, t := os.lookup_env("STUDIO_WELCOME_OPEN", context.temp_allocator); t do welcome_try_open()
		}
	}
	// STUDIO_SWITCH_TO=<dir> switches project at runtime while one is open (tests LSP restart / tree reset)
	if step == 0 && now > 2.0 && app.screen == .Project {
		if v, k := os.lookup_env("STUDIO_SWITCH_TO", context.temp_allocator); k {
			step = 4
			open_project(v)
		}
	}
	// STUDIO_THEMEPICK=1 opens the theme picker (screenshots)
	if now > 1.5 && !picker.open && step != 9 {
		if _, k := os.lookup_env("STUDIO_THEMEPICK", context.temp_allocator); k {
			picker_open()
			step = 9
		}
	}
	// STUDIO_WIZARD_FINISH=1 presses Finish in the wizard form (generate + open + build)
	if step == 0 && now > 1.5 && app.screen == .Wizard {
		if _, k := os.lookup_env("STUDIO_WIZARD_FINISH", context.temp_allocator); k {
			step = 3
			wizard_finish()
		}
	}
	b := cur_buf()
	// at 2.5s ask for completion at the cursor (exercises the popup)
	if step == 0 && now > 2.5 && b != nil {
		step = 1
		// STUDIO_TYPE="<text>" types text at the cursor first (a literal backslash-n = newline; never saved)
		if v, c := os.lookup_env("STUDIO_TYPE", context.temp_allocator); c {
			t, _ := strings.replace_all(v, "\\n", "\n", context.temp_allocator)
			insert_text(b, t)
			mark_changed(b, now)
		}
		if _, c := os.lookup_env("STUDIO_COMPLETE", context.temp_allocator); c do request_completion(b)
		if _, c := os.lookup_env("STUDIO_HOVER", context.temp_allocator); c do request_hover(b)
		// STUDIO_VIMKEYS="viw" feeds keys to the vim engine (enables vim mode for this run)
		if keys, k := os.lookup_env("STUDIO_VIMKEYS", context.temp_allocator); k {
			app.vim.enabled = true
			for r in vim_parse_keys(keys) do vim_feed(b, r, now)
		}
	}
	shot_at := 4.5
	if v, ok2 := os.lookup_env("STUDIO_SHOT_AT", context.temp_allocator); ok2 do shot_at = f64(max(1, strconv_atoi(v)))
	if now > shot_at {
		rl.TakeScreenshot(strings.clone_to_cstring(shot, context.temp_allocator))
		return true
	}
	return false
}

// STUDIO_CLICK="x,y[@seconds][;x,y@seconds…]" injects left clicks (default at 2 s); needs STUDIO_SHOT.
smoke_click :: proc(now: f64) {
	@(static) done: int
	v, ok := os.lookup_env("STUDIO_CLICK", context.temp_allocator)
	if !ok do return
	list := strings.split(v, ";", context.temp_allocator)
	if done >= len(list) do return
	spec, at := list[done], 2.0
	if i := strings.index_byte(spec, '@'); i >= 0 {
		at = f64(strconv_atoi(spec[i + 1:]))
		spec = spec[:i]
	}
	c := strings.index_byte(spec, ',')
	if c < 0 || now < at do return
	fake_mouse = {f32(strconv_atoi(spec[:c])), f32(strconv_atoi(spec[c + 1:]))}
	fake_press = true
	done += 1
}

load_font :: proc(size: i32) {
	cps := make([dynamic]rune, context.temp_allocator)
	for r in rune(32) ..= 126 do append(&cps, r)
	for r in rune(160) ..= 383 do append(&cps, r) // Latin-1 + Extended-A (ç ğ ı ö ş ü)
	append(&cps, 399, 601) // Ə ə
	for r in rune(0x400) ..= 0x4FF do append(&cps, r) // Cyrillic
	append(&cps, ..ICON_CODEPOINTS)
	append(&cps, 0x26A1, 0x2192, 0xF01E, 0x25B8, 0x25BE, 0x2022, 0x2014, 0x2026, 0x25B6, 0x25A0, 0xF00C, 0xF00D, 0xF057, 0xF071, 0x26A0, 0x25CF, 0x2193, 0x2191, 0x21E7, 0x203A)
	path := "/usr/share/fonts/TTF/JetBrainsMonoNerdFontMono-Regular.ttf"
	if v, ok := os.lookup_env("STUDIO_FONT", context.temp_allocator); ok do path = v
	if os.exists(path) {
		app.font = rl.LoadFontEx(fmt.ctprintf("%s", path), size * 2, raw_data(cps), i32(len(cps)))
		rl.SetTextureFilter(app.font.texture, .BILINEAR)
	} else {
		app.font = rl.GetFontDefault()
	}
	app.fs = f32(size)
	app.cw = rl.MeasureTextEx(app.font, "M", app.fs, 0).x
	app.lh = f32(size) + 5
}

set_status :: proc(s: string) {
	delete(app.status)
	app.status = strings.clone(s)
	app.status_time = rl.GetTime()
}

cur_buf :: proc() -> ^Buffer {
	if app.active < 0 || app.active >= len(app.bufs) do return nil
	return app.bufs[app.active]
}

// ---- project tree ----------------------------------------------------------------

SKIP_DIRS :: []string{".git", ".gradle", "build", ".idea", ".kotlin", "node_modules", ".cxx"}

tree_load :: proc(n: ^Node) {
	if n.loaded do return
	n.loaded = true
	infos, err := os.read_all_directory_by_path(n.path, context.temp_allocator)
	if err != nil do return
	for fi in infos {
		if fi.name == "." || fi.name == ".." do continue
		is_dir := fi.type == .Directory
		if is_dir && slice.contains(SKIP_DIRS, fi.name) do continue
		c := new(Node)
		c.name = strings.clone(fi.name)
		c.path = strings.concatenate({n.path, "/", fi.name})
		c.is_dir = is_dir
		append(&n.children, c)
	}
	slice.sort_by(n.children[:], proc(a, b: ^Node) -> bool {
		if a.is_dir != b.is_dir do return a.is_dir
		return strings.compare(strings.to_lower(a.name, context.temp_allocator), strings.to_lower(b.name, context.temp_allocator)) < 0
	})
}

// Opens every folder from the root down to `path` (a directory) in the project tree.
tree_reveal :: proc(path: string) {
	n := app.tree
	if n == nil || !strings.has_prefix(path, n.path) do return
	n.open = true
	for {
		tree_load(n)
		next: ^Node
		for c in n.children {
			if c.is_dir && (path == c.path || strings.has_prefix(path, strings.concatenate({c.path, "/"}, context.temp_allocator))) do next = c
		}
		if next == nil do return
		next.open = true
		n = next
		if n.path == path do return
	}
}

Row :: struct {
	n:     ^Node,
	depth: int,
}

tree_rows :: proc(n: ^Node, depth: int, out: ^[dynamic]Row) {
	append(out, Row{n, depth})
	if n.is_dir && n.open {
		tree_load(n)
		for c in n.children do tree_rows(c, depth + 1, out)
	}
}

// ---- buffers / LSP document sync -------------------------------------------------

open_file :: proc(path: string) -> ^Buffer {
	for b, i in app.bufs {
		if b.path == path {
			app.active = i
			return b
		}
	}
	b, ok := buffer_load(path)
	if !ok {
		set_status(fmt.tprintf("Could not open: %s", path))
		return nil
	}
	append(&app.bufs, b)
	app.active = len(app.bufs) - 1
	if app.lsp.ready do lsp_did_open(b)
	return b
}

is_kotlin :: proc(b: ^Buffer) -> bool {
	return strings.has_suffix(b.path, ".kt") || strings.has_suffix(b.path, ".kts")
}

lsp_did_open :: proc(b: ^Buffer) {
	if !is_kotlin(b) || b.binary do return
	lang := "kotlin"
	lsp_notify(
		&app.lsp,
		"textDocument/didOpen",
		fmt.tprintf(
			`{{"textDocument":{{"uri":%s,"languageId":%s,"version":%d,"text":%s}}}}`,
			jstr(b.uri),
			jstr(lang),
			b.version,
			jstr(buffer_text(b, context.temp_allocator)),
		),
	)
	b.opened = true
	request_semantic(b)
}

request_semantic :: proc(b: ^Buffer) {
	id := lsp_request(&app.lsp, "textDocument/semanticTokens/full", fmt.tprintf(`{{"textDocument":{{"uri":%s}}}}`, jstr(b.uri)))
	app.sem_req[id] = b.uri
}

close_buffer :: proc(i: int) {
	b := app.bufs[i]
	if b.opened do lsp_notify(&app.lsp, "textDocument/didClose", fmt.tprintf(`{{"textDocument":{{"uri":%s}}}}`, jstr(b.uri)))
	ordered_remove(&app.bufs, i)
	if app.active >= len(app.bufs) do app.active = len(app.bufs) - 1
	app.pop.kind = .None
}

sync_buffers :: proc(now: f64) {
	if !app.lsp.ready do return
	for b in app.bufs {
		if !b.needs_sync || !b.opened || now - b.last_edit < 0.12 do continue
		b.needs_sync = false
		lsp_notify(
			&app.lsp,
			"textDocument/didChange",
			fmt.tprintf(
				`{{"textDocument":{{"uri":%s,"version":%d}},"contentChanges":[{{"text":%s}}]}}`,
				jstr(b.uri),
				b.version,
				jstr(buffer_text(b, context.temp_allocator)),
			),
		)
		request_semantic(b)
	}
}

find_buf_by_uri :: proc(uri: string) -> ^Buffer {
	for b in app.bufs do if b.uri == uri do return b
	return nil
}

lsp_pos :: proc(b: ^Buffer, p: Pos) -> string {
	return fmt.tprintf(`{{"line":%d,"character":%d}}`, p.line, col_to_utf16(b, p.line, p.col))
}

doc_pos_params :: proc(b: ^Buffer, p: Pos) -> string {
	return fmt.tprintf(`{{"textDocument":{{"uri":%s}},"position":%s}}`, jstr(b.uri), lsp_pos(b, p))
}

// Saves dirty buffers; true if a Kotlin/Java source was written (hot reload trigger).
save_all :: proc() -> (wrote_code: bool) {
	for b in app.bufs {
		if b.dirty {
			if buffer_save(b) && is_code_file(b.path) do wrote_code = true
			if b.opened do lsp_notify(&app.lsp, "textDocument/didSave", fmt.tprintf(`{{"textDocument":{{"uri":%s}}}}`, jstr(b.uri)))
		}
	}
	return
}

// ---- LSP message handling --------------------------------------------------------

parse_pos :: proc(v: json.Value) -> Pos {
	return {jint(jget(v, "line")), jint(jget(v, "character"))}
}

parse_text_edits :: proc(uri: string, arr: json.Array, out: ^[dynamic]Edit) {
	for e in arr {
		append(
			out,
			Edit {
				uri = strings.clone(uri),
				start = parse_pos(jget(e, "range", "start")),
				end = parse_pos(jget(e, "range", "end")),
				text = strings.clone(jstring(jget(e, "newText"))),
			},
		)
	}
}

parse_workspace_edit :: proc(we: json.Value, out: ^[dynamic]Edit) {
	if ch, ok := jget(we, "changes").(json.Object); ok {
		for uri, arr in ch do parse_text_edits(uri, jarr(arr), out)
	}
	for dc in jarr(jget(we, "documentChanges")) {
		parse_text_edits(jstring(jget(dc, "textDocument", "uri")), jarr(jget(dc, "edits")), out)
	}
}

handle_lsp :: proc(now: f64) -> (got: bool) {
	msgs := lsp_poll(&app.lsp)
	got = len(msgs) > 0
	defer {
		for m in msgs do json.destroy_value(m)
		delete(msgs)
	}
	for m in msgs {
		method := jstring(jget(m, "method"))
		id_v := jget(m, "id")
		if method != "" && id_v != nil {
			// server -> client request
			switch method {
			case "workspace/configuration":
				n := len(jarr(jget(m, "params", "items")))
				parts := make([]string, n, context.temp_allocator)
				for i in 0 ..< n do parts[i] = "null"
				lsp_respond(&app.lsp, id_v, fmt.tprintf("[%s]", strings.join(parts, ",", context.temp_allocator)))
			case:
				lsp_respond(&app.lsp, id_v, "null")
			}
			continue
		}
		if method != "" {
			handle_notification(method, jget(m, "params"))
			continue
		}
		id := jint(id_v)
		if uri, ok := app.sem_req[id]; ok {
			delete_key(&app.sem_req, id)
			handle_semantic(uri, jget(m, "result"))
			delete_key(&app.lsp.pending, id)
			continue
		}
		req, ok := app.lsp.pending[id]
		if !ok do continue
		delete_key(&app.lsp.pending, id)
		if errv := jget(m, "error"); errv != nil {
			if req != "textDocument/hover" do set_status(fmt.tprintf("LSP %s: %s", req, jstring(jget(errv, "message"))))
			continue
		}
		res := jget(m, "result")
		switch req {
		case "initialize":
			for t in jarr(jget(res, "capabilities", "semanticTokensProvider", "legend", "tokenTypes")) {
				append(&app.legend, strings.clone(jstring(t)))
			}
			lsp_notify(&app.lsp, "initialized", "{}")
			app.lsp.ready = true
			app.lsp.name = strings.clone(fmt.tprintf("%s %s", jstring(jget(res, "serverInfo", "name")), jstring(jget(res, "serverInfo", "version"))))
			set_status(fmt.tprintf("LSP ready: %s", app.lsp.name))
			for b in app.bufs do lsp_did_open(b)
		case "textDocument/completion":
			if id == app.pop.req do handle_completion(res)
		case "textDocument/codeAction":
			if id == app.pop.req do handle_code_actions(res)
		case "textDocument/hover":
			if id == app.hover_req do handle_hover(res)
		case "textDocument/definition":
			handle_definition(res)
		case "textDocument/formatting":
			if b := cur_buf(); b != nil {
				edits: [dynamic]Edit
				parse_text_edits(b.uri, jarr(res), &edits)
				apply_edits(edits[:], now)
				set_status(len(edits) > 0 ? "Code reformatted" : "Format: no changes")
			}
		case "shutdown":
		}
	}
	return
}

handle_notification :: proc(method: string, p: json.Value) {
	switch method {
	case "textDocument/publishDiagnostics":
		uri := jstring(jget(p, "uri"))
		list := app.diags[uri] or_else {}
		for d in list {
			delete(d.message)
			delete(d.code)
		}
		clear(&list)
		for d in jarr(jget(p, "diagnostics")) {
			code := ""
			#partial switch c in jget(d, "code") {
			case json.String:
				code = c
			case json.Integer:
				code = fmt.tprint(c)
			}
			append(
				&list,
				Diag {
					start = parse_pos(jget(d, "range", "start")),
					end = parse_pos(jget(d, "range", "end")),
					severity = max(1, jint(jget(d, "severity"))),
					message = strings.clone(jstring(jget(d, "message"))),
					code = strings.clone(code),
				},
			)
		}
		if _, exists := app.diags[uri]; !exists do app.diags[strings.clone(uri)] = list
		else do app.diags[uri] = list
	case "window/showMessage", "window/logMessage":
		if method == "window/showMessage" do set_status(jstring(jget(p, "message")))
	case "$/progress":
		v := jget(p, "value")
		kind := jstring(jget(v, "kind"))
		delete(app.progress)
		if kind == "end" {
			app.progress = ""
		} else {
			t := jstring(jget(v, "title"))
			msg := jstring(jget(v, "message"))
			app.progress = strings.clone(strings.trim_space(fmt.tprintf("%s %s", t, msg)))
		}
	}
}

handle_semantic :: proc(uri: string, res: json.Value) {
	b := find_buf_by_uri(uri)
	if b == nil || b.needs_sync do return
	data := jarr(jget(res, "data"))
	clear(&b.sem)
	line, ch := 0, 0
	for i := 0; i + 4 < len(data); i += 5 {
		dl := jint(data[i])
		dc := jint(data[i + 1])
		if dl > 0 {
			line += dl
			ch = dc
		} else {
			ch += dc
		}
		ln := jint(data[i + 2])
		s := utf16_to_col(b, line, ch)
		e := utf16_to_col(b, line, ch + ln)
		append(&b.sem, Sem_Tok{line, s, e - s, jint(data[i + 3])})
	}
}

kind_name :: proc(k: int) -> string {
	switch k {
	case 2:
		return "method"
	case 3:
		return "fun"
	case 4:
		return "ctor"
	case 5:
		return "field"
	case 6:
		return "var"
	case 7:
		return "class"
	case 8:
		return "interface"
	case 9:
		return "module"
	case 10:
		return "prop"
	case 13:
		return "enum"
	case 14:
		return "keyword"
	case 15:
		return "snippet"
	case 20:
		return "enum"
	case 21:
		return "const"
	case 22:
		return "struct"
	case 25:
		return "type"
	}
	return ""
}

handle_completion :: proc(res: json.Value) {
	b := cur_buf()
	if b == nil do return
	items := jarr(res)
	if items == nil do items = jarr(jget(res, "items"))
	pop_clear()
	for it in items {
		pi := Pop_Item {
			label  = strings.clone(jstring(jget(it, "label"))),
			detail = strings.clone(jstring(jget(it, "detail"))),
		}
		pi.kind = jint(jget(it, "kind"))
		if pi.detail == "" do pi.detail = strings.clone(kind_name(pi.kind))
		f := jstring(jget(it, "filterText"))
		pi.filter = strings.clone(f != "" ? f : pi.label)
		if te := jget(it, "textEdit"); te != nil {
			pi.insert = strings.clone(jstring(jget(te, "newText")))
			r := jget(te, "range")
			if r == nil do r = jget(te, "insert")
			pi.has_range = true
			pi.range_start = parse_pos(jget(r, "start"))
		} else {
			t := jstring(jget(it, "insertText"))
			pi.insert = strings.clone(t != "" ? t : pi.label)
		}
		parse_text_edits(b.uri, jarr(jget(it, "additionalTextEdits")), &pi.edits)
		append(&app.pop.items, pi)
	}
	app.pop.kind = len(app.pop.items) > 0 ? .Completion : .None
	app.pop.sel = 0
	app.pop.top = 0
}

handle_code_actions :: proc(res: json.Value) {
	pop_clear()
	for a in jarr(res) {
		pi := Pop_Item {
			label = strings.clone(jstring(jget(a, "title"))),
		}
		pi.detail = strings.clone(jstring(jget(a, "kind")))
		parse_workspace_edit(jget(a, "edit"), &pi.edits)
		if len(pi.edits) == 0 do continue
		append(&app.pop.items, pi)
	}
	if len(app.pop.items) == 0 {
		app.pop.kind = .None
		set_status("No quick fixes here")
		return
	}
	app.pop.kind = .Actions
	app.pop.sel = 0
	app.pop.top = 0
}

handle_hover :: proc(res: json.Value) {
	delete(app.hover_text)
	app.hover_text = ""
	c := jget(res, "contents")
	text := ""
	#partial switch v in c {
	case json.String:
		text = v
	case json.Object:
		text = jstring(jget(c, "value"))
	case json.Array:
		parts := make([dynamic]string, context.temp_allocator)
		for p in v {
			s, ok := p.(json.String)
			if !ok do s = jstring(jget(p, "value"))
			append(&parts, s)
		}
		text = strings.join(parts[:], "\n", context.temp_allocator)
	}
	// strip markdown code fences
	lines := make([dynamic]string, context.temp_allocator)
	for l in strings.split_lines(text, context.temp_allocator) {
		t := strings.trim_space(l)
		if strings.has_prefix(t, "```") || t == "---" || t == "***" do continue
		// light markdown cleanup: *emphasis*, `code`
		if len(t) > 2 && (t[0] == '*' || t[0] == '_') && t[len(t) - 1] == t[0] do t = strings.trim(t, t[:1])
		t, _ = strings.remove_all(t, "`", context.temp_allocator)
		if t == "" && (len(lines) == 0 || lines[len(lines) - 1] == "") do continue // no double blank lines
		append(&lines, len(lines) == 0 ? l : t)
	}
	app.hover_text = strings.clone(strings.trim_space(strings.join(lines[:], "\n", context.temp_allocator)))
}

handle_definition :: proc(res: json.Value) {
	loc := res
	if arr, ok := res.(json.Array); ok {
		if len(arr) == 0 {
			set_status("Definition not found")
			return
		}
		loc = arr[0]
	}
	if loc == nil {
		set_status("Definition not found")
		return
	}
	uri := jstring(jget(loc, "uri"))
	r := jget(loc, "range")
	if uri == "" {
		uri = jstring(jget(loc, "targetUri"))
		r = jget(loc, "targetSelectionRange")
	}
	goto_location(uri, parse_pos(jget(r, "start")))
}

goto_location :: proc(uri: string, p16: Pos) {
	path := uri_to_path(uri)
	if !os.exists(path) {
		set_status(fmt.tprintf("Library source: %s", path))
		return
	}
	b := open_file(path)
	if b == nil do return
	b.cur = clamp_pos(b, {p16.line, utf16_to_col(b, p16.line, p16.col)})
	b.has_sel = false
	center_cursor(b)
}

apply_edits :: proc(edits: []Edit, now: f64) {
	// group by uri, apply each file's edits bottom-up
	uris := make([dynamic]string, context.temp_allocator)
	for e in edits do if !slice.contains(uris[:], e.uri) do append(&uris, e.uri)
	prev_active := app.active
	for uri in uris {
		b := find_buf_by_uri(uri)
		if b == nil {
			b = open_file(uri_to_path(uri))
			if b == nil do continue
		}
		if b.binary do continue
		push_undo(b, now, true)
		mine := make([dynamic]Edit, context.temp_allocator)
		for e in edits do if e.uri == uri do append(&mine, e)
		slice.sort_by(mine[:], proc(a, b: Edit) -> bool {return pos_less(b.start, a.start)})
		cursor := b.cur
		for e in mine {
			s := clamp_pos(b, {e.start.line, utf16_to_col(b, e.start.line, e.start.col)})
			en := clamp_pos(b, {e.end.line, utf16_to_col(b, e.end.line, e.end.col)})
			removed_lines := en.line - s.line
			added_lines := strings.count(e.text, "\n")
			b.has_sel = false
			delete_range(b, s, en)
			insert_text(b, e.text)
			if en.line < cursor.line {
				cursor.line += added_lines - removed_lines
			} else if en.line == cursor.line && en.col <= cursor.col && !pos_less(cursor, s) {
				cursor = {b.cur.line, b.cur.col + (cursor.col - en.col)}
			}
		}
		b.cur = clamp_pos(b, cursor)
		mark_changed(b, now)
	}
	if prev_active >= 0 && prev_active < len(app.bufs) do app.active = prev_active
}

pop_clear :: proc() {
	for &it in app.pop.items {
		delete(it.label)
		delete(it.detail)
		delete(it.insert)
		delete(it.filter)
		for e in it.edits {
			delete(e.uri)
			delete(e.text)
		}
		delete(it.edits)
	}
	clear(&app.pop.items)
	clear(&app.pop.visible)
}

request_completion :: proc(b: ^Buffer) {
	if !app.lsp.ready || !is_kotlin(b) do return
	b.needs_sync = true
	b.last_edit = 0
	sync_buffers(rl.GetTime())
	app.pop.req = lsp_request(&app.lsp, "textDocument/completion", doc_pos_params(b, b.cur))
	app.pop.at = {b.cur.line, word_start(b, b.cur)}
}

request_code_actions :: proc(b: ^Buffer) {
	if !app.lsp.ready do return
	sync_buffers(rl.GetTime())
	lo, hi := b.cur, b.cur
	if b.has_sel do lo, hi = sel_range(b)
	diags := make([dynamic]string, context.temp_allocator)
	for d in diags_of(b.uri) {
		if d.start.line <= hi.line && d.end.line >= lo.line {
			append(
				&diags,
				fmt.tprintf(
					`{{"range":{{"start":{{"line":%d,"character":%d}},"end":{{"line":%d,"character":%d}}}},"severity":%d,"code":%s,"source":"kotlin","message":%s}}`,
					d.start.line,
					d.start.col,
					d.end.line,
					d.end.col,
					d.severity,
					jstr(d.code),
					jstr(d.message),
				),
			)
		}
	}
	app.pop.req = lsp_request(
		&app.lsp,
		"textDocument/codeAction",
		fmt.tprintf(
			`{{"textDocument":{{"uri":%s}},"range":{{"start":%s,"end":%s}},"context":{{"diagnostics":[%s]}}}}`,
			jstr(b.uri),
			lsp_pos(b, lo),
			lsp_pos(b, hi),
			strings.join(diags[:], ",", context.temp_allocator),
		),
	)
	app.pop.at = b.cur
}

pop_filter :: proc(b: ^Buffer) {
	clear(&app.pop.visible)
	if app.pop.kind != .Completion {
		for _, i in app.pop.items do append(&app.pop.visible, i)
		return
	}
	if b.cur.line != app.pop.at.line || b.cur.col < app.pop.at.col {
		app.pop.kind = .None
		return
	}
	prefix := strings.to_lower(string(b.lines[b.cur.line][app.pop.at.col:b.cur.col]), context.temp_allocator)
	// prefix matches first, then substring matches
	for it, i in app.pop.items {
		if strings.has_prefix(strings.to_lower(it.filter, context.temp_allocator), prefix) do append(&app.pop.visible, i)
	}
	for it, i in app.pop.items {
		f := strings.to_lower(it.filter, context.temp_allocator)
		if !strings.has_prefix(f, prefix) && strings.contains(f, prefix) do append(&app.pop.visible, i)
	}
	if len(app.pop.visible) == 0 do app.pop.kind = .None
	app.pop.sel = clamp(app.pop.sel, 0, max(0, len(app.pop.visible) - 1))
}

pop_accept :: proc(b: ^Buffer, now: f64) {
	if len(app.pop.visible) == 0 {
		app.pop.kind = .None
		return
	}
	it := app.pop.items[app.pop.visible[app.pop.sel]]
	push_undo(b, now, true)
	if app.pop.kind == .Completion {
		start := app.pop.at.col
		if it.has_range && it.range_start.line == b.cur.line do start = utf16_to_col(b, it.range_start.line, it.range_start.col)
		end := word_end(b, b.cur)
		b.has_sel = false
		delete_range(b, {b.cur.line, start}, {b.cur.line, end})
		insert_text(b, it.insert)
		mark_changed(b, now)
	}
	app.pop.kind = .None
	if len(it.edits) > 0 do apply_edits(it.edits[:], now)
}

// ---- cursor helpers ---------------------------------------------------------------

vis_col :: proc(l: []u8, byte_col: int) -> int {
	return utf8.rune_count(l[:min(byte_col, len(l))])
}

byte_col :: proc(l: []u8, vis: int) -> int {
	n := 0
	for _, i in string(l) {
		if n == vis do return i
		n += 1
	}
	return len(l)
}

visible_lines :: proc() -> int {
	return max(1, int(app.editor_rect.height / app.lh))
}

ensure_cursor_visible :: proc(b: ^Buffer) {
	vl := f32(visible_lines())
	if f32(b.cur.line) < b.scroll_line do b.scroll_line = f32(b.cur.line)
	if f32(b.cur.line) > b.scroll_line + vl - 2 do b.scroll_line = f32(b.cur.line) - vl + 2
	b.scroll_line = max(0, b.scroll_line)
	x := f32(vis_col(b.lines[b.cur.line][:], b.cur.col)) * app.cw
	w := app.editor_rect.width - (app.text_left - app.editor_rect.x) - app.cw * 2
	if x < b.scroll_x do b.scroll_x = max(0, x - app.cw * 4)
	if x > b.scroll_x + w do b.scroll_x = x - w + app.cw * 4
}

center_cursor :: proc(b: ^Buffer) {
	b.scroll_line = max(0, f32(b.cur.line) - f32(visible_lines()) / 2)
	b.scroll_x = 0
}

move_cursor :: proc(b: ^Buffer, p: Pos, shift: bool) {
	if shift {
		if !b.has_sel {
			b.anchor = b.cur
			b.has_sel = true
		}
	} else {
		b.has_sel = false
	}
	b.cur = clamp_pos(b, p)
	ensure_cursor_visible(b)
}

pos_from_mouse :: proc(b: ^Buffer, m: rl.Vector2) -> Pos {
	line := int((m.y - app.editor_rect.y) / app.lh + b.scroll_line)
	line = clamp(line, 0, len(b.lines) - 1)
	vis := int((m.x - app.text_left + b.scroll_x) / app.cw + 0.5)
	return {line, byte_col(b.lines[line][:], max(0, vis))}
}

find_next :: proc(b: ^Buffer, backwards := false) {
	q := string(app.find_query[:])
	if q == "" do return
	ql := strings.to_lower(q, context.temp_allocator)
	n := len(b.lines)
	for step in 0 ..= n {
		ln := backwards ? (b.cur.line - step + n * 2) % n : (b.cur.line + step) % n
		l := strings.to_lower(string(b.lines[ln][:]), context.temp_allocator)
		if !backwards {
			from := step == 0 ? (b.has_sel ? b.cur.col : b.cur.col) : 0
			if from > len(l) do continue
			if i := strings.index(l[from:], ql); i >= 0 {
				b.anchor = {ln, from + i}
				b.cur = {ln, from + i + len(q)}
				b.has_sel = true
				center_if_offscreen(b)
				return
			}
		} else {
			to := step == 0 ? (b.has_sel ? sel_lo_col(b) : b.cur.col) : len(l)
			if i := strings.last_index(l[:to], ql); i >= 0 {
				b.anchor = {ln, i}
				b.cur = {ln, i + len(q)}
				b.has_sel = true
				center_if_offscreen(b)
				return
			}
		}
	}
	set_status(fmt.tprintf("'%s' not found", q))
}

sel_lo_col :: proc(b: ^Buffer) -> int {
	lo, _ := sel_range(b)
	return lo.col
}

center_if_offscreen :: proc(b: ^Buffer) {
	if f32(b.cur.line) < b.scroll_line || f32(b.cur.line) > b.scroll_line + f32(visible_lines()) - 2 do center_cursor(b)
	ensure_cursor_visible(b)
}

toggle_comment :: proc(b: ^Buffer, now: f64) {
	lo, hi := b.cur, b.cur
	if b.has_sel do lo, hi = sel_range(b)
	all := true
	for ln in lo.line ..= hi.line {
		t := strings.trim_left_space(string(b.lines[ln][:]))
		if len(t) > 0 && !strings.has_prefix(t, "//") do all = false
	}
	push_undo(b, now, true)
	for ln in lo.line ..= hi.line {
		l := &b.lines[ln]
		ind := leading_spaces(l[:])
		if all {
			if len(l) >= ind + 2 && l[ind] == '/' && l[ind + 1] == '/' {
				n := (len(l) > ind + 2 && l[ind + 2] == ' ') ? 3 : 2
				remove_range(l, ind, ind + n)
			}
		} else if len(l) > 0 {
			inject_at(l, ind, '/', '/', ' ')
		}
	}
	b.cur = clamp_pos(b, b.cur)
	b.anchor = clamp_pos(b, b.anchor)
	mark_changed(b, now)
}

// ---- build / run ------------------------------------------------------------------

// Gradle command line for a task line ("test", ":desktopApp:run --info").
gradle_line :: proc(task: string) -> []string {
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, gradle_cmd(app.root))
	for f in strings.fields(task, context.temp_allocator) do append(&cmd, f)
	append(&cmd, "--console=plain")
	return cmd[:]
}

// Build: the selected run target's build task (Android assembleDebug, desktop jar, custom task).
do_build :: proc() {
	if build_busy() || hr_preparing() { // one Gradle build at a time
		set_status(hr_preparing() ? "Hot reload is still being prepared; build again in a moment" : "A build is already running")
		return
	}
	save_all()
	app.bottom = .Build
	task := "assembleDebug"
	if t := cur_target(); t != nil do task = target_build_task(t^)
	runner_start(&app.build, app.root, gradle_line(task))
}

do_run :: proc() {
	if build_busy() {
		set_status("A build is already running")
		return
	}
	t := cur_target()
	if t != nil && t.kind != .Android {
		// desktop (`:module:run`) or a custom Gradle task: streams into the Build panel, Stop ends it
		save_all()
		app.bottom = .Build
		runner_start(&app.build, app.root, gradle_line(target_run_task(t^)))
		set_status(fmt.tprintf("Run: %s", target_run_task(t^)))
		return
	}
	if !mirror_before_run() do return
	save_all()
	app.bottom = .Build
	if t == nil && app.app_id == "" { // no module found: let Gradle find it
		runner_start(&app.build, app.root, gradle_line("installDebug"))
		return
	}
	hr_start(.Run)
}

toggle_logcat :: proc() {
	app.bottom = .Logcat
	if app.logcat.running {
		runner_stop(&app.logcat)
	} else {
		runner_start(&app.logcat, app.root, {"adb", "logcat", "-v", "brief"})
	}
}

// Parses Kotlin compiler output: "e: file:///path/Main.kt:12:5 message".
jump_from_build_line :: proc(line: string) {
	i := strings.index(line, "file://")
	if i < 0 do return
	rest := line[i:]
	sp := strings.index_byte(rest, ' ')
	if sp > 0 do rest = rest[:sp]
	parts := strings.split(rest, ":", context.temp_allocator) // file, //path, line, col
	if len(parts) < 4 do return
	ln := strconv_atoi(parts[len(parts) - 2])
	col := strconv_atoi(parts[len(parts) - 1])
	path := uri_to_path(strings.join(parts[:len(parts) - 2], ":", context.temp_allocator))
	b := open_file(path)
	if b == nil do return
	b.cur = clamp_pos(b, {ln - 1, byte_col(b.lines[clamp(ln - 1, 0, len(b.lines) - 1)][:], max(0, col - 1))})
	b.has_sel = false
	center_cursor(b)
}

strconv_atoi :: proc(s: string) -> int {
	n := 0
	for c in transmute([]u8)s {
		if c < '0' || c > '9' do break
		n = n * 10 + int(c - '0')
	}
	return n
}

diags_of :: proc(uri: string) -> []Diag {
	if list, ok := app.diags[uri]; ok do return list[:]
	return nil
}

// ---- idle detection ----------------------------------------------------------------
// The UI only redraws when something could have changed: input, LSP traffic,
// runner output, caret blink (for a few seconds after the last activity),
// a window resize/focus change, or a slow heartbeat (covers missed expose events).

BLINK_SECS :: 10.0
HEARTBEAT_SECS :: 3.0

Idle_Tracker :: struct {
	last_activity: f64,
	last_draw:     f64,
	mouse:         rl.Vector2,
	size:          [2]i32,
	focused:       bool,
	blink_phase:   int,
	build_lines:   int,
	logcat_lines:  int,
	flags:         [8]bool, // build.running, logcat.running, lsp.ready, lsp.alive, find_open, ...
	pop_kind:      Pop_Kind,
	has_hover:     bool,
	inited:        bool,
}

runner_lines :: proc(r: ^Runner) -> int {
	sync.mutex_lock(&r.mu)
	defer sync.mutex_unlock(&r.mu)
	return len(r.lines) * 2 + len(r.partial)
}

idle_check :: proc(t: ^Idle_Tracker, now: f64, lsp_got: bool) -> bool {
	active := lsp_got
	if stash_chars() do active = true
	m := rl.GetMousePosition()
	if m != t.mouse {
		t.mouse = m
		active = true
	}
	if rl.GetMouseWheelMove() != 0 || rl.GetMouseWheelMoveV() != {} do active = true
	for btn in rl.MouseButton.LEFT ..= rl.MouseButton.MIDDLE {
		if rl.IsMouseButtonDown(btn) || rl.IsMouseButtonPressed(btn) || rl.IsMouseButtonReleased(btn) do active = true
	}
	for k in rl.KeyboardKey.APOSTROPHE ..= rl.KeyboardKey.KP_EQUAL {
		if rl.IsKeyDown(k) || rl.IsKeyPressed(k) || rl.IsKeyReleased(k) || rl.IsKeyPressedRepeat(k) do active = true
	}
	sz := [2]i32{rl.GetScreenWidth(), rl.GetScreenHeight()}
	foc := rl.IsWindowFocused()
	if sz != t.size || foc != t.focused || rl.IsWindowResized() {
		t.size = sz
		t.focused = foc
		active = true
	}
	bl, ll := runner_lines(&app.build), runner_lines(&app.logcat)
	if bl != t.build_lines || ll != t.logcat_lines {
		t.build_lines, t.logcat_lines = bl, ll
		active = true
	}
	fl := [8]bool{build_busy(), app.logcat.running, app.lsp.ready, app.lsp.alive, app.find_open, app.progress != "", app.hover_text != "", false}
	if fl != t.flags || app.pop.kind != t.pop_kind {
		t.flags = fl
		t.pop_kind = app.pop.kind
		active = true
	}
	if app.status_time > t.last_activity do active = true // status message changed
	// hover waits 0.6s for the mouse to rest; handle_input fires the request itself
	if active || !t.inited {
		t.inited = true
		t.last_activity = now
		return true
	}
	if rl.IsWindowMinimized() do return false
	// caret blink only while the user is likely around
	if now - t.last_activity < BLINK_SECS && (cur_buf() != nil || app.screen != .Project) {
		ph := int(now * 2)
		if ph != t.blink_phase {
			t.blink_phase = ph
			return true
		}
	}
	return now - t.last_draw > HEARTBEAT_SECS
}
