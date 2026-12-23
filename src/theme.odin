package studio

// Colour themes + the small "soft UI" toolkit used by every screen: rounded boxes,
// drop shadows, hover animations, tooltips and Nerd Font file icons.
//
// Every colour the IDE paints comes from `th` (the active Theme). Palettes are the
// published colour values of the respective open-source themes.

import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import rl "libs:raylib"

Theme :: struct {
	id, name:                    string,
	light:                       bool,
	// chrome
	bg, mantle, crust:           rl.Color, // editor / side panels / toolbar + status bar
	surface, surface_hi, border: rl.Color, // popups + buttons / hover / 1px borders
	text, subtext, dim:          rl.Color,
	accent, accent_fg:           rl.Color, // accent fill and the text drawn on it
	sel, curline, caret, search: rl.Color,
	lineno, lineno_cur:          rl.Color,
	shadow:                      rl.Color,
	// named palette (icons, badges, avatars)
	red, orange, yellow, green:  rl.Color,
	cyan, blue, purple, pink:    rl.Color,
	// syntax (lexer + LSP semantic tokens)
	keyword, str, number:        rl.Color,
	comment, annot, func:        rl.Color,
	type, type_param, prop:      rl.Color,
	param, local, enum_member:   rl.Color,
	namespace, operator:         rl.Color,
	// diagnostics
	err, warn, info, hint, ok:   rl.Color,
}

// The active theme.
th: Theme
theme_idx: int
themes: [dynamic]Theme

DEFAULT_THEME :: "catppuccin-mocha"

hx :: proc(v: u32, a: u8 = 255) -> rl.Color {
	return {u8(v >> 16), u8(v >> 8), u8(v), a}
}

mix :: proc(a, b: rl.Color, t: f32) -> rl.Color {
	t := clamp(t, 0, 1)
	l :: proc(x, y: u8, t: f32) -> u8 {return u8(f32(x) + (f32(y) - f32(x)) * t + 0.5)}
	return {l(a.r, b.r, t), l(a.g, b.g, t), l(a.b, b.b, t), l(a.a, b.a, t)}
}

alpha :: proc(c: rl.Color, a: f32) -> rl.Color {
	return {c.r, c.g, c.b, u8(clamp(f32(c.a) * a, 0, 255))}
}

