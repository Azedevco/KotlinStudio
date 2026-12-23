package studio

// Device panel — Android Studio's "Running Devices": the screen of the selected phone or
// emulator inside the IDE, driven by the mouse and keyboard.
//
// It is a native client for scrcpy's server (https://github.com/Genymobile/scrcpy):
//   1. push scrcpy-server to the device, `adb forward` a port, start it with app_process
//   2. video socket: H.264 packets → libavcodec (loaded at runtime, so the IDE also starts
//      without ffmpeg) → YUV planes → three textures + a small shader
//   3. control socket: touch / scroll / key / text / clipboard messages
// The server only sends frames when the screen changes, so a still device costs no CPU here.
// The server binary comes from the user's own scrcpy (4.0+: the wire protocol with "session"
// packets) and must match its version, which `scrcpy --version` tells us.
//
// The device list comes from adb's `host:track-devices-l` (pushed on change, no polling).
// The selected device is exported as ANDROID_SERIAL, so gradlew and adb use the same one.

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import rl "libs:raylib"

Device :: struct {
	serial, state, model: string,
}

Mirror_State :: enum {
	Off,
	Starting,
	Live,
	Failed,
}

// One connection to one device; owned by its worker thread until `dead`.
Mirror :: struct {
	serial:     string,
	server:     string, // local scrcpy-server path
	version:    string,
	max_size:   int,
	max_fps:    int,
	mu:         sync.Mutex, // guards everything below
	state:      Mirror_State,
	err:        string,
	quit:       bool,
	dead:       bool, // the worker returned
	video:      net.TCP_Socket,
	control:    net.TCP_Socket,
	has_video:  bool,
	has_ctrl:   bool,
	w, h:       int, // current capture size (touch coordinates refer to it)
	// latest decoded frame, tightly packed Y + U + V
	buf:        []u8,
	fw, fh:     int,
	full_range: bool,
	bt709:      bool,
	fresh:      bool, // not uploaded yet
	frames:     int,
	worker:     ^thread.Thread,
}

mir: struct {
	open:       bool,
	w:          f32,
	focus:      bool, // the keyboard goes to the device
	cur:        ^Mirror,
	closing:    [dynamic]^Mirror, // told to quit, joined once dead
	want:       bool, // connect as soon as a device is ready
	retry_at:   f64,
	video_rect: rl.Rectangle,
	touching:   bool,
	touch_last: [2]i32,
	tex:        [3]rl.Texture2D,
	tw, th:     int,
	shader:     rl.Shader,
	loc:        [3]i32,
	shader_ok:  bool,
	// device list (dmu)
	dmu:        sync.Mutex,
	devices:    [dynamic]Device,
	dev_rev:    int,
	seen_rev:   int,
	tracking:   bool,
	serial:     string, // selected device ("" = none)
	avds:       [dynamic]string,
	avds_known: bool,
	emulators:  [dynamic]os.Process, // started here (headless): closed with the IDE
	pinned:     string, // ANDROID_SERIAL from the IDE's own environment
	run_wait:   bool, // Run was pressed with no device ready: run once one is
}

// ---- device list -------------------------------------------------------------------

mirror_init :: proc() {
	mir.w = f32(strconv_atoi(config_get("device_w", "340")))
	if mir.tracking do return
	mir.tracking = true
	mir.pinned, _ = os.lookup_env("ANDROID_SERIAL", context.allocator)
	thread.create_and_start(track_devices, self_cleanup = true)
	if config_get_bool("device_panel") do mirror_open() // as it was left
}

@(private = "file")
track_devices :: proc() {
	for {
		run_capture({"adb", "start-server"}, "", context.temp_allocator)
		if s, e := net.dial_tcp_from_endpoint({net.IP4_Loopback, 5037}); e == nil {
			req := "host:track-devices-l"
			msg := fmt.tprintf("%04x%s", len(req), req)
			head: [4]u8
			if send_all(s, transmute([]u8)msg) && recv_all(s, head[:]) && string(head[:]) == "OKAY" {
				for recv_all(s, head[:]) {
					n := 0
					for ch in head {
						d := ch >= 'a' ? int(ch - 'a') + 10 : ch >= 'A' ? int(ch - 'A') + 10 : int(ch - '0')
						n = n * 16 + d
					}
					body := make([]u8, n, context.temp_allocator)
					if n > 0 && !recv_all(s, body) do break
					set_devices(string(body))
					free_all(context.temp_allocator)
				}
			}
			net.close(s)
		}
		set_devices("") // adb went away
		free_all(context.temp_allocator)
		time.sleep(3 * time.Second)
	}
}

@(private = "file")
set_devices :: proc(list: string) {
	sync.mutex_lock(&mir.dmu)
	defer sync.mutex_unlock(&mir.dmu)
	for d in mir.devices {
		delete(d.serial)
		delete(d.state)
		delete(d.model)
	}
	clear(&mir.devices)
	for line in strings.split_lines(list, context.temp_allocator) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) < 2 do continue
		model := f[0]
		for x in f[2:] do if strings.has_prefix(x, "model:") do model = x[6:]
		m, _ := strings.replace_all(model, "_", " ", context.temp_allocator)
		append(&mir.devices, Device{strings.clone(f[0]), strings.clone(f[1]), strings.clone(m)})
	}
	mir.dev_rev += 1
}

