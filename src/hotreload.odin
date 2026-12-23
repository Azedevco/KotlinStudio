package studio

// Hot reload — Android Studio's "Apply Changes", done by a `kun dev` session:
//   Run (Shift+F10)                                builds, installs and starts the app
//   Apply Code Changes (Ctrl+Alt+F10)              puts the edited code into the running process
//   Apply Changes and Restart Activity (Ctrl+F10)  the same, then recreates the activity
//   "Hot reload" toggle                            Apply Code Changes after each save of a .kt/.java file
//
// The first Run starts `kun dev --json --no-mirror --no-watch`: the IDE has its own device
// panel and decides itself when to apply. Events come as JSON lines on kun's stdout, commands
// go to its stdin (kun's docs/PROTOCOL.md). One thread per session reads the events into an
// inbox; everything else happens in hr_tick on the UI thread, which never waits for kun.
//
// kun knows only while its session lives what the device runs, so the session stays open
// between the jobs. It ends with Stop, another run target, device or project, and the IDE.

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import rl "libs:raylib"

Hr_Mode :: enum {
	Run, // build + install + launch (what Shift+F10 does)
	Apply_Code,
	Apply_Restart,
}

@(private = "file")
Hr_Msg :: struct {
	v:    json.Value,
	text: string, // a line that is not JSON (e.g. a crash of kun)
	at:   time.Tick,
}

// One `kun dev` process; freed by the UI thread once `dead`.
@(private = "file")
Hr_Session :: struct {
	stdin_w:  ^os.File,
	out_r:    ^os.File, // stdout and stderr
	reader:   ^thread.Thread,
	kill_at:  time.Tick, // when closing: patience ends
	mu:       sync.Mutex, // guards everything below
	process:  os.Process, // may be signalled only while `alive`
	alive:    bool,
	inbox:    [dynamic]Hr_Msg,
	dead:     bool, // the reader returned
	exit:     int,
}

hr: struct {
	auto:       bool, // "Hot reload" toggle
	pending:    bool, // a save waits for the running job
	pending_at: time.Tick,
	session:    ^Hr_Session,
	closing:    [dynamic]^Hr_Session, // told to end
	launch:     bool, // start a session as soon as the closing ones are gone (one per project)
	busy:       bool, // a job runs whose result somebody waits for
	first:      bool, // … and it is the session's own first install, which has no reply
	explained:  bool, // … and an error was already shown for it
	mode:       Hr_Mode,
	by_save:    bool,
	since:      time.Tick, // when the user asked for it
	id:         int, // of the last command
	count:      int, // jobs started (numbers the Build panel headers)
	installed:  bool, // the session has installed the app
	verifying:  bool, // literals were patched, kun compiles them in the background
	state:      string, // kun's state, "" = no session
	app_id:     string, // as kun knows it
	stopping:   bool, // the job was told to stop; its result is on the way
}

// ---- UI-thread API ---------------------------------------------------------------

// Something runs whose output goes to the Build panel; Stop ends it.
build_busy :: proc() -> bool {
	return app.build.running || hr.busy
}

build_stop :: proc() {
	if hr.busy {
		// The session goes on, so that the next Apply is as fast as the last one. Its own first
		// install ends with it, and so does a job that does not stop.
		if hr.session != nil && !hr.first && !hr.stopping {
			hr.stopping = true
			hr.pending = false
			_, _ = os.write_string(hr.session.stdin_w, "{\"cmd\":\"cancel\"}\n")
			set_status("Stopping… (Stop again ends the session)")
			return
		}
		runner_log(&app.build, "\uf057 Stopped")
		set_status("Stopped")
		hr_reset()
		return
	}
	runner_stop(&app.build)
}

// The app runs, and kun prepares Gradle and the compiler for the first apply.
hr_preparing :: proc() -> bool {
	return hr.state == "preparing"
}