themes_init :: proc() {
	if len(themes) > 0 do return
	// Catppuccin Mocha — https://catppuccin.com/palette
	append(&themes, Theme {
		id = "catppuccin-mocha", name = "Catppuccin Mocha",
		bg = hx(0x1e1e2e), mantle = hx(0x181825), crust = hx(0x11111b),
		surface = hx(0x313244), surface_hi = hx(0x45475a), border = hx(0x313244),
		text = hx(0xcdd6f4), subtext = hx(0xa6adc8), dim = hx(0x7f849c),
		accent = hx(0xcba6f7), accent_fg = hx(0x1e1e2e),
		sel = hx(0x9399b2, 0x48), curline = hx(0xcdd6f4, 0x0c), caret = hx(0xf5e0dc), search = hx(0xf9e2af, 0x40),
		lineno = hx(0x585b70), lineno_cur = hx(0xb4befe), shadow = hx(0x000000, 0x50),
		red = hx(0xf38ba8), orange = hx(0xfab387), yellow = hx(0xf9e2af), green = hx(0xa6e3a1),
		cyan = hx(0x94e2d5), blue = hx(0x89b4fa), purple = hx(0xcba6f7), pink = hx(0xf5c2e7),
		keyword = hx(0xcba6f7), str = hx(0xa6e3a1), number = hx(0xfab387),
		comment = hx(0x9399b2), annot = hx(0xf5c2e7), func = hx(0x89b4fa),
		type = hx(0xf9e2af), type_param = hx(0xf9e2af), prop = hx(0xb4befe),
		param = hx(0xeba0ac), local = hx(0xcdd6f4), enum_member = hx(0x94e2d5),
		namespace = hx(0xf2cdcd), operator = hx(0x89dceb),
		err = hx(0xf38ba8), warn = hx(0xf9e2af), info = hx(0x89dceb), hint = hx(0x94e2d5), ok = hx(0xa6e3a1),
	})
	// Tokyo Night (night) — https://github.com/folke/tokyonight.nvim
	append(&themes, Theme {
		id = "tokyo-night", name = "Tokyo Night",
		bg = hx(0x1a1b26), mantle = hx(0x16161e), crust = hx(0x16161e),
		surface = hx(0x1f2335), surface_hi = hx(0x292e42), border = hx(0x292e42),
		text = hx(0xc0caf5), subtext = hx(0xa9b1d6), dim = hx(0x737aa2),
		accent = hx(0x7aa2f7), accent_fg = hx(0x1a1b26),
		sel = hx(0x283457), curline = hx(0x292e42, 0xa0), caret = hx(0xc0caf5), search = hx(0x3d59a1, 0xb0),
		lineno = hx(0x3b4261), lineno_cur = hx(0x737aa2), shadow = hx(0x000000, 0x60),
		red = hx(0xf7768e), orange = hx(0xff9e64), yellow = hx(0xe0af68), green = hx(0x9ece6a),
		cyan = hx(0x7dcfff), blue = hx(0x7aa2f7), purple = hx(0xbb9af7), pink = hx(0x9d7cd8),
		keyword = hx(0xbb9af7), str = hx(0x9ece6a), number = hx(0xff9e64),
		comment = hx(0x565f89), annot = hx(0xe0af68), func = hx(0x7aa2f7),
		type = hx(0x2ac3de), type_param = hx(0x2ac3de), prop = hx(0x73daca),
		param = hx(0xe0af68), local = hx(0xc0caf5), enum_member = hx(0xff9e64),
		namespace = hx(0x7dcfff), operator = hx(0x89ddff),
		err = hx(0xf7768e), warn = hx(0xe0af68), info = hx(0x0db9d7), hint = hx(0x1abc9c), ok = hx(0x9ece6a),
	})
	// Catppuccin Latte (light)
	append(&themes, Theme {
		id = "catppuccin-latte", name = "Catppuccin Latte", light = true,
		bg = hx(0xeff1f5), mantle = hx(0xe6e9ef), crust = hx(0xdce0e8),
		surface = hx(0xeff1f5), surface_hi = hx(0xccd0da), border = hx(0xccd0da),
		text = hx(0x4c4f69), subtext = hx(0x5c5f77), dim = hx(0x8c8fa1),
		accent = hx(0x8839ef), accent_fg = hx(0xeff1f5),
		sel = hx(0x7c7f93, 0x40), curline = hx(0x4c4f69, 0x0a), caret = hx(0xdc8a78), search = hx(0xdf8e1d, 0x40),
		lineno = hx(0x9ca0b0), lineno_cur = hx(0x7287fd), shadow = hx(0x4c4f69, 0x30),
		red = hx(0xd20f39), orange = hx(0xfe640b), yellow = hx(0xdf8e1d), green = hx(0x40a02b),
		cyan = hx(0x179299), blue = hx(0x1e66f5), purple = hx(0x8839ef), pink = hx(0xea76cb),
		keyword = hx(0x8839ef), str = hx(0x40a02b), number = hx(0xfe640b),
		comment = hx(0x7c7f93), annot = hx(0xea76cb), func = hx(0x1e66f5),
		type = hx(0xdf8e1d), type_param = hx(0xdf8e1d), prop = hx(0x7287fd),
		param = hx(0xe64553), local = hx(0x4c4f69), enum_member = hx(0x179299),
		namespace = hx(0xdd7878), operator = hx(0x04a5e5),
		err = hx(0xd20f39), warn = hx(0xdf8e1d), info = hx(0x1e66f5), hint = hx(0x179299), ok = hx(0x40a02b),
	})
	// Dracula — https://draculatheme.com/contribute
	append(&themes, Theme {
		id = "dracula", name = "Dracula",
		bg = hx(0x282a36), mantle = hx(0x21222c), crust = hx(0x191a21),
		surface = hx(0x343746), surface_hi = hx(0x424450), border = hx(0x343746),
		text = hx(0xf8f8f2), subtext = hx(0xf8f8f2, 0xb8), dim = hx(0x6272a4),
		accent = hx(0xbd93f9), accent_fg = hx(0x282a36),
		sel = hx(0x44475a), curline = hx(0x44475a, 0x60), caret = hx(0xf8f8f2), search = hx(0xffb86c, 0x50),
		lineno = hx(0x6272a4), lineno_cur = hx(0xf8f8f2), shadow = hx(0x000000, 0x60),
		red = hx(0xff5555), orange = hx(0xffb86c), yellow = hx(0xf1fa8c), green = hx(0x50fa7b),
		cyan = hx(0x8be9fd), blue = hx(0x8be9fd), purple = hx(0xbd93f9), pink = hx(0xff79c6),
		keyword = hx(0xff79c6), str = hx(0xf1fa8c), number = hx(0xbd93f9),
		comment = hx(0x6272a4), annot = hx(0x50fa7b), func = hx(0x50fa7b),
		type = hx(0x8be9fd), type_param = hx(0xffb86c), prop = hx(0xf8f8f2),
		param = hx(0xffb86c), local = hx(0xf8f8f2), enum_member = hx(0xbd93f9),
		namespace = hx(0xf8f8f2), operator = hx(0xff79c6),
		err = hx(0xff5555), warn = hx(0xffb86c), info = hx(0x8be9fd), hint = hx(0x6272a4), ok = hx(0x50fa7b),
	})
	// One Dark (Atom)
	append(&themes, Theme {
		id = "one-dark", name = "One Dark",
		bg = hx(0x282c34), mantle = hx(0x21252b), crust = hx(0x1b1d23),
		surface = hx(0x2c313a), surface_hi = hx(0x3a3f4b), border = hx(0x3b4048),
		text = hx(0xabb2bf), subtext = hx(0x9da5b4), dim = hx(0x5c6370),
		accent = hx(0x61afef), accent_fg = hx(0x282c34),
		sel = hx(0x3e4451), curline = hx(0x2c313c), caret = hx(0x528bff), search = hx(0xd19a66, 0x50),
		lineno = hx(0x4b5263), lineno_cur = hx(0xabb2bf), shadow = hx(0x000000, 0x60),
		red = hx(0xe06c75), orange = hx(0xd19a66), yellow = hx(0xe5c07b), green = hx(0x98c379),
		cyan = hx(0x56b6c2), blue = hx(0x61afef), purple = hx(0xc678dd), pink = hx(0xc678dd),
		keyword = hx(0xc678dd), str = hx(0x98c379), number = hx(0xd19a66),
		comment = hx(0x5c6370), annot = hx(0xe5c07b), func = hx(0x61afef),
		type = hx(0xe5c07b), type_param = hx(0xe5c07b), prop = hx(0xe06c75),
		param = hx(0xd19a66), local = hx(0xabb2bf), enum_member = hx(0x56b6c2),
		namespace = hx(0xe5c07b), operator = hx(0x56b6c2),
		err = hx(0xe06c75), warn = hx(0xe5c07b), info = hx(0x61afef), hint = hx(0x56b6c2), ok = hx(0x98c379),
	})
	// Gruvbox Dark (medium) — https://github.com/morhetz/gruvbox
	append(&themes, Theme {
		id = "gruvbox-dark", name = "Gruvbox Dark",
		bg = hx(0x282828), mantle = hx(0x1d2021), crust = hx(0x1d2021),
		surface = hx(0x3c3836), surface_hi = hx(0x504945), border = hx(0x3c3836),
		text = hx(0xebdbb2), subtext = hx(0xd5c4a1), dim = hx(0x928374),
		accent = hx(0xfe8019), accent_fg = hx(0x282828),
		sel = hx(0x504945), curline = hx(0x3c3836, 0xb0), caret = hx(0xebdbb2), search = hx(0xfabd2f, 0x50),
		lineno = hx(0x7c6f64), lineno_cur = hx(0xfabd2f), shadow = hx(0x000000, 0x60),
		red = hx(0xfb4934), orange = hx(0xfe8019), yellow = hx(0xfabd2f), green = hx(0xb8bb26),
		cyan = hx(0x8ec07c), blue = hx(0x83a598), purple = hx(0xd3869b), pink = hx(0xd3869b),
		keyword = hx(0xfb4934), str = hx(0xb8bb26), number = hx(0xd3869b),
		comment = hx(0x928374), annot = hx(0xfe8019), func = hx(0x8ec07c),
		type = hx(0xfabd2f), type_param = hx(0xfabd2f), prop = hx(0x83a598),
		param = hx(0xd5c4a1), local = hx(0xebdbb2), enum_member = hx(0xd3869b),
		namespace = hx(0x83a598), operator = hx(0xfe8019),
		err = hx(0xfb4934), warn = hx(0xfabd2f), info = hx(0x83a598), hint = hx(0x8ec07c), ok = hx(0xb8bb26),
	})
	// Nord — https://www.nordtheme.com/docs/colors-and-palettes
	append(&themes, Theme {
		id = "nord", name = "Nord",
		bg = hx(0x2e3440), mantle = hx(0x2e3440), crust = hx(0x3b4252),
		surface = hx(0x3b4252), surface_hi = hx(0x434c5e), border = hx(0x434c5e),
		text = hx(0xd8dee9), subtext = hx(0xd8dee9, 0xc0), dim = hx(0x7b88a1),
		accent = hx(0x88c0d0), accent_fg = hx(0x2e3440),
		sel = hx(0x434c5e), curline = hx(0x3b4252, 0xb0), caret = hx(0xd8dee9), search = hx(0x88c0d0, 0x40),
		lineno = hx(0x4c566a), lineno_cur = hx(0xd8dee9), shadow = hx(0x000000, 0x50),
		red = hx(0xbf616a), orange = hx(0xd08770), yellow = hx(0xebcb8b), green = hx(0xa3be8c),
		cyan = hx(0x8fbcbb), blue = hx(0x81a1c1), purple = hx(0xb48ead), pink = hx(0xb48ead),
		keyword = hx(0x81a1c1), str = hx(0xa3be8c), number = hx(0xb48ead),
		comment = hx(0x616e88), annot = hx(0xd08770), func = hx(0x88c0d0),
		type = hx(0x8fbcbb), type_param = hx(0x8fbcbb), prop = hx(0xd8dee9),
		param = hx(0xd8dee9), local = hx(0xd8dee9), enum_member = hx(0xebcb8b),
		namespace = hx(0x8fbcbb), operator = hx(0x81a1c1),
		err = hx(0xbf616a), warn = hx(0xebcb8b), info = hx(0x88c0d0), hint = hx(0x8fbcbb), ok = hx(0xa3be8c),
	})
	// Rosé Pine — https://rosepinetheme.com/palette
	append(&themes, Theme {
		id = "rose-pine", name = "Rosé Pine",
		bg = hx(0x191724), mantle = hx(0x1f1d2e), crust = hx(0x191724),
		surface = hx(0x26233a), surface_hi = hx(0x403d52), border = hx(0x26233a),
		text = hx(0xe0def4), subtext = hx(0x908caa), dim = hx(0x6e6a86),
		accent = hx(0xebbcba), accent_fg = hx(0x191724),
		sel = hx(0x403d52), curline = hx(0x21202e), caret = hx(0xe0def4), search = hx(0xf6c177, 0x40),
		lineno = hx(0x6e6a86), lineno_cur = hx(0xe0def4), shadow = hx(0x000000, 0x60),
		red = hx(0xeb6f92), orange = hx(0xf6c177), yellow = hx(0xf6c177), green = hx(0x9ccfd8),
		cyan = hx(0x9ccfd8), blue = hx(0x31748f), purple = hx(0xc4a7e7), pink = hx(0xebbcba),
		keyword = hx(0x31748f), str = hx(0xf6c177), number = hx(0xf6c177),
		comment = hx(0x6e6a86), annot = hx(0xc4a7e7), func = hx(0xebbcba),
		type = hx(0x9ccfd8), type_param = hx(0x9ccfd8), prop = hx(0x9ccfd8),
		param = hx(0xc4a7e7), local = hx(0xe0def4), enum_member = hx(0xf6c177),
		namespace = hx(0xe0def4), operator = hx(0x908caa),
		err = hx(0xeb6f92), warn = hx(0xf6c177), info = hx(0x9ccfd8), hint = hx(0xc4a7e7), ok = hx(0x9ccfd8),
	})
	// GitHub Light — https://primer.style/primitives/colors
	append(&themes, Theme {
		id = "github-light", name = "GitHub Light", light = true,
		bg = hx(0xffffff), mantle = hx(0xf6f8fa), crust = hx(0xf6f8fa),
		surface = hx(0xffffff), surface_hi = hx(0xeaeef2), border = hx(0xd0d7de),
		text = hx(0x1f2328), subtext = hx(0x59636e), dim = hx(0x6e7781),
		accent = hx(0x0969da), accent_fg = hx(0xffffff),
		sel = hx(0x0969da, 0x30), curline = hx(0xeaeef2, 0x80), caret = hx(0x0969da), search = hx(0xbf8700, 0x40),
		lineno = hx(0x8c959f), lineno_cur = hx(0x1f2328), shadow = hx(0x1f2328, 0x28),
		red = hx(0xcf222e), orange = hx(0xbc4c00), yellow = hx(0x9a6700), green = hx(0x1a7f37),
		cyan = hx(0x1b7c83), blue = hx(0x0969da), purple = hx(0x8250df), pink = hx(0xbf3989),
		keyword = hx(0xcf222e), str = hx(0x0a3069), number = hx(0x0550ae),
		comment = hx(0x6e7781), annot = hx(0x116329), func = hx(0x8250df),
		type = hx(0x953800), type_param = hx(0x953800), prop = hx(0x0550ae),
		param = hx(0x24292f), local = hx(0x1f2328), enum_member = hx(0x0550ae),
		namespace = hx(0x24292f), operator = hx(0xcf222e),
		err = hx(0xcf222e), warn = hx(0x9a6700), info = hx(0x0969da), hint = hx(0x1b7c83), ok = hx(0x1a7f37),
	})
	// Darcula (IntelliJ) — the original Kotlin Studio colours
	append(&themes, Theme {
		id = "darcula", name = "Darcula",
		bg = hx(0x2b2b2b), mantle = hx(0x313335), crust = hx(0x3c3f41),
		surface = hx(0x3c3f41), surface_hi = hx(0x4c5052), border = hx(0x515151),
		text = hx(0xa9b7c6), subtext = hx(0xbbbbbb), dim = hx(0x808080),
		accent = hx(0x4b6eaf), accent_fg = hx(0xffffff),
		sel = hx(0x214283), curline = hx(0x323232), caret = hx(0xbbbbbb), search = hx(0x32593d),
		lineno = hx(0x606366), lineno_cur = hx(0xa4a3a3), shadow = hx(0x000000, 0x60),
		red = hx(0xff6b68), orange = hx(0xcc7832), yellow = hx(0xffc66d), green = hx(0x6a8759),
		cyan = hx(0x299999), blue = hx(0x6897bb), purple = hx(0x9876aa), pink = hx(0xc77dbb),
		keyword = hx(0xcc7832), str = hx(0x6a8759), number = hx(0x6897bb),
		comment = hx(0x808080), annot = hx(0xbbb529), func = hx(0xffc66d),
		type = hx(0xbebedc), type_param = hx(0x20999d), prop = hx(0x9876aa),
		param = hx(0xb4c8d2), local = hx(0xa9b7c6), enum_member = hx(0x9876aa),
		namespace = hx(0xa9b7c6), operator = hx(0xa9b7c6),
		err = hx(0xff5050), warn = hx(0xbea03c), info = hx(0x6496c8), hint = hx(0x808080), ok = hx(0x62b462),
	})
}