// A copy of the list in the temp allocator.
devices_now :: proc() -> []Device {
	sync.mutex_lock(&mir.dmu)
	defer sync.mutex_unlock(&mir.dmu)
	out := make([]Device, len(mir.devices), context.temp_allocator)
	for d, i in mir.devices {
		out[i] = {strings.clone(d.serial, context.temp_allocator), strings.clone(d.state, context.temp_allocator), strings.clone(d.model, context.temp_allocator)}
	}
	return out
}

device_select :: proc(serial: string) {
	if serial == mir.serial do return
	// a hot swap needs to know what the device runs: another device starts from an install.
	// When it is only gone, kun waits for it.
	@(static) last: string // the last real one
	if serial != "" && serial != last {
		if last != "" do hr_reset()
		delete(last)
		last = strings.clone(serial)
	}
	delete(mir.serial)
	mir.serial = strings.clone(serial)
	if serial == "" do os.unset_env("ANDROID_SERIAL")
	else do _ = os.set_env("ANDROID_SERIAL", serial)
	mirror_stop()
	if mir.open && serial != "" do mir.want = true
}

device_ready :: proc() -> bool {
	for d in devices_now() do if d.serial == mir.serial do return d.state == "device"
	return false
}

@(private = "file")
sdk_emulator :: proc() -> string {
	for k in ([]string{"ANDROID_HOME", "ANDROID_SDK_ROOT"}) {
		if v, ok := os.lookup_env(k, context.temp_allocator); ok && v != "" {
			p := strings.concatenate({v, "/emulator/emulator"}, context.temp_allocator)
			if os.exists(p) do return p
		}
	}
	home, _ := os.lookup_env("HOME", context.temp_allocator)
	for p in ([]string{strings.concatenate({home, "/Android/Sdk/emulator/emulator"}, context.temp_allocator), "/opt/android-sdk/emulator/emulator"}) {
		if os.exists(p) do return p
	}
	return "emulator"
}

@(private = "file")
avds_load :: proc() {
	if mir.avds_known do return
	mir.avds_known = true
	home, _ := os.lookup_env("HOME", context.temp_allocator)
	dir := strings.concatenate({home, "/.android/avd"}, context.temp_allocator)
	if v, ok := os.lookup_env("ANDROID_AVD_HOME", context.temp_allocator); ok do dir = v
	infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	for fi in infos do if strings.has_suffix(fi.name, ".ini") do append(&mir.avds, strings.clone(strings.trim_suffix(fi.name, ".ini")))
}

@(private = "file")
emulator_start :: proc(avd: string) {
	devnull, _ := os.open("/dev/null", {.Read, .Write})
	defer if devnull != nil do os.close(devnull)
	// headless: the panel is its screen
	p, err := os.process_start({command = {sdk_emulator(), "-avd", avd, "-no-window", "-no-audio", "-no-boot-anim", "-gpu", "auto"}, stdin = devnull, stdout = devnull, stderr = devnull})
	if err != nil {
		set_status(fmt.tprintf("The emulator did not start: %v", err))
		return
	}
	append(&mir.emulators, p)
	mir.want = true
	set_status(fmt.tprintf("Starting emulator %s… (the first boot can take up to a minute)", avd))
}

// ---- panel life cycle ----------------------------------------------------------------

mirror_toggle :: proc() {
	if mir.open do mirror_close()
	else do mirror_open()
}

mirror_open :: proc() {
	if !mir.open do config_set("device_panel", "1")
	mir.open = true
	avds_load()
	if mir.cur == nil do mir.want = true
	mir.retry_at = 0
}

mirror_close :: proc() {
	config_set("device_panel", "0")
	mir.open = false
	mir.focus = false
	mir.want = false
	mirror_stop()
}

// Run (Shift+F10): shows the device. False = no device yet; the run starts by itself when one is ready.
mirror_before_run :: proc() -> bool {
	mirror_tick(rl.GetTime())
	mirror_open()
	if device_ready() do return true
	mir.run_wait = true
	set_status("No device ready — connect a phone or pick an emulator in the right panel; Run will then continue by itself")
	return false
}

@(private = "file")
mirror_stop :: proc() {
	mir.focus = false
	mir.touching = false
	m := mir.cur
	if m == nil do return
	mir.cur = nil
	sync.mutex_lock(&m.mu)
	m.quit = true
	if m.has_video do net.shutdown(m.video, .Both)
	if m.has_ctrl do net.shutdown(m.control, .Both)
	sync.mutex_unlock(&m.mu)
	append(&mir.closing, m)
}

@(private = "file")
mirror_reap :: proc() {
	for i := len(mir.closing) - 1; i >= 0; i -= 1 {
		m := mir.closing[i]
		sync.mutex_lock(&m.mu)
		dead := m.dead
		sync.mutex_unlock(&m.mu)
		if !dead do continue
		thread.join(m.worker)
		thread.destroy(m.worker)
		delete(m.serial)
		delete(m.server)
		delete(m.version)
		delete(m.err)
		delete(m.buf)
		free(m)
		unordered_remove(&mir.closing, i)
	}
}