// Starts a job; false if that is not possible now.
hr_start :: proc(mode: Hr_Mode, auto := false) -> bool {
	if build_busy() {
		if !auto do set_status("A build is already running")
		return false
	}
	if !target_is_android() {
		if !auto do set_status("Hot reload only works with an Android target")
		return false
	}
	r := &app.build
	if app.kun == "" {
		if mode == .Run {
			hr_run_without_kun()
			return true
		}
		app.bottom = .Build
		runner_log(r, "\uf057 Apply Changes needs kun; " + KUN_MISSING)
		set_status("Apply Changes needs kun; " + KUN_MISSING)
		return false
	}
	if auto && hr.session == nil {
		runner_log(r, "⚡ The app has not been installed with Run in this session — Run first (Shift+F10), then saving will apply code")
		set_status("Hot reload: Run first (Shift+F10)")
		return false
	}
	// without a device Run follows by itself when one is there (maybe right in this call)
	if hr.session == nil && (!mirror_before_run() || build_busy()) do return false
	since := auto ? hr.pending_at : time.tick_now()
	save_all()
	if !auto do app.bottom = .Build
	// applies keep the panel history (each one logs its timing); Run starts clean
	if mode == .Run do runner_clear(r)
	else if runner_lines(r) > 0 do runner_log(r, "")
	r.follow = true
	hr.count += 1
	hr.busy = true
	hr.stopping = false
	hr.explained = false
	hr.mode = mode
	hr.by_save = auto
	hr.since = since
	hr.pending = false // whatever was saved is part of this job
	titles := [Hr_Mode]string {
		.Run           = "Run",
		.Apply_Code    = "Apply Code Changes",
		.Apply_Restart = "Apply Changes and Restart Activity",
	}
	hr_log("⚡ #%d %s%s", hr.count, titles[mode], auto ? " (hot reload, on save)" : "")
	if hr.session == nil {
		if mode != .Run do hr_log("⚡ The app was not installed with Run in this session: it is installed now")
		hr.first = true
		hr.launch = true
		set_status(len(hr.closing) > 0 ? "Waiting for the previous session to end…" : "Starting…")
		return true
	}
	if hr_preparing() do set_status("Hot reload is still being prepared; the change follows")
	hr_send_job()
	return true
}

// Called after the user saved (Ctrl+S / :w / :wa); `code` = a .kt/.java file was written.
hr_on_save :: proc(code: bool) {
	if !hr.auto || !code || !target_is_android() do return
	if !hr.pending do hr.pending_at = time.tick_now()
	hr.pending = true
}

is_code_file :: proc(path: string) -> bool {
	return strings.has_suffix(path, ".kt") || strings.has_suffix(path, ".java")
}

hr_toggle_auto :: proc() {
	if app.kun == "" && !hr.auto {
		set_status("Hot reload needs kun; " + KUN_MISSING)
		return
	}
	hr.auto = !hr.auto
	hr.pending = false
	set_status(hr.auto ? "Hot reload is on: Ctrl+S applies code to the running app" : "Hot reload is off")
}

// Every loop iteration: handles what kun has sent, starts what waits.
hr_tick :: proc() {
	hr_reap()
	if hr.launch && len(hr.closing) == 0 {
		hr.launch = false
		hr_launch()
	}
	if s := hr.session; s != nil {
		sync.mutex_lock(&s.mu)
		dead, exit := s.dead, s.exit
		msgs := s.inbox
		s.inbox = {}
		sync.mutex_unlock(&s.mu)
		for m in msgs {
			// an event may end the session: the rest is about nothing then
			if hr.session == s do hr_event(m)
			json.destroy_value(m.v)
			delete(m.text)
		}
		delete(msgs)
		if dead && hr.session == s {
			if !hr.explained {
				hr_log("\uf057 kun has ended (exit code %d); Run starts it again", exit)
				set_status("kun has ended unexpectedly; see the Build panel")
			}
			hr_reset()
		}
	}
	// saves during a running job lead to exactly one more
	if hr.pending && !build_busy() {
		hr_start(.Apply_Code, auto = true)
		hr.pending = false
	}
}

// Ends the session (another project, device or target, Stop). Does not wait: hr_tick frees
// it when it is gone.
hr_reset :: proc() {
	hr.pending = false
	hr.launch = false
	hr.busy = false
	hr.first = false
	hr.installed = false
	hr.verifying = false
	hr.stopping = false
	delete(hr.state)
	hr.state = ""
	delete(hr.app_id)
	hr.app_id = ""
	s := hr.session
	if s == nil do return
	hr.session = nil
	os.close(s.stdin_w) // that alone ends a session that listens already
	sync.mutex_lock(&s.mu)
	// never signal pid 0 or 1, nor a pid that was reaped
	if s.alive && s.process.pid > 1 do _ = os.process_terminate(s.process)
	sync.mutex_unlock(&s.mu)
	s.kill_at = time.tick_add(time.tick_now(), 10 * time.Second)
	append(&hr.closing, s)
}