lookup_env_tmp :: proc(k: string) -> (string, bool) {
	return os.lookup_env(k, context.temp_allocator)
}

theme_find :: proc(id: string) -> int {
	for t, i in themes {
		if t.id == id || strings.equal_fold(t.name, id) do return i
	}
	// prefix match ("tokyo", "gruv", "latte")
	for t, i in themes {
		if strings.has_prefix(t.id, strings.to_lower(id, context.temp_allocator)) do return i
	}
	for t, i in themes {
		if strings.contains(t.id, strings.to_lower(id, context.temp_allocator)) do return i
	}
	return -1
}

theme_apply :: proc(i: int) {
	themes_init()
	theme_idx = clamp(i, 0, len(themes) - 1)
	th = themes[theme_idx]
}

// Loads the theme saved in the config file (theme=<id>), default Catppuccin Mocha.
theme_load :: proc() {
	themes_init()
	id := config_get("theme", DEFAULT_THEME)
	if v, ok := lookup_env_tmp("STUDIO_THEME"); ok do id = v // screenshots / tests
	i := theme_find(id)
	if i < 0 do i = theme_find(DEFAULT_THEME)
	theme_apply(i)
}

// Switches and persists the theme.
theme_set :: proc(i: int, save := true) {
	theme_apply(i)
	if save do config_set("theme", th.id)
	set_status(fmt.tprintf("Theme: %s", th.name))
}