// Every loop iteration (also without a redraw). True = the panel has something new to show.
mirror_tick :: proc(now: f64) -> (redraw: bool) {
	mirror_reap()
	sync.mutex_lock(&mir.dmu)
	rev := mir.dev_rev
	sync.mutex_unlock(&mir.dmu)
	if rev != mir.seen_rev {
		mir.seen_rev = rev
		redraw = true
		list := devices_now()
		present := false
		for d in list do if d.serial == mir.serial && d.state == "device" do present = true
		if !present {
			next := ""
			// an ANDROID_SERIAL the IDE was started with is binding; else the last used device, then the first one
			for want in ([]string{mir.pinned != "" ? mir.pinned : config_get("device")}) {
				for d in list do if next == "" && want != "" && d.serial == want && d.state == "device" do next = d.serial
			}
			if mir.pinned == "" do for d in list do if next == "" && d.state == "device" do next = d.serial
			device_select(next)
		}
		mir.retry_at = 0
	}
	if m := mir.cur; m != nil {
		@(static) last_state: Mirror_State
		sync.mutex_lock(&m.mu)
		if m.fresh || m.state != last_state do redraw = true
		last_state = m.state
		failed := m.state == .Failed
		sync.mutex_unlock(&m.mu)
		if failed do mir.focus = false
	}
	if mir.open && mir.want && mir.cur == nil && now >= mir.retry_at && mir.serial != "" && device_ready() {
		mir.want = false
		redraw = true
		mirror_start()
	}
	if mir.run_wait && !build_busy() && device_ready() {
		mir.run_wait = false
		do_run()
		redraw = true
	}
	return
}

mirror_shutdown :: proc() {
	mirror_stop()
	for i := 0; i < 200 && len(mir.closing) > 0; i += 1 {
		mirror_reap()
		time.sleep(10 * time.Millisecond)
	}
	// headless emulators would stay behind invisibly
	for p in mir.emulators do _ = os.process_terminate(p)
	for p in mir.emulators do _, _ = os.process_wait(p, 5 * time.Second)
}

// ---- session worker --------------------------------------------------------------------

@(private = "file")
find_scrcpy :: proc() -> (server, version, err: string) {
	exe := ""
	if path, ok := os.lookup_env("PATH", context.temp_allocator); ok {
		for d in strings.split(path, ":", context.temp_allocator) {
			p := strings.concatenate({d, "/scrcpy"}, context.temp_allocator)
			if d != "" && os.is_file(p) {
				exe = p
				break
			}
		}
	}
	if exe == "" do return "", "", "scrcpy not found. Install it (4.0 or newer): github.com/Genymobile/scrcpy"
	cands := make([dynamic]string, context.temp_allocator)
	if v, ok := os.lookup_env("SCRCPY_SERVER_PATH", context.temp_allocator); ok do append(&cands, v)
	real := exe
	for _ in 0 ..< 8 {
		l, e := os.read_link(real, context.temp_allocator)
		if e != nil || l == "" do break
		real = strings.has_prefix(l, "/") ? l : strings.concatenate({filepath.dir(real), "/", l}, context.temp_allocator)
	}
	dir := filepath.dir(real)
	append(&cands, strings.concatenate({dir, "/scrcpy-server"}, context.temp_allocator))
	append(&cands, strings.concatenate({dir, "/../share/scrcpy/scrcpy-server"}, context.temp_allocator))
	append(&cands, "/usr/share/scrcpy/scrcpy-server", "/usr/local/share/scrcpy/scrcpy-server")
	for p in cands do if os.is_file(p) {
		server = p
		break
	}
	if server == "" do return "", "", "scrcpy-server file not found (point SCRCPY_SERVER_PATH to it)"
	out, _ := run_capture({exe, "--version"}, "", context.temp_allocator) // "scrcpy 5.1 <https://…>"
	f := strings.fields(out, context.temp_allocator)
	if len(f) < 2 do return "", "", "could not read the scrcpy version"
	version = f[1]
	if strconv_atoi(version) < 4 do return "", "", fmt.tprintf("scrcpy %s is too old — 4.0 or newer is required", version)
	return
}

@(private = "file")
mirror_start :: proc() {
	m := new(Mirror)
	m.serial = strings.clone(mir.serial)
	m.max_size = strconv_atoi(config_get("mirror_size", "1024"))
	m.max_fps = strconv_atoi(config_get("mirror_fps", "60"))
	m.state = .Starting
	mir.cur = m
	config_set("device", mir.serial)
	m.worker = thread.create_and_start_with_data(m, mirror_worker)
}

@(private = "file")
quitting :: proc(m: ^Mirror) -> bool {
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	return m.quit
}

@(private = "file")
mirror_worker :: proc(data: rawptr) {
	m := cast(^Mirror)data
	err := mirror_session(m)
	sync.mutex_lock(&m.mu)
	if m.has_video do net.close(m.video)
	if m.has_ctrl do net.close(m.control)
	m.has_video, m.has_ctrl = false, false
	m.err = strings.clone(err)
	m.state = .Failed
	m.dead = true
	sync.mutex_unlock(&m.mu)
	free_all(context.temp_allocator)
}

