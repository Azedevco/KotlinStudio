package studio

// Runs external tools (gradlew, adb) and streams their output into a panel.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"

Runner :: struct {
	title:   string,
	mu:      sync.Mutex,
	lines:   [dynamic]string,
	partial: [dynamic]u8,
	running: bool,
	process: os.Process, // valid only while `alive` (both under mu)
	alive:   bool,
	thread:  ^thread.Thread,
	cmds:    [][]string, // executed in sequence; stops at first failure
	cwd:     string,
	exit:    int,
	scroll:  f32,
	follow:  bool,
	cancel:  bool, // Stop was pressed (worker threads check it between steps)
}

runner_log :: proc(r: ^Runner, s: string) {
	sync.mutex_lock(&r.mu)
	append(&r.lines, strings.clone(s))
	if len(r.lines) > 20000 {
		for i in 0 ..< 5000 do delete(r.lines[i])
		remove_range(&r.lines, 0, 5000)
	}
	sync.mutex_unlock(&r.mu)
}

runner_clear :: proc(r: ^Runner) {
	sync.mutex_lock(&r.mu)
	for l in r.lines do delete(l)
	clear(&r.lines)
	sync.mutex_unlock(&r.mu)
}

// Joins the finished worker of the previous job (only call when !r.running): a
// joinable thread that is never joined keeps its stack mapped for the whole session.
runner_reap :: proc(r: ^Runner) {
	if r.thread == nil do return
	thread.join(r.thread)
	thread.destroy(r.thread)
	r.thread = nil
}

runner_start :: proc(r: ^Runner, cwd: string, cmds: ..[]string) {
	if r.running do return
	runner_reap(r)
	runner_clear(r)
	r.cwd = cwd
	r.cmds = make([][]string, len(cmds))
	for c, i in cmds {
		r.cmds[i] = make([]string, len(c))
		for a, j in c do r.cmds[i][j] = strings.clone(a)
	}
	r.running = true
	r.cancel = false
	r.follow = true
	r.thread = thread.create_and_start_with_data(r, runner_proc)
}

runner_stop :: proc(r: ^Runner) {
	if !r.running do return
	r.cancel = true
	// Only a process that really started and was not reaped yet: pid 0 (nothing started)
	// would make kill() hit the IDE's own process group, a reaped pid may be reused.
	sync.mutex_lock(&r.mu)
	defer sync.mutex_unlock(&r.mu)
	if r.alive && r.process.pid > 1 do _ = os.process_kill(r.process)
}

@(private = "file")
runner_proc :: proc(data: rawptr) {
	r := cast(^Runner)data
	defer r.running = false
	for cmd in r.cmds {
		if r.cancel do return
		code := runner_exec(r, cmd, r.cwd)
		free_all(context.temp_allocator)
		if code != 0 do return
	}
}

// Runs one command, streaming its output (stdout+stderr) into the panel; returns the
// exit code (-1 if it could not start). Usable from any worker thread that owns `r`.
runner_exec :: proc(r: ^Runner, cmd: []string, cwd: string) -> int {
	runner_log(r, fmt.tprintf("$ %s", strings.join(cmd, " ", context.temp_allocator)))
	rd, wr, perr := os.pipe()
	if perr != nil {
		runner_log(r, "pipe failed")
		r.exit = -1
		return -1
	}
	p, err := os.process_start({command = cmd, working_dir = cwd, stdout = wr, stderr = wr})
	os.close(wr)
	if err != nil {
		os.close(rd)
		runner_log(r, fmt.tprintf("failed to start %s: %v", cmd[0], err))
		r.exit = -1
		return -1
	}
	sync.mutex_lock(&r.mu)
	r.process = p
	r.alive = true
	if r.cancel do _ = os.process_kill(p) // Stop was pressed while it was starting
	sync.mutex_unlock(&r.mu)
	chunk: [8192]u8
	for {
		n, rerr := os.read(rd, chunk[:])
		if n <= 0 || rerr != nil do break
		for c in chunk[:n] {
			if c == '\n' {
				runner_log(r, string(r.partial[:]))
				clear(&r.partial)
			} else if c != '\r' {
				append(&r.partial, c)
			}
		}
	}
	if len(r.partial) > 0 {
		runner_log(r, string(r.partial[:]))
		clear(&r.partial)
	}
	os.close(rd)
	st, _ := os.process_wait(p)
	sync.mutex_lock(&r.mu)
	r.alive = false
	sync.mutex_unlock(&r.mu)
	r.exit = st.exit_code
	runner_log(r, fmt.tprintf("[exit %d]", st.exit_code))
	return st.exit_code
}

// Runs a short command and returns its trimmed stdout (stderr is dropped). For adb
// queries (pidof, forward, resolve-activity); never call it from the UI thread.
run_capture :: proc(cmd: []string, cwd := "", allocator := context.allocator) -> (out: string, code: int) {
	st, so, se, err := os.process_exec({command = cmd, working_dir = cwd}, context.temp_allocator)
	if err != nil do return "", -1
	_ = se
	return strings.clone(strings.trim_space(string(so)), allocator), st.exit_code
}

// ---- Android project helpers ----------------------------------------------

gradle_cmd :: proc(root: string) -> string {
	w := strings.concatenate({root, "/gradlew"}, context.temp_allocator)
	if os.exists(w) do return strings.clone(w)
	return "gradle"
}

// Finds `applicationId` in app/build.gradle(.kts) — used to launch after install.
find_application_id :: proc(root: string) -> string {
	for f in ([]string{"/app/build.gradle.kts", "/app/build.gradle"}) {
		data, err := os.read_entire_file_from_path(strings.concatenate({root, f}, context.temp_allocator), context.temp_allocator)
		if err != nil do continue
		for line in strings.split_lines(string(data), context.temp_allocator) {
			t := strings.trim_space(line)
			if !strings.has_prefix(t, "applicationId") do continue
			q1 := strings.index_byte(t, '"')
			if q1 < 0 do continue
			q2 := strings.index_byte(t[q1 + 1:], '"')
			if q2 < 0 do continue
			return strings.clone(t[q1 + 1:q1 + 1 + q2])
		}
	}
	return ""
}