// ---- hover animation ---------------------------------------------------------------
// Each animated widget has a value in [0,1] that eases towards its target over ~100 ms.
// While any value is still moving `anim_busy` is set and the main loop keeps drawing;
// once everything has settled the IDE goes back to the idle (no-redraw) loop.

Anim :: struct {
	v: f32,
}

anims: map[u64]Anim
anim_busy: bool
anim_dt: f32
anim_last: f64

ANIM_SECS :: 0.11

anim_frame_begin :: proc(now: f64) {
	// cap the step: after an idle period the first frame must not jump to the end
	anim_dt = f32(clamp(now - anim_last, 0, 1.0 / 30))
	anim_last = now
	anim_busy = false
}

ui_id :: proc(s: string, x, y: f32) -> u64 {
	h := hash.fnv64a(transmute([]u8)s)
	return h ~ (u64(i64(x)) * 0x9E3779B97F4A7C15) ~ (u64(i64(y)) * 0xC2B2AE3D27D4EB4F)
}

// Returns the eased hover amount of widget `id` (0 = idle, 1 = fully hovered).
hover_t :: proc(id: u64, on: bool) -> f32 {
	a, ok := anims[id]
	if !ok && !on do return 0
	target: f32 = on ? 1 : 0
	if a.v != target {
		step := anim_dt / ANIM_SECS
		a.v = on ? min(1, a.v + step) : max(0, a.v - step)
		if a.v != target do anim_busy = true
	}
	if a.v == 0 && !on {
		delete_key(&anims, id)
		return 0
	}
	anims[id] = a
	return a.v * a.v * (3 - 2 * a.v) // smoothstep
}

