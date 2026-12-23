package studio

// The kun binary: the engine behind Run / Apply Changes (hotreload.odin), the language
// server (`kun lsp`, lsp.odin) and new projects (`kun new`, wizard.odin).

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

KUN_MISSING :: "kun was not found: run ./build.sh, add it to PATH or set KUN"

// The directory of the running executable (symbolic links resolved).
@(private = "file")
exe_dir :: proc() -> string {
	if l, err := os.read_link("/proc/self/exe", context.temp_allocator); err == nil && l != "" do return dir_of(l)
	return dir_of(os.args[0])
}

// Finds a tool: the environment variable `env` (binding when it is set), next to the
// executable, PATH. The result is absolute, because children run in the project's
// directory, and allocated; "" = not found.
@(private = "file")
tool_find :: proc(env, name: string) -> string {
	abs :: proc(p: string) -> string {
		if a, err := filepath.abs(p, context.allocator); err == nil do return a
		return strings.clone(p)
	}
	if v, ok := os.lookup_env(env, context.temp_allocator); ok && v != "" do return os.is_file(v) ? abs(v) : ""
	if p := fmt.tprintf("%s/%s", exe_dir(), name); os.is_file(p) do return abs(p)
	path, _ := os.lookup_env("PATH", context.temp_allocator)
	for d in strings.split(path, ":", context.temp_allocator) {
		if d == "" do continue
		if p := fmt.tprintf("%s/%s", d, name); os.is_file(p) do return abs(p)
	}
	return ""
}

kun_find :: proc() -> string {
	return tool_find("KUN", "kun")
}

// The language server's command line: KOTLIN_LSP if it is set, else `kun lsp`, else a
// separate kotlin-lsp. Empty if there is none.
lsp_command :: proc(kun: string) -> []string {
	override, _ := os.lookup_env("KOTLIN_LSP", context.temp_allocator)
	exe := ""
	if override == "" && kun != "" {
		cmd := make([]string, 2)
		cmd[0], cmd[1] = kun, "lsp"
		return cmd
	}
	exe = tool_find("KOTLIN_LSP", "kotlin-lsp")
	if exe == "" do return nil
	cmd := make([]string, 1)
	cmd[0] = exe
	return cmd
}

// Creates a project with `kun new`; returns "" or an error message (temp allocator).
// Takes a moment: not for the UI thread.
kun_new :: proc(kun: string, spec: Project_Spec) -> string {
	if kun == "" do return KUN_MISSING
	ids := [Template]string {
		.Compose = "compose",
		.Views   = "views",
		.None    = "none",
		.Kmp     = "kmp",
	}
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, kun, "new", spec.name, "--json", "--yes", "--template", ids[spec.template], "--package", spec.pkg, "--dir", spec.location, "--min-sdk", fmt.tprint(spec.min_sdk))
	if spec.template == .Kmp && !spec.compose_ui do append(&cmd, "--no-shared-ui")
	out, code := run_capture(cmd[:], "", context.temp_allocator)
	v, perr := json.parse(transmute([]u8)out, parse_integers = true, allocator = context.temp_allocator)
	if perr != .None do return fmt.tprintf("kun new failed (exit code %d)", code)
	if ok, _ := jget(v, "ok").(json.Boolean); ok do return ""
	msg := jstring(jget(v, "error"))
	if msg == "" do return fmt.tprintf("kun new failed (exit code %d)", code)
	lines := strings.split_lines(msg, context.temp_allocator)
	for &l in lines do l = strings.trim_space(l)
	return strings.join(lines, "; ", context.temp_allocator)
}