@(private = "file")
adb :: proc(m: ^Mirror, args: ..string) -> (out: string, code: int) {
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, "adb", "-s", m.serial)
	append(&cmd, ..args)
	return run_capture(cmd[:], "", context.temp_allocator)
}

@(private = "file")
be32 :: proc(b: []u8) -> u32 {
	return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])
}

@(private = "file")
mirror_session :: proc(m: ^Mirror) -> (err: string) {
	server, version, ferr := find_scrcpy()
	if ferr != "" do return ferr
	av: Av
	if !av_load(&av) do return "libavcodec (ffmpeg) not found"

	// an emulator is a "device" for adb long before its services run
	for i := 0; ; i += 1 {
		if quitting(m) do return ""
		out, _ := adb(m, "shell", "getprop", "sys.boot_completed")
		if out == "1" do break
		if i > 240 do return "The device did not finish booting"
		time.sleep(500 * time.Millisecond)
	}
	JAR :: "/data/local/tmp/kotlin-studio-scrcpy.jar"
	if _, code := adb(m, "push", server, JAR); code != 0 do return "could not push scrcpy-server to the device"
	scid := u32(time.to_unix_nanoseconds(time.now()) / 1000) & 0x7fffffff
	port_s, code := adb(m, "forward", "tcp:0", fmt.tprintf("localabstract:scrcpy_%08x", scid))
	port := strconv_atoi(port_s)
	if code != 0 || port == 0 do return "adb forward failed"
	forwarded := true
	unforward :: proc(m: ^Mirror, port: int, on: ^bool) {
		if on^ do adb(m, "forward", "--remove", fmt.tprintf("tcp:%d", port))
		on^ = false
	}
	defer unforward(m, port, &forwarded)

	devnull, _ := os.open("/dev/null", {.Read, .Write})
	defer if devnull != nil do os.close(devnull)
	srv, serr := os.process_start(
		{
			command = {
				"adb", "-s", m.serial, "shell", "CLASSPATH=" + JAR, "app_process", "/", "com.genymobile.scrcpy.Server", version,
				fmt.tprintf("scid=%08x", scid), "log_level=warn", "tunnel_forward=true", "audio=false", "video_codec=h264",
				"clipboard_autosync=false", fmt.tprintf("max_size=%d", m.max_size), fmt.tprintf("max_fps=%d", m.max_fps),
			},
			stdin = devnull,
			stdout = devnull,
			stderr = devnull,
		},
	)
	if serr != nil do return "scrcpy-server did not start"
	defer {
		// the server exits by itself once its sockets close (and restores what it changed)
		if _, werr := os.process_wait(srv, time.Second); werr != nil {
			_ = os.process_kill(srv)
			_, _ = os.process_wait(srv)
		}
	}

	// adb accepts the forwarded connection even while nothing listens on the device yet:
	// only the dummy byte proves that the server is there
	video: net.TCP_Socket
	connected := false
	for _ in 0 ..< 300 {
		if quitting(m) do return ""
		if s, e := net.dial_tcp_from_endpoint({net.IP4_Loopback, port}); e == nil {
			b: [1]u8
			if recv_all(s, b[:]) {
				video = s
				connected = true
				break
			}
			net.close(s)
		}
		time.sleep(100 * time.Millisecond)
	}
	if !connected do return "scrcpy-server is not responding"
	ctrl, cerr := net.dial_tcp_from_endpoint({net.IP4_Loopback, port})
	// open connections stay; without the forward nothing is left behind if the IDE is killed
	unforward(m, port, &forwarded)
	sync.mutex_lock(&m.mu)
	m.video, m.has_video = video, true
	if cerr == nil {
		m.control, m.has_ctrl = ctrl, true
		net.set_option(ctrl, .TCP_Nodelay, true)
		net.set_option(ctrl, .Send_Timeout, 200 * time.Millisecond) // written from the UI thread
	}
	quit := m.quit
	sync.mutex_unlock(&m.mu)
	if quit do return ""
	if cerr != nil do return "could not open the control channel"

	name: [64]u8
	codec: [4]u8
	if !recv_all(video, name[:]) || !recv_all(video, codec[:]) do return "Connection to the device lost"
	if string(codec[:]) != "h264" do return "The device did not provide an H.264 stream"

	dec := av.find_decoder("h264")
	if dec == nil do return "ffmpeg has no H.264 decoder"
	ctx := av.alloc_context(dec)
	defer av.free_context(&ctx)
	av.opt_set(ctx, "flags", "low_delay", 0)
	av.opt_set(ctx, "threads", "1", 0) // frame threading would add latency
	if av.open2(ctx, dec, nil) < 0 do return "could not open the H.264 decoder"
	pkt := av.packet_alloc()
	defer av.packet_free(&pkt)
	frame := av.frame_alloc()
	defer av.frame_free(&frame)

	config_data: [dynamic]u8 // SPS/PPS, prepended to the next packet
	defer delete(config_data)
	head: [12]u8
	for {
		if !recv_all(video, head[:]) do break
		if head[0] & 0x80 != 0 { 	// session: (new) capture size
			sync.mutex_lock(&m.mu)
			m.w, m.h = int(be32(head[4:])), int(be32(head[8:]))
			sync.mutex_unlock(&m.mu)
			continue
		}
		size := int(be32(head[8:]))
		if size <= 0 || size > 32 << 20 do return "The video stream is corrupted"
		if head[0] & 0x40 != 0 {
			resize(&config_data, size)
			if !recv_all(video, config_data[:]) do break
			continue
		}
		pre := len(config_data)
		if av.new_packet(pkt, c.int(pre + size)) < 0 do return "out of memory"
		dst := ([^]u8)(pkt.data)[:pre + size]
		copy(dst, config_data[:])
		clear(&config_data)
		if !recv_all(video, dst[pre:]) do break
		sent := av.send_packet(ctx, pkt)
		av.packet_unref(pkt)
		if sent < 0 do continue // a damaged packet: the next key frame repairs the picture
		for av.receive_frame(ctx, frame) == 0 do publish_frame(m, &av, ctx, frame)
	}
	if quitting(m) do return ""
	return "Connection to the device lost"
}