// ---- tooltips ----------------------------------------------------------------------

Tooltip :: struct {
	id:    u64,
	since: f64,
	text:  string,
	at:    rl.Vector2,
	shown: bool,
}
tip: Tooltip
tip_seen: bool

// Registers a hovered widget's tooltip; it appears after the mouse rests ~0.5 s.
tooltip :: proc(id: u64, s: string, anchor: rl.Rectangle) {
	tip_seen = true
	now := rl.GetTime()
	if tip.id != id {
		tip.id = id
		tip.since = now
		tip.shown = false
	}
	tip.text = s
	tip.at = {anchor.x, anchor.y + anchor.height + 6}
	if now - tip.since < 0.5 do anim_busy = true // keep drawing until it shows
}

// Draw last; hides the tooltip when nothing registered one this frame.
draw_tooltip :: proc() {
	defer tip_seen = false
	if !tip_seen {
		tip.id = 0
		return
	}
	if rl.GetTime() - tip.since < 0.5 do return
	tip.shown = true
	w := text_w(tip.text) + 20
	h := app.lh + 8
	x := min(tip.at.x, f32(rl.GetScreenWidth()) - w - 6)
	y := tip.at.y
	if y + h > f32(rl.GetScreenHeight()) - 4 do y = tip.at.y - h - 40
	r := rl.Rectangle{x, y, w, h}
	soft_shadow(r, 6)
	rbox(r, 6, th.surface, th.border)
	text(tip.text, x + 10, y + 3, th.text)
}