// The end of the IDE (after its window is gone): kun stops Gradle and frees the device.
hr_shutdown :: proc() {
	hr_reset()
	for i := 0; i < 1100 && len(hr.closing) > 0; i += 1 {
		hr_reap()
		time.sleep(10 * time.Millisecond)
	}
}

// ---- session -----------------------------------------------------------------------

@(private = "file")
hr_log :: proc(format: string, args: ..any) {
	runner_log(&app.build, fmt.tprintf(format, ..args))
}

// Run as good as it gets without kun: install and launch, no Apply Changes afterwards.
@(private = "file")
hr_run_without_kun :: proc() {
	save_all()
	app.bottom = .Build
	mod, _ := android_module()
	install := gradle_line(gradle_task(mod, "installDebug"))
	if app.app_id != "" {
		runner_start(&app.build, app.root, install, {"adb", "shell", "monkey", "-p", app.app_id, "-c", "android.intent.category.LAUNCHER", "1"})
	} else do runner_start(&app.build, app.root, install)
	set_status("Run without hot reload: " + KUN_MISSING)
}

@(private = "file")
hr_launch :: proc() {
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, app.kun, "dev", "--json", "--no-mirror", "--no-watch")
	if mir.serial != "" do append(&cmd, "--device", mir.serial)
	if mod, _ := android_module(); mod != "" do append(&cmd, "--module", mod)
	append(&cmd, app.root)
	hr_log("$ %s", strings.join(cmd[:], " ", context.temp_allocator))
	fail :: proc(what: string) {
		hr_log("\uf057 kun did not start: %s", what)
		set_status(fmt.tprintf("kun did not start: %s", what))
		hr_reset()
	}
	in_r, in_w, e1 := os.pipe()
	if e1 != nil {
		fail(fmt.tprint(e1))
		return
	}
	out_r, out_w, e2 := os.pipe()
	if e2 != nil {
		os.close(in_r)
		os.close(in_w)
		fail(fmt.tprint(e2))
		return
	}
	p, err := os.process_start({command = cmd[:], working_dir = app.root, stdin = in_r, stdout = out_w, stderr = out_w})
	os.close(in_r)
	os.close(out_w)
	if err != nil {
		os.close(in_w)
		os.close(out_r)
		fail(fmt.tprint(err))
		return
	}
	s := new(Hr_Session)
	s.stdin_w = in_w
	s.out_r = out_r
	s.process = p
	s.alive = true
	s.reader = thread.create_and_start_with_data(s, hr_reader)
	hr.session = s
}

@(private = "file")
hr_reader :: proc(data: rawptr) {
	s := cast(^Hr_Session)data
	buf: [dynamic]u8
	defer delete(buf)
	chunk: [16 * 1024]u8
	put :: proc(s: ^Hr_Session, line: []u8) {
		if len(line) == 0 do return
		m := Hr_Msg{at = time.tick_now()}
		if v, err := json.parse(line, parse_integers = true); err == .None do m.v = v
		else do m.text = strings.clone(string(line))
		sync.mutex_lock(&s.mu)
		append(&s.inbox, m)
		sync.mutex_unlock(&s.mu)
	}
	for {
		n, err := os.read(s.out_r, chunk[:])
		if n > 0 {
			append(&buf, ..chunk[:n])
			start := 0
			for i in len(buf) - n ..< len(buf) do if buf[i] == '\n' {
				put(s, buf[start:i])
				start = i + 1
			}
			if start > 0 do remove_range(&buf, 0, start)
		}
		if n <= 0 || err != nil do break
	}
	put(s, buf[:])
	free_all(context.temp_allocator)
	sync.mutex_lock(&s.mu)
	s.alive = false // before the wait: afterwards the pid may belong to somebody else
	sync.mutex_unlock(&s.mu)
	st, _ := os.process_wait(s.process)
	sync.mutex_lock(&s.mu)
	s.exit = st.exit_code
	s.dead = true
	sync.mutex_unlock(&s.mu)
}

@(private = "file")
hr_reap :: proc() {
	for i := len(hr.closing) - 1; i >= 0; i -= 1 {
		s := hr.closing[i]
		sync.mutex_lock(&s.mu)
		dead := s.dead
		if !dead && s.alive && s.process.pid > 1 && time.tick_diff(s.kill_at, time.tick_now()) > 0 do _ = os.process_kill(s.process)
		sync.mutex_unlock(&s.mu)
		if !dead do continue
		thread.join(s.reader)
		thread.destroy(s.reader)
		os.close(s.out_r)
		for m in s.inbox {
			json.destroy_value(m.v)
			delete(m.text)
		}
		delete(s.inbox)
		free(s)
		unordered_remove(&hr.closing, i)
	}
}