@(private = "file")
publish_frame :: proc(m: ^Mirror, av: ^Av, ctx: rawptr, f: ^AVFrame) {
	if f.format != 0 && f.format != 12 do return // yuv420p / yuvj420p
	w, h := int(f.width), int(f.height)
	cw, ch := (w + 1) / 2, (h + 1) / 2
	space, range: i64
	av.opt_get_int(ctx, "colorspace", 0, &space)
	av.opt_get_int(ctx, "color_range", 0, &range)
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	if n := w * h + 2 * cw * ch; len(m.buf) != n {
		delete(m.buf)
		m.buf = make([]u8, n)
	}
	off := 0
	for p in 0 ..< 3 {
		pw, ph := p == 0 ? w : cw, p == 0 ? h : ch
		for y in 0 ..< ph {
			mem.copy_non_overlapping(&m.buf[off], f.data[p][y * int(f.linesize[p]):], pw)
			off += pw
		}
	}
	m.fw, m.fh = w, h
	m.full_range = f.format == 12 || range == 2
	m.bt709 = space == 1
	m.fresh = true
	m.frames += 1
	m.state = .Live
}

// ---- libavcodec ------------------------------------------------------------------------
// Only the leading fields, whose layout has been stable since ffmpeg 4.

@(private = "file")
AVFrame :: struct {
	data:          [8][^]u8,
	linesize:      [8]c.int,
	extended_data: rawptr,
	width, height: c.int,
	nb_samples:    c.int,
	format:        c.int,
}

@(private = "file")
AVPacket :: struct {
	buf:      rawptr,
	pts, dts: i64,
	data:     rawptr,
	size:     c.int,
}

@(private = "file")
Av :: struct {
	find_decoder:  proc "c" (name: cstring) -> rawptr,
	alloc_context: proc "c" (codec: rawptr) -> rawptr,
	free_context:  proc "c" (ctx: ^rawptr),
	open2:         proc "c" (ctx, codec, opts: rawptr) -> c.int,
	packet_alloc:  proc "c" () -> ^AVPacket,
	packet_free:   proc "c" (p: ^^AVPacket),
	packet_unref:  proc "c" (p: ^AVPacket),
	new_packet:    proc "c" (p: ^AVPacket, size: c.int) -> c.int,
	send_packet:   proc "c" (ctx: rawptr, p: ^AVPacket) -> c.int,
	receive_frame: proc "c" (ctx: rawptr, f: ^AVFrame) -> c.int,
	frame_alloc:   proc "c" () -> ^AVFrame,
	frame_free:    proc "c" (f: ^^AVFrame),
	opt_set:       proc "c" (obj: rawptr, name, val: cstring, flags: c.int) -> c.int,
	opt_get_int:   proc "c" (obj: rawptr, name: cstring, flags: c.int, out: ^i64) -> c.int,
}

@(private = "file")
av_load :: proc(av: ^Av) -> bool {
	// codec and util sonames move together (ffmpeg 9 … 5)
	for v in ([][2]int{{63, 61}, {62, 60}, {61, 59}, {60, 58}, {59, 57}}) {
		lc, ok := dynlib.load_library(fmt.tprintf("libavcodec.so.%d", v[0]))
		if !ok do continue
		lu, ok2 := dynlib.load_library(fmt.tprintf("libavutil.so.%d", v[1]))
		if !ok2 do continue
		get :: proc(lib: dynlib.Library, name: string, p: ^$T) -> bool {
			a, found := dynlib.symbol_address(lib, name)
			p^ = transmute(T)a
			return found
		}
		return(
			get(lc, "avcodec_find_decoder_by_name", &av.find_decoder) &&
			get(lc, "avcodec_alloc_context3", &av.alloc_context) &&
			get(lc, "avcodec_free_context", &av.free_context) &&
			get(lc, "avcodec_open2", &av.open2) &&
			get(lc, "av_packet_alloc", &av.packet_alloc) &&
			get(lc, "av_packet_free", &av.packet_free) &&
			get(lc, "av_packet_unref", &av.packet_unref) &&
			get(lc, "av_new_packet", &av.new_packet) &&
			get(lc, "avcodec_send_packet", &av.send_packet) &&
			get(lc, "avcodec_receive_frame", &av.receive_frame) &&
			get(lu, "av_frame_alloc", &av.frame_alloc) &&
			get(lu, "av_frame_free", &av.frame_free) &&
			get(lu, "av_opt_set", &av.opt_set) &&
			get(lu, "av_opt_get_int", &av.opt_get_int) \
		)
	}
	return false
}