// ---- soft shapes -------------------------------------------------------------------

// Rounded rectangle with a corner radius in pixels.
rrect :: proc(r: rl.Rectangle, radius: f32, c: rl.Color) {
	if r.width <= 0 || r.height <= 0 || c.a == 0 do return
	m := min(r.width, r.height)
	rad := min(radius, m / 2)
	rl.DrawRectangleRounded(r, rad * 2 / m, 8, c)
}

// Rounded box with an optional 1px border (painted as an outer shape + inset fill,
// which stays crisp without relying on line rasterisation).
rbox :: proc(r: rl.Rectangle, radius: f32, fill: rl.Color, border: rl.Color = {}) {
	if border.a > 0 && (fill.a < 255 || border.a < 255) {
		// translucent: the fill must not show the border colour underneath
		rrect(r, radius, fill)
		m := min(r.width, r.height)
		rl.DrawRectangleRoundedLinesEx(r, min(radius, m / 2) * 2 / m, 8, 1, border)
	} else if border.a > 0 {
		rrect(r, radius, border)
		rrect({r.x + 1, r.y + 1, r.width - 2, r.height - 2}, max(0, radius - 1), fill)
	} else {
		rrect(r, radius, fill)
	}
}

// A soft drop shadow: a few translucent rounded rects growing outwards, offset down.
soft_shadow :: proc(r: rl.Rectangle, radius: f32, strength: f32 = 1) {
	base := th.shadow
	for i in 0 ..< 4 {
		g := f32(i + 1) * 2
		c := alpha(base, strength * (0.34 - f32(i) * 0.07))
		rrect({r.x - g + 1, r.y - g + 3 + f32(i), r.width + g * 2 - 2, r.height + g * 2 - 2}, radius + g, c)
	}
}

// ---- icons (JetBrains Mono Nerd Font codepoints) -----------------------------------

