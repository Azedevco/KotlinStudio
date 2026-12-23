package studio

// User settings: a tiny key=value file at ~/.config/kotlin-studio/config
// ($XDG_CONFIG_HOME is honoured). Lines starting with '#' are comments.

import "core:os"
import "core:strings"

config: map[string]string
config_loaded: bool

config_path :: proc(allocator := context.temp_allocator) -> string {
	if p, ok := os.lookup_env("STUDIO_CONFIG", allocator); ok do return p // tests
	dir, err := os.user_config_dir(allocator)
	if err != nil || dir == "" {
		home, _ := os.lookup_env("HOME", allocator)
		dir = strings.concatenate({home, "/.config"}, allocator)
	}
	return strings.concatenate({dir, "/kotlin-studio/config"}, allocator)
}

config_load :: proc() {
	config_loaded = true
	data, err := os.read_entire_file_from_path(config_path(), context.temp_allocator)
	if err != nil do return
	for line in strings.split_lines(string(data), context.temp_allocator) {
		l := strings.trim_space(line)
		if l == "" || l[0] == '#' do continue
		eq := strings.index_byte(l, '=')
		if eq <= 0 do continue
		k := strings.trim_space(l[:eq])
		v := strings.trim_space(l[eq + 1:])
		config_put(k, v)
	}
}

@(private = "file")
config_put :: proc(k, v: string) {
	if old, ok := config[k]; ok {
		delete(old)
		config[k] = strings.clone(v)
	} else {
		config[strings.clone(k)] = strings.clone(v)
	}
}

config_get :: proc(key: string, def := "") -> string {
	if !config_loaded do config_load()
	return config[key] or_else def
}

config_get_bool :: proc(key: string, def := false) -> bool {
	v := config_get(key, def ? "1" : "0")
	return v == "1" || v == "true" || v == "yes" || v == "on"
}

// Smoke-test runs (STUDIO_SHOT / STUDIO_HRTEST) without their own STUDIO_CONFIG must not
// touch the user's settings or recent-projects list: changes stay in memory only.
config_read_only :: proc() -> bool {
	@(static) known, ro: bool
	if !known {
		known = true
		_, shot := os.lookup_env("STUDIO_SHOT", context.temp_allocator)
		_, hr := os.lookup_env("STUDIO_HRTEST", context.temp_allocator)
		_, own := os.lookup_env("STUDIO_CONFIG", context.temp_allocator)
		ro = (shot || hr) && !own
	}
	return ro
}

// Sets a key and rewrites the file (keys sorted for stable output).
config_set :: proc(key, value: string) -> bool {
	if !config_loaded do config_load()
	config_put(key, value)
	if config_read_only() do return true
	keys := make([dynamic]string, context.temp_allocator)
	for k in config do append(&keys, k)
	for i in 1 ..< len(keys) {
		for j := i; j > 0 && keys[j] < keys[j - 1]; j -= 1 do keys[j], keys[j - 1] = keys[j - 1], keys[j]
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "# Kotlin Studio settings (key=value)\n")
	for k in keys {
		strings.write_string(&sb, k)
		strings.write_byte(&sb, '=')
		strings.write_string(&sb, config[k])
		strings.write_byte(&sb, '\n')
	}
	path := config_path()
	dir := path[:strings.last_index_byte(path, '/')]
	os.make_directory_all(dir)
	return os.write_entire_file(path, transmute([]u8)strings.to_string(sb)) == nil
}