// ---- control messages (big-endian) -------------------------------------------------------

@(private = "file")
Msg :: struct {
	b: [dynamic]u8,
}

@(private = "file")
put :: proc(o: ^Msg, v: u64, bytes: int) {
	for i := bytes - 1; i >= 0; i -= 1 do append(&o.b, u8(v >> uint(8 * i)))
}

@(private = "file")
msg :: proc(kind: u8) -> Msg {
	o := Msg{make([dynamic]u8, context.temp_allocator)}
	append(&o.b, kind)
	return o
}

@(private = "file")
ctl_send :: proc(o: Msg) {
	m := mir.cur
	if m == nil do return
	sync.mutex_lock(&m.mu)
	s, ok := m.control, m.has_ctrl && m.state == .Live
	sync.mutex_unlock(&m.mu)
	// the socket is only closed by the worker after it stopped being Live; a lost race is a failed send
	if ok do send_all(s, o.b[:])
}

@(private = "file")
put_pos :: proc(o: ^Msg, p: [2]i32) {
	m := mir.cur
	sync.mutex_lock(&m.mu)
	w, h := m.w, m.h
	sync.mutex_unlock(&m.mu)
	put(o, u64(u32(p.x)), 4)
	put(o, u64(u32(p.y)), 4)
	put(o, u64(w), 2)
	put(o, u64(h), 2)
}

@(private = "file")
send_touch :: proc(action: u8, p: [2]i32) {
	if mir.cur == nil do return
	o := msg(2)
	put(&o, u64(action), 1)
	put(&o, transmute(u64)i64(-2), 8) // generic finger
	put_pos(&o, p)
	put(&o, action == 1 ? 0 : 0xffff, 2)
	put(&o, 0, 4)
	put(&o, 0, 4)
	ctl_send(o)
}

@(private = "file")
send_scroll :: proc(p: [2]i32, v: rl.Vector2) {
	if mir.cur == nil do return
	fix :: proc(f: f32) -> u64 {return u64(transmute(u16)i16(clamp(f / 16, -1, 1) * 32767))}
	o := msg(3)
	put_pos(&o, p)
	put(&o, fix(v.x), 2)
	put(&o, fix(v.y), 2)
	put(&o, 0, 4)
	ctl_send(o)
}

// A key press + release. KEYCODE_* values.
send_key :: proc(key: u32, meta: u32 = 0) {
	for action in 0 ..= 1 {
		o := msg(0)
		put(&o, u64(action), 1)
		put(&o, u64(key), 4)
		put(&o, 0, 4)
		put(&o, u64(meta), 4)
		ctl_send(o)
	}
}

// Sets the device clipboard and pastes it (any Unicode text).
@(private = "file")
send_paste :: proc(s: string) {
	t := s[:min(len(s), 200_000)]
	o := msg(9)
	put(&o, 0, 8)
	put(&o, 1, 1)
	put(&o, u64(len(t)), 4)
	append(&o.b, ..transmute([]u8)t)
	ctl_send(o)
}

@(private = "file")
send_text :: proc(s: string) {
	for r in s do if r > 126 { 	// key injection only knows ASCII
		send_paste(s)
		return
	}
	rest := s
	for len(rest) > 0 {
		n := min(len(rest), 300)
		o := msg(1)
		put(&o, u64(n), 4)
		append(&o.b, ..transmute([]u8)rest[:n])
		ctl_send(o)
		rest = rest[n:]
	}
}

// Keyboard while the device has the focus (called after the IDE's global shortcuts).
mirror_keys :: proc(ctrl, shift, alt: bool) {
	META_SHIFT :: 1
	META_CTRL :: 0x1000
	if ctrl && !alt {
		if rl.IsKeyPressed(.V) do if s := string(rl.GetClipboardText()); s != "" do send_paste(s)
		for k in ([][2]u32{{u32(rl.KeyboardKey.A), 29}, {u32(rl.KeyboardKey.C), 31}, {u32(rl.KeyboardKey.X), 52}, {u32(rl.KeyboardKey.Z), 54}}) {
			if rl.IsKeyPressed(rl.KeyboardKey(k[0])) do send_key(k[1], META_CTRL)
		}
		drain_chars()
		return
	}
	sb := strings.builder_make(context.temp_allocator)
	for r := get_char(); r != 0; r = get_char() do strings.write_rune(&sb, r)
	if s := strings.to_string(sb); s != "" do send_text(s)
	Map :: struct {
		k: rl.KeyboardKey,
		a: u32,
	}
	for e in ([]Map{{.ENTER, 66}, {.KP_ENTER, 66}, {.BACKSPACE, 67}, {.DELETE, 112}, {.TAB, 61}, {.UP, 19}, {.DOWN, 20}, {.LEFT, 21}, {.RIGHT, 22}, {.HOME, 122}, {.END, 123}, {.PAGE_UP, 92}, {.PAGE_DOWN, 93}, {.ESCAPE, 4}}) {
		if hit(e.k) do send_key(e.a, shift ? META_SHIFT : 0)
	}
}