IC_FOLDER :: "\ue5ff"
IC_FOLDER_OPEN :: "\ue5fe"
IC_FOLDER_OPEN_BIG :: "\uf07c"
IC_CHEV_R :: "\ueab6"
IC_CHEV_D :: "\ueab4"
IC_KOTLIN :: "\ue634"
IC_GRADLE :: "\ue660"
IC_XML :: "\U000f05c0"
IC_JAVA :: "\ue738"
IC_JSON :: "\ue60b"
IC_MD :: "\ue609"
IC_IMAGE :: "\uf1c5"
IC_CONFIG :: "\ue615"
IC_ANDROID :: "\uf17b"
IC_KEY :: "\uf084"
IC_ARCHIVE :: "\uf1c6"
IC_BINARY :: "\uf471"
IC_TERMINAL :: "\uf489"
IC_GIT :: "\ue702"
IC_FILE :: "\ue64e"
IC_PLAY :: "\uf04b"
IC_STOP :: "\uf04d"
IC_HAMMER :: "\U000f08ea"
IC_BOLT :: "\uf0e7"
IC_RESTART :: "\uf021"
IC_FIRE :: "\uf06d"
IC_BUG :: "\uf188"
IC_VIM :: "\ue62b"
IC_PALETTE :: "\uf1fc"
IC_SEARCH :: "\uf002"
IC_CHECK :: "\uf00c"
IC_CLOSE :: "\uf00d"
IC_ERROR :: "\uf057"
IC_WARN :: "\uf071"
IC_INFO :: "\uf05a"
IC_DOT :: "\uf111"
IC_PLUS :: "\uea60"
IC_HOME :: "\uf015"
IC_LIST :: "\uf0c9"
IC_DESKTOP :: "\uf108"
IC_APPLE :: "\uf179"
IC_SHARE :: "\uf1e0"
IC_GLOBE :: "\uf0ac"
IC_CHIP :: "\uf2db"
IC_LAYERS :: "\uebd2"
IC_FLASK :: "\uf0c3"
IC_PHONE :: "\uf10b"
IC_BACK :: "\uf060"
IC_SQUARE :: "\uf0c8"
IC_VOL_DOWN :: "\uf027"
IC_VOL_UP :: "\uf028"
IC_POWER :: "\uf011"
IC_ROTATE :: "\uf01e"
// completion kinds (codicons)
IC_K_METHOD :: "\uea8c"
IC_K_CLASS :: "\ueb5b"
IC_K_FIELD :: "\ueb5f"
IC_K_VAR :: "\uea88"
IC_K_KEYWORD :: "\ueb62"
IC_K_SNIPPET :: "\ueb66"
IC_K_ENUM :: "\uea95"
IC_K_IFACE :: "\ueb61"
IC_K_CONST :: "\ueb5d"
IC_K_PROP :: "\ueb65"
IC_K_MODULE :: "\uea8b"

// Extra codepoints the font atlas must contain (added to load_font's list).
ICON_CODEPOINTS :: []rune {
	0xe5ff, 0xe5fe, 0xeab6, 0xeab4, 0xe634, 0xe660, 0xf05c0, 0xe738, 0xe60b, 0xe609, 0xf1c5, 0xe615,
	0xf17b, 0xf084, 0xf1c6, 0xf471, 0xf489, 0xe702, 0xe64e, 0xf04b, 0xf04d, 0xf08ea, 0xf0e7, 0xf021,
	0xf06d, 0xf188, 0xe62b, 0xf1fc, 0xf002, 0xf00c, 0xf00d, 0xf057, 0xf071, 0xf05a, 0xf111, 0xea60,
	0xf015, 0xf0c9, 0xea8c, 0xeb5b, 0xeb5f, 0xea88, 0xeb62, 0xeb66, 0xea95, 0xeb61, 0xeb5d, 0xeb65,
	0xea8b, 0xeab7, 0xea9b, 0xf07c, 0xf108, 0xf179, 0xf1e0, 0xf0ac, 0xf2db, 0xebd2, 0xf0c3,
	0xf10b, 0xf060, 0xf0c8, 0xf027, 0xf028, 0xf011, 0xf01e,
}

ext_of :: proc(name: string) -> string {
	i := strings.last_index_byte(name, '.')
	if i <= 0 do return ""
	return strings.to_lower(name[i + 1:], context.temp_allocator)
}

file_icon :: proc(name: string, is_dir, open: bool) -> (string, rl.Color) {
	if is_dir {
		return open ? IC_FOLDER_OPEN : IC_FOLDER, th.blue
	}
	switch name {
	case "AndroidManifest.xml":
		return IC_ANDROID, th.green
	case "gradlew", "gradlew.bat":
		return IC_TERMINAL, th.dim
	case ".gitignore", ".gitattributes":
		return IC_GIT, th.orange
	}
	switch ext_of(name) {
	case "kt", "kts":
		if strings.has_suffix(name, ".gradle.kts") do return IC_GRADLE, th.cyan
		return IC_KOTLIN, th.purple
	case "gradle":
		return IC_GRADLE, th.cyan
	case "xml":
		return IC_XML, th.orange
	case "java":
		return IC_JAVA, th.red
	case "json":
		return IC_JSON, th.yellow
	case "md":
		return IC_MD, th.blue
	case "png", "jpg", "jpeg", "webp", "gif", "svg", "ico":
		return IC_IMAGE, th.pink
	case "properties", "toml", "yaml", "yml", "pro", "cfg", "ini":
		return IC_CONFIG, th.dim
	case "jks", "keystore", "p12", "pem":
		return IC_KEY, th.yellow
	case "jar", "apk", "aab", "aar", "zip":
		return IC_ARCHIVE, th.orange
	case "so", "dex", "class", "bin", "o":
		return IC_BINARY, th.dim
	case "sh":
		return IC_TERMINAL, th.green
	}
	return IC_FILE, th.dim
}