@(private = "file")
hr_send_job :: proc() {
	cmds := [Hr_Mode]string {
		.Run           = "reinstall",
		.Apply_Code    = "apply",
		.Apply_Restart = "restart",
	}
	hr.id += 1
	// auto: a save must not start an app that the user has closed
	auto := hr.by_save && hr.mode == .Apply_Code ? ",\"auto\":true" : ""
	// a session that has died meanwhile is noticed by hr_tick
	_, _ = os.write_string(hr.session.stdin_w, fmt.tprintf("{{\"cmd\":\"%s\",\"id\":%d%s}}\n", cmds[hr.mode], hr.id, auto))
}

// ---- events --------------------------------------------------------------------------

@(private = "file")
hr_event :: proc(m: Hr_Msg) {
	if m.v == nil {
		hr_log("%s", m.text)
		return
	}
	v := m.v
	switch jstring(jget(v, "event")) {
	case "hello":
		if jint(jget(v, "v")) != 1 {
			hr.explained = true
			hr_log("\uf057 This kun speaks another protocol version (%d): build it again with ./build.sh", jint(jget(v, "v")))
			set_status("This kun does not match this Kotlin Studio; see the Build panel")
			hr_reset()
			return
		}
		delete(hr.app_id)
		hr.app_id = strings.clone(jstring(jget(v, "project", "app_id")))
	case "state":
		delete(hr.state)
		hr.state = strings.clone(jstring(jget(v, "state")))
		switch hr.state {
		case "installing":
			set_status("Building and installing…")
		case "launching":
			set_status("Starting the app…")
		case "preparing":
			hr_log("⚡ Preparing hot reload…")
		}
	case "device":
		if jstring(jget(v, "status")) == "lost" {
			hr_log("⚡ The device is gone; hot reload continues when it is back")
			set_status("The device is gone")
		}
	case "log":
		t := jstring(jget(v, "text"))
		switch jstring(jget(v, "level")) {
		case "debug":
			// compiler messages come again, sorted, as diagnostics
			if jstring(jget(v, "source")) == "gradle" && !strings.has_prefix(t, "e: file:") && !strings.has_prefix(t, "w: file:") do hr_log("%s", t)
		case "error":
			hr_log("\uf057 %s", t)
		case:
			hr_log("⚡ %s", t)
		}
	case "diagnostics":
		for d in jarr(jget(v, "diagnostics")) {
			msg, _ := strings.replace_all(jstring(jget(d, "message")), "\n", " ", context.temp_allocator)
			tag := jstring(jget(d, "severity")) == "error" ? "e" : "w"
			file := jstring(jget(d, "file"))
			if file == "" {
				hr_log("%s: %s", tag, msg)
				continue
			}
			uri := path_to_uri(file) // this form is clickable, see jump_from_build_line
			hr_log("%s: %s:%d:%d %s", tag, uri, jint(jget(d, "line")), jint(jget(d, "col")), msg)
			delete(uri)
		}
	case "result":
		hr_result(v, m.at)
	case "verified":
		hr_verified(v)
	case "reply":
		if !hr.busy || hr.first || jint(jget(v, "id")) != hr.id do return
		hr.busy = false
		hr.stopping = false
		if e := jstring(jget(v, "error")); e != "" {
			hr_log("\uf057 %s", e)
			set_status(e)
		}
	case "error":
		e := jstring(jget(v, "text"))
		hr.explained = true
		hr_log("\uf057 %s", e)
		set_status(e)
	}
}

// How the new code was made.
@(private = "file")
hr_way :: proc(compiler: string) -> string {
	switch compiler {
	case "literal":
		return "literal patch"
	case "fast":
		return "warm compiler"
	case "gradle":
		return "Gradle"
	}
	return compiler
}

@(private = "file")
hr_names :: proc(list: json.Array) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for c, i in list {
		if i == 6 {
			append(&names, fmt.tprintf("and %d more", len(list) - i))
			break
		}
		append(&names, jstring(c))
	}
	return strings.join(names[:], ", ", context.temp_allocator)
}