// ---- drawing -----------------------------------------------------------------------------

@(private = "file")
YUV_FS :: `#version 330
in vec2 fragTexCoord;
in vec4 fragColor;
uniform sampler2D texture0;
uniform sampler2D texU;
uniform sampler2D texV;
uniform int mode; // 1 = full range, 2 = BT.709
out vec4 finalColor;
void main() {
	float y = texture(texture0, fragTexCoord).r;
	float u = texture(texU, fragTexCoord).r - 0.5;
	float v = texture(texV, fragTexCoord).r - 0.5;
	if ((mode & 1) == 0) { y = (y - 0.0627451) * 1.1643836; u *= 1.1383929; v *= 1.1383929; }
	vec3 c = (mode & 2) != 0
		? vec3(y + 1.5748 * v, y - 0.187324 * u - 0.468124 * v, y + 1.8556 * u)
		: vec3(y + 1.402 * v, y - 0.344136 * u - 0.714136 * v, y + 1.772 * u);
	finalColor = vec4(clamp(c, 0.0, 1.0), 1.0);
}`

@(private = "file")
upload :: proc(m: ^Mirror) -> (ok: bool, mode: i32) {
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	if m.fw == 0 do return false, 0
	mode = (m.full_range ? 1 : 0) | (m.bt709 ? 2 : 0)
	sizes := [3][2]int{{m.fw, m.fh}, {(m.fw + 1) / 2, (m.fh + 1) / 2}, {(m.fw + 1) / 2, (m.fh + 1) / 2}}
	if mir.tw != m.fw || mir.th != m.fh {
		off := 0
		for &t, i in mir.tex {
			if t.id != 0 do rl.UnloadTexture(t)
			t = rl.LoadTextureFromImage({raw_data(m.buf[off:]), i32(sizes[i].x), i32(sizes[i].y), 1, .UNCOMPRESSED_GRAYSCALE})
			rl.SetTextureFilter(t, .BILINEAR)
			rl.SetTextureWrap(t, .CLAMP)
			off += sizes[i].x * sizes[i].y
		}
		mir.tw, mir.th = m.fw, m.fh
	} else if m.fresh {
		off := 0
		for t, i in mir.tex {
			rl.UpdateTexture(t, raw_data(m.buf[off:]))
			off += sizes[i].x * sizes[i].y
		}
	}
	m.fresh = false
	return true, mode
}

// The right-hand tool window; r is its whole area.
draw_mirror :: proc(r: rl.Rectangle, now: f64) {
	rect(r.x, r.y, r.width, r.height, th.mantle)
	list := devices_now()
	name := "Device"
	for d in list do if d.serial == mir.serial do name = d.model
	BH: f32 = 28
	by := r.y + 4
	// header: the device (a click selects the next one), reconnect, close
	many := len(list) > 1
	label := clip_end(name, max(40, r.width - 150))
	if c, _ := tbutton(IC_PHONE, label, r.x + 6, by, BH, icon_col = th.green, tip = many ? "Next device" : mir.serial); c && many {
		at := 0
		for d, i in list do if d.serial == mir.serial do at = i
		for i in 1 ..< len(list) {
			d := list[(at + i) % len(list)]
			if d.state != "device" do continue
			device_select(d.serial)
			break
		}
	}
	bx := r.x + r.width - 6 - btn_w(IC_CLOSE, "")
	if c, _ := tbutton(IC_CLOSE, "", bx, by, BH, tip = "Close panel  (Alt+7)"); c {
		mirror_close()
		return
	}
	bx -= btn_w(IC_RESTART, "") + 2
	if c, _ := tbutton(IC_RESTART, "", bx, by, BH, tip = "Reconnect"); c {
		mirror_stop()
		mir.want = true
		mir.retry_at = 0
	}

	NAV :: 40
	body := rl.Rectangle{r.x + 8, r.y + PANEL_HEAD + 4, r.width - 16, r.height - PANEL_HEAD - 4 - NAV}
	mir.video_rect = {}
	m := mir.cur
	state := Mirror_State.Off
	err := ""
	if m != nil {
		sync.mutex_lock(&m.mu)
		state = m.state
		err = strings.clone(m.err, context.temp_allocator)
		sync.mutex_unlock(&m.mu)
	}
	#partial switch state {
	case .Live:
		if ok, mode := upload(m); ok {
			k := min(body.width / f32(mir.tw), body.height / f32(mir.th))
			w, h := f32(int(f32(mir.tw) * k)), f32(int(f32(mir.th) * k))
			vr := rl.Rectangle{f32(int(body.x + (body.width - w) / 2)), f32(int(body.y + (body.height - h) / 2)), w, h}
			mir.video_rect = vr
			rrect({vr.x - 2, vr.y - 2, vr.width + 4, vr.height + 4}, 4, mir.focus ? th.accent : th.border)
			if !mir.shader_ok {
				mir.shader = rl.LoadShaderFromMemory(nil, YUV_FS)
				mir.loc = {rl.GetShaderLocation(mir.shader, "texU"), rl.GetShaderLocation(mir.shader, "texV"), rl.GetShaderLocation(mir.shader, "mode")}
				mir.shader_ok = true
			}
			md := mode
			rl.BeginShaderMode(mir.shader)
			rl.SetShaderValue(mir.shader, mir.loc[2], &md, .INT)
			rl.SetShaderValueTexture(mir.shader, mir.loc[0], mir.tex[1])
			rl.SetShaderValueTexture(mir.shader, mir.loc[1], mir.tex[2])
			rl.DrawTexturePro(mir.tex[0], {0, 0, f32(mir.tw), f32(mir.th)}, vr, {}, 0, rl.WHITE)
			rl.EndShaderMode()
			mirror_mouse(m, vr)
		}
	case .Starting:
		text("Connecting to the screen…", body.x + 8, body.y + 8, th.dim)
	case .Failed:
		y := wrap(err, body.x + 8, body.y + 8, body.width - 16, th.err)
		if ui_button("Reconnect", {body.x + 8, y + 10, min(body.width - 16, 180), 34}, primary = true) {
			mirror_stop()
			mir.want = true
		}
	case .Off:
		draw_no_device(body, list)
	}

	// navigation bar
	if state == .Live {
		x := r.x + 8
		ny := r.y + r.height - NAV + 5
		Nav :: struct {
			icon, tip: string,
			key:       u32,
		}
		for n in ([]Nav{{IC_BACK, "Back  (Esc / right click)", 4}, {IC_HOME, "Home", 3}, {IC_SQUARE, "Recent apps", 187}, {IC_VOL_DOWN, "Volume down", 25}, {IC_VOL_UP, "Volume up", 24}, {IC_POWER, "Screen on / off", 26}, {IC_ROTATE, "Rotate", 0}}) {
			if x + btn_w(n.icon, "") > r.x + r.width do break
			c, w := tbutton(n.icon, "", x, ny, 30, tip = n.tip)
			if c {
				if n.key == 0 do ctl_send(msg(11))
				else do send_key(n.key)
			}
			x += w + 2
		}
	}
}