// ---- theme picker (toolbar button, Ctrl+Shift+T, :theme) ---------------------------

Theme_Picker :: struct {
	open:     bool,
	pending:  int, // 0 none, 1 accept, 2 cancel (applied at the end of the frame)
	fresh:    bool, // opened this frame: the click that opened it must not close it
	focus:    rawptr, // widget focus to restore
	sel:      int,
	original: int, // theme before opening (Esc restores it)
}
picker: Theme_Picker

picker_open :: proc() {
	picker.open = true
	picker.sel = theme_idx
	picker.original = theme_idx
	picker.pending = 0
	picker.fresh = true
	picker.focus = ui_focus
	ui_focus = nil
	app.pop.kind = .None
}

picker_close :: proc(accept: bool) {
	picker.open = false
	ui_focus = picker.focus
	if accept do theme_set(picker.sel)
	else do theme_apply(picker.original)
}

// Keyboard for the open picker; consumes all input.
picker_input :: proc() {
	n := len(themes)
	hit :: proc(k: rl.KeyboardKey) -> bool {return rl.IsKeyPressed(k) || rl.IsKeyPressedRepeat(k)}
	if hit(.DOWN) || (hit(.TAB) && !(rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT))) {
		picker.sel = (picker.sel + 1) % n
		theme_apply(picker.sel) // live preview
	}
	if hit(.UP) || (hit(.TAB) && (rl.IsKeyDown(.LEFT_SHIFT) || rl.IsKeyDown(.RIGHT_SHIFT))) {
		picker.sel = (picker.sel + n - 1) % n
		theme_apply(picker.sel)
	}
	if rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) do picker.pending = 1
	else if rl.IsKeyPressed(.ESCAPE) do picker.pending = 2
	drain_chars()
}

draw_picker :: proc() {
	if !picker.open do return
	if picker.pending != 0 {
		picker_close(picker.pending == 1)
		return
	}
	W := f32(rl.GetScreenWidth())
	H := f32(rl.GetScreenHeight())
	rect(0, 0, W, H, alpha(th.shadow, th.light ? 0.9 : 1.1))
	rh: f32 = 40
	w: f32 = 460
	h := 64 + rh * f32(len(themes)) + 40
	x := (W - w) / 2
	y := max(20, (H - h) / 2 - 20)
	card := rl.Rectangle{x, y, w, h}
	soft_shadow(card, 14, 1.4)
	rbox(card, 14, th.surface, th.border)
	text(IC_PALETTE, x + 20, y + 18, th.accent)
	text_sz("Select a theme", x + 20 + app.cw * 2, y + 16, app.fs + 3, th.text)
	m := rl.GetMousePosition()
	clicked := -1
	for t, i in themes {
		rr := rl.Rectangle{x + 10, y + 56 + f32(i) * rh, w - 20, rh - 4}
		hov := rl.CheckCollisionPointRec(m, rr)
		ht := hover_t(ui_id(t.id, 1, 1), hov)
		if i == picker.sel do rrect(rr, 8, alpha(th.accent, 0.18))
		else if ht > 0 do rrect(rr, 8, alpha(th.surface_hi, ht))
		// mini preview: the theme's own background with three syntax dots
		sw := rl.Rectangle{rr.x + 8, rr.y + 6, 66, rr.height - 12}
		rbox(sw, 6, t.bg, t.light ? t.border : mix(t.bg, t.text, 0.15))
		for c, k in ([3]rl.Color{t.keyword, t.func, t.str}) {
			rl.DrawCircleV({sw.x + 14 + f32(k) * 19, sw.y + sw.height / 2}, 5, c)
		}
		text(t.name, rr.x + 88, rr.y + 7, i == picker.sel ? th.text : th.subtext)
		tag := t.light ? "light" : "dark"
		text(tag, rr.x + rr.width - text_w(tag) - 38, rr.y + 7, th.dim)
		if i == theme_idx && i == picker.sel do text(IC_CHECK, rr.x + rr.width - 26, rr.y + 7, th.accent)
		if hov && rl.IsMouseButtonPressed(.LEFT) do clicked = i
	}
	hint := "↑↓ preview · Enter select · Esc cancel"
	text(hint, x + (w - text_w(hint)) / 2, y + h - 32, th.dim)
	if picker.fresh {
		picker.fresh = false
	} else if clicked >= 0 {
		picker.sel = clicked
		picker_close(true)
	} else if rl.IsMouseButtonPressed(.LEFT) && !rl.CheckCollisionPointRec(m, card) {
		picker_close(false)
	}
}