@(private = "file")
hr_steps :: proc(timings: json.Value, literal := false) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for k in ([]string{"compile", "dex", "swap", "recompose", "restart", "install", "launch"}) {
		ms := jint(jget(timings, fmt.tprintf("%s_ms", k)))
		name := literal && k == "compile" ? "patch" : k // nothing is compiled then
		if ms >= 1000 do append(&parts, fmt.tprintf("%s %.1f s", name, f64(ms) / 1000))
		else if ms > 0 do append(&parts, fmt.tprintf("%s %d ms", name, ms))
	}
	return len(parts) == 0 ? "" : fmt.tprintf(" (%s)", strings.join(parts[:], " · ", context.temp_allocator))
}

@(private = "file")
hr_result :: proc(v: json.Value, at: time.Tick) {
	// kun starts a job of its own when verifying ends in a reinstall: that one is `auto`,
	// the ones asked for here are not, except those of a save
	auto, _ := jget(v, "auto").(json.Boolean)
	mine := hr.busy && (!auto || hr.by_save)
	took := f64(jint(jget(v, "timings", "total_ms"))) / 1000
	if mine do took = time.duration_seconds(time.tick_diff(hr.since, at)) // from the key press
	outcome := jstring(jget(v, "outcome"))
	reason := jstring(jget(v, "reason"))
	steps := hr_steps(jget(v, "timings"), jstring(jget(v, "compiler")) == "literal")
	names := hr_names(jarr(jget(v, "classes")))
	way := hr_way(jstring(jget(v, "compiler")))
	compiled := outcome == "swapped" || outcome == "restarted" || outcome == "installed"
	if compiled do for s in jarr(jget(v, "skipped")) {
		if r := jstring(jget(s, "reason")); r != "" do hr_log("⚡ No %s: %s", hr_way(jstring(jget(s, "compiler"))), r)
	}
	ok, _ := jget(v, "ok").(json.Boolean)
	if ok do hr.verifying = jstring(jget(v, "verify")) == "pending"
	switch outcome {
	case "swapped":
		hr_log("\uf00c Reloaded in %.2f s by %s: %s%s", took, way, names, steps)
		set_status(fmt.tprintf("Reloaded in %.2f s (%s)", took, way))
	case "restarted":
		hr_log("\uf00c Reloaded and activity restarted in %.2f s by %s: %s%s", took, way, names, steps)
		set_status(fmt.tprintf("Reloaded and activity restarted in %.2f s (%s)", took, way))
	case "installed":
		hr.installed = true
		if reason != "" {
			hr_log("\uf00c Reinstalled in %.1f s%s, because a hot swap was not possible: %s", took, steps, reason)
			set_status(fmt.tprintf("Reinstalled in %.1f s: %s", took, reason))
		} else {
			hr_log("\uf00c Installed and started in %.1f s%s", took, steps)
			set_status(fmt.tprintf("Installed and started in %.1f s", took))
		}
	case "no_change":
		hr_log("⚡ No code changes: the device already runs this code")
		set_status("No code changes")
	case "compile_error":
		n := jint(jget(v, "errors"))
		hr_log("\uf057 %d compile error%s: the running app was not changed", n, n == 1 ? "" : "s")
		set_status(fmt.tprintf("%d compile error%s: the running app was not changed", n, n == 1 ? "" : "s"))
		app.bottom = .Build
	case "app_not_running":
		hr_log("⚡ %s is not running — use Run (Shift+F10) or Apply (Ctrl+Alt+F10)", hr.app_id)
		set_status("Hot reload: the app is not running")
	case "cancelled":
		if mine {
			hr_log("\uf057 Stopped")
			set_status("Stopped")
		}
	case:
		hr_log("\uf057 Not applied: %s", reason != "" ? reason : outcome)
		set_status(fmt.tprintf("Not applied: %s", reason != "" ? reason : outcome))
		app.bottom = .Build
	}
	if n := jstring(jget(v, "note")); n != "" do hr_log("⚡ %s", n)
	switch jstring(jget(v, "remember")) {
	case "partly":
		hr_log("⚡ `remember` state was reset in the parts of the screen that changed")
	case "reset":
		hr_log("⚡ `remember` state was reset")
	}
	if mine && hr.first {
		hr.first = false
		hr.busy = false
	}
}

// Patched literals are compiled in the background afterwards; this is what came out.
@(private = "file")
hr_verified :: proc(v: json.Value) {
	hr.verifying = false
	reason := jstring(jget(v, "reason"))
	switch jstring(jget(v, "outcome")) {
	case "confirmed":
		hr_log("⚡ The compiler confirms it%s", hr_steps(jget(v, "timings")))
	case "corrected":
		names := hr_names(jarr(jget(v, "classes")))
		hr_log("⚡ Corrected after verification: %s now runs the compiler's code%s", names, reason != "" ? fmt.tprintf(" (%s)", reason) : "")
		set_status(fmt.tprintf("Corrected after verification: %s", names))
	case "compile_error":
		n := jint(jget(v, "errors"))
		hr_log("\uf057 The change runs, but the sources have %d compile error%s", n, n == 1 ? "" : "s")
		set_status("The change runs, but the sources do not compile")
		app.bottom = .Build
	case:
		hr_log("⚡ The change runs, but it could not be verified: %s", reason)
	}
}