@(private = "file")
wrap :: proc(s: string, x, y, w: f32, col: rl.Color) -> f32 {
	line := ""
	yy := y
	for word in strings.fields(s, context.temp_allocator) {
		t := line == "" ? word : fmt.tprintf("%s %s", line, word)
		if text_w(t) > w && line != "" {
			text(line, x, yy, col)
			yy += app.lh
			line = word
		} else do line = t
	}
	text(line, x, yy, col)
	return yy + app.lh
}

@(private = "file")
draw_no_device :: proc(body: rl.Rectangle, list: []Device) {
	x, w := body.x + 8, body.width - 16
	y := body.y + 8
	for d in list {
		hint := d.state
		switch d.state {
		case "unauthorized":
			hint = "accept the USB debugging prompt on the phone"
		case "offline":
			hint = "starting / not responding"
		case "device":
			hint = "ready"
		}
		y = wrap(fmt.tprintf("%s — %s", d.model, hint), x, y, w, d.state == "device" ? th.text : th.warn) + 4
	}
	if len(list) == 0 do y = wrap("No device connected. Connect a phone with USB debugging enabled or start an emulator:", x, y, w, th.dim) + 8
	if len(mir.avds) == 0 do return
	for a in mir.avds {
		if ui_button(fmt.tprintf("%s  %s", IC_PLAY, clip_end(a, w - 60)), {x, y, w, 34}) do emulator_start(a)
		y += 40
	}
}

// Mouse → touch. The panel takes the keyboard on a click and gives it back on a click elsewhere.
@(private = "file")
mirror_mouse :: proc(m: ^Mirror, vr: rl.Rectangle) {
	p := mouse()
	sync.mutex_lock(&m.mu)
	w, h := f32(m.w), f32(m.h)
	sync.mutex_unlock(&m.mu)
	over := rl.CheckCollisionPointRec(p, vr)
	at := [2]i32{i32(clamp((p.x - vr.x) / vr.width * w, 0, w - 1)), i32(clamp((p.y - vr.y) / vr.height * h, 0, h - 1))}
	if mouse_pressed() {
		mir.focus = over
		if over {
			app.pop.kind = .None
			mir.touching = true
			mir.touch_last = at
			send_touch(0, at)
		}
	} else if mir.touching {
		if !rl.IsMouseButtonDown(.LEFT) || ui_modal {
			mir.touching = false
			send_touch(1, mir.touch_last)
		} else if at != mir.touch_last {
			mir.touch_last = at
			send_touch(2, at)
		}
	}
	if over {
		if rl.IsMouseButtonPressed(.RIGHT) do send_key(4)
		if v := rl.GetMouseWheelMoveV(); v != {} do send_scroll(at, v)
	}
}

// STUDIO_* tests: how many frames arrived.
mirror_frames :: proc() -> int {
	m := mir.cur
	if m == nil do return 0
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	return m.frames
}

@(private = "file")
_ :: runtime.Allocator