// ---- sockets (also used by the device panel) ---------------------------------------------

send_all :: proc(s: net.TCP_Socket, data: []u8) -> bool {
	d := data
	for len(d) > 0 {
		n, err := net.send_tcp(s, d)
		if err != nil || n <= 0 do return false
		d = d[n:]
	}
	return true
}

recv_all :: proc(s: net.TCP_Socket, buf: []u8) -> bool {
	got := 0
	for got < len(buf) {
		n, err := net.recv_tcp(s, buf[got:])
		if err != nil || n <= 0 do return false
		got += n
	}
	return true
}

// ---- headless end-to-end test ----------------------------------------------------------
// STUDIO_HRTEST="old|new|mode[|old|new|mode…]" (with STUDIO_OPEN=<file> STUDIO_SHOT=<png>):
// Run (install + launch), then for each step replace `old` with `new` in the open buffer and
// apply it (mode: code | restart | run | stop | auto = enable hot reload and save | busy = save
// while an explicit apply runs). STUDIO_HRTEST_EARLY=1 does not wait for kun's preparations;
// with STUDIO_HRTEST_GO=<file> each step waits for that file and removes it.
// The Build output is printed to stdout; the screenshot is taken and the app exits after the
// last step.
hr_selftest_step :: proc(now: f64, spec, shot: string) -> bool {
	@(static) phase: int
	@(static) step: int
	@(static) idle_frames: int
	@(static) printed: int
	parts := strings.split(spec, "|", context.temp_allocator)
	sync.mutex_lock(&app.build.mu)
	if printed > len(app.build.lines) do printed = 0 // cleared
	for ; printed < len(app.build.lines); printed += 1 do fmt.printfln("  | %7.2f %s", now, app.build.lines[printed])
	sync.mutex_unlock(&app.build.mu)
	_, early := os.lookup_env("STUDIO_HRTEST_EARLY", context.temp_allocator)
	busy := build_busy() || hr.pending || mir.run_wait || hr.verifying || (hr_preparing() && !early)
	idle_frames = busy ? 0 : idle_frames + 1
	switch phase {
	case 0:
		if now > 2 {
			fmt.println("== hrtest: Run")
			do_run()
			phase = 1
		}
	case 1:
		if idle_frames < 20 do break
		if idle_frames == 20 do fmt.printfln("== status: %s", app.status)
		if step * 3 + 2 >= len(parts) {
			if idle_frames < 90 do break // the device's picture follows a little later
			rl.TakeScreenshot(strings.clone_to_cstring(shot, context.temp_allocator))
			return true
		}
		if go, ok := os.lookup_env("STUDIO_HRTEST_GO", context.temp_allocator); ok {
			if !os.exists(go) do break
			os.remove(go)
		}
		b := cur_buf()
		if b == nil do return true
		old, new, mode := parts[step * 3], parts[step * 3 + 1], parts[step * 3 + 2]
		step += 1
		txt := buffer_text(b, context.temp_allocator)
		if !strings.contains(txt, old) {
			fmt.printfln("== hrtest: '%s' not in buffer", old)
			return true
		}
		repl, _ := strings.replace(txt, old, new, 1, context.temp_allocator)
		push_undo(b, now, true)
		buffer_set_text(b, repl)
		mark_changed(b, now)
		fmt.printfln("== hrtest step %d at %.2f: '%s' -> '%s' (%s)", step, now, old, new, mode)
		switch mode {
		case "restart":
			hr_start(.Apply_Restart)
		case "run": // full reinstall, for timing comparisons
			do_run()
		case "auto":
			hr.auto = true
			hr_on_save(save_all())
		case "stop": // Stop while the apply runs
			hr_start(.Apply_Code)
			build_stop()
		case "busy": // an explicit apply is running when the save comes: the auto apply must queue
			hr_start(.Apply_Code)
			hr.auto = true
			hr_on_save(true)
		case:
			hr_start(.Apply_Code)
		}
		idle_frames = 0
	}
	return false
}
