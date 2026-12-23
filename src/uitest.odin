package studio

// Headless self-test for the New Project / Welcome logic (STUDIO_UITEST=1).
// Works in ./uitest-tmp under the current directory and removes it afterwards.

import "core:fmt"
import "core:os"
import "core:strings"

ui_selftest :: proc() -> bool {
	fails := 0
	check :: proc(fails: ^int, cond: bool, what: string) {
		if !cond {
			fails^ += 1
			fmt.eprintfln("FAIL: %s", what)
		}
	}
	cwd, _ := os.get_working_directory(context.temp_allocator)
	base := strings.concatenate({cwd, "/uitest-tmp"}, context.temp_allocator)
	os.remove_all(base)
	os.make_directory_all(base)
	defer os.remove_all(base)

	// derivation / validation
	check(&fails, derive_package("My Application") == "com.example.myapplication", "derive_package")
	check(&fails, derive_package("") == "com.example.", "derive_package empty")
	check(&fails, derive_package("Sınaq App") == "com.example.sinaqapp", "derive_package az ı")
	check(&fails, derive_package("Şəhər Çiçəyi Göl Ölçü Üz") == "com.example.seherciceyigololcuuz", "derive_package az letters")
	check(&fails, derive_package("2048 Oyun") == "com.example.app2048oyun", "derive_package digit start")
	check(&fails, validate_package(derive_package("Sınaq App")) == "", "derived az package valid")
	// binary detection
	check(&fails, looks_binary("release.jks", transmute([]u8)string("plain"), false), "binary by extension")
	check(&fails, looks_binary("x.dat", []u8{'a', 0, 'b'}, false), "binary by NUL")
	check(&fails, looks_binary("x.dat", []u8{'a', 0xff, 0xfe, 'b'}, false), "binary by invalid utf8")
	check(&fails, !looks_binary("Main.kt", transmute([]u8)string("val ş = \"ə\""), false), "utf8 text is not binary")
	check(&fails, !looks_binary("a.txt", []u8{'a', 0xc5}, true), "rune cut at 8 KB window is not binary")
	check(&fails, validate_package("com.example.app") == "", "pkg ok")
	check(&fails, validate_package("com") != "", "pkg one segment")
	check(&fails, validate_package("com.1abc") != "", "pkg digit start")
	check(&fails, validate_package("com.example.class") != "", "pkg keyword")
	check(&fails, validate_package("com..x") != "", "pkg empty seg")
	check(&fails, validate_package("com.exa-mple") != "", "pkg dash")
	check(&fails, validate_name("") != "", "name empty")
	check(&fails, validate_name("  ") != "", "name blank")
	check(&fails, validate_name("My App") == "", "name ok")
	check(&fails, validate_name("a/b") != "", "name slash")
	check(&fails, validate_name("a\"b") != "", "name quote")
	check(&fails, validate_location(base) != "", "location exists")
	check(&fails, validate_location(strings.concatenate({base, "/new"}, context.temp_allocator)) == "", "location free")
	check(&fails, validate_location("relative/x") != "", "location relative")

	// text field editing
	f: Text_Field
	field_insert(&f, "héllo")
	check(&fails, field_text(&f) == "héllo" && f.cur == len(f.buf), "field insert")
	field_backspace(&f, false)
	check(&fails, field_text(&f) == "héll", "field backspace")
	f.cur = 2 // inside multibyte é? 'h'=0, 'é'=1..2 -> move left must land on boundary
	f.cur = field_prev(&f, 3)
	check(&fails, f.cur == 1, "field_prev on utf8 boundary")
	field_set(&f, "foo bar")
	field_backspace(&f, true)
	check(&fails, field_text(&f) == "foo ", "field ctrl+backspace")

	// path completion
	ct := strings.concatenate({base, "/ct"}, context.temp_allocator)
	for d in ([]string{"alpha", "alpine", "beta", ".hidden"}) do os.make_directory_all(strings.concatenate({ct, "/", d}, context.temp_allocator))
	_ = os.write_entire_file(strings.concatenate({ct, "/file.txt"}, context.temp_allocator), transmute([]u8)string("x"))
	in1 := strings.concatenate({ct, "/al"}, context.temp_allocator)
	r1, c1 := complete_path(in1)
	check(&fails, r1 == strings.concatenate({ct, "/alp"}, context.temp_allocator) && len(c1) == 2, "complete common prefix")
	r2, c2 := complete_path(strings.concatenate({ct, "/b"}, context.temp_allocator))
	check(&fails, r2 == strings.concatenate({ct, "/beta/"}, context.temp_allocator) && len(c2) == 1, "complete unique dir")
	r3, c3 := complete_path(strings.concatenate({ct, "/f"}, context.temp_allocator))
	check(&fails, r3 == strings.concatenate({ct, "/f"}, context.temp_allocator) && len(c3) == 0, "files are not completed")
	_, c4 := complete_path(strings.concatenate({ct, "/"}, context.temp_allocator))
	check(&fails, len(c4) == 3, "hidden dirs skipped")
	_, c5 := complete_path(strings.concatenate({ct, "/."}, context.temp_allocator))
	check(&fails, len(c5) == 1, "hidden dirs with dot prefix")
	cu := strings.concatenate({base, "/cu"}, context.temp_allocator)
	for d in ([]string{"Proçes", "Pröje"}) do os.make_directory_all(strings.concatenate({cu, "/", d}, context.temp_allocator))
	r6, _ := complete_path(strings.concatenate({cu, "/P"}, context.temp_allocator))
	check(&fails, r6 == strings.concatenate({cu, "/Pr"}, context.temp_allocator), "common prefix stops at a rune boundary")

	// recent projects: persisted, deduplicated, max 10, most recent first
	os.set_env("STUDIO_CONFIG", strings.concatenate({base, "/cfg/config"}, context.temp_allocator))
	for i in 0 ..< 12 {
		p := fmt.tprintf("%s/proj%d", base, i)
		os.make_directory_all(p)
		recent_add(p)
	}
	recent_add(fmt.tprintf("%s/proj5", base))
	recent_load()
	check(&fails, len(welcome.recent) == 10, "recent capped at 10")
	check(&fails, len(welcome.recent) > 0 && welcome.recent[0] == fmt.tprintf("%s/proj5", base), "recent most-recent first")
	check(&fails, len(welcome.recent) > 1 && welcome.recent[1] == fmt.tprintf("%s/proj11", base), "recent order")
	n5 := 0
	for p in welcome.recent do if strings.has_suffix(p, "/proj5") do n5 += 1
	check(&fails, n5 == 1, "recent deduplicated")

	// creation through kun, whose own tests cover what is in the templates
	kun := kun_find()
	check(&fails, kun_new("", {}) == KUN_MISSING, "no kun: says so")
	if kun == "" do fmt.println("ui self-test: kun not found, creating projects is not tested")
	else do for t in Template do for shared in ([]bool{true, false}) {
		if t != .Kmp && shared do continue
		loc := fmt.tprintf("%s/gen %v-%v", base, t, shared) // with a space
		spec := Project_Spec{"Demo Şəhər", "com.example.demoapp", loc, t, 26, shared}
		err := kun_new(kun, spec)
		check(&fails, err == "", fmt.tprintf("create %v: %s", t, err))
		check(&fails, is_gradle_project(loc), fmt.tprintf("%v is a Gradle project", t))
		check(&fails, kun_new(kun, spec) != "", "an existing project is refused")
		app_dir := t == .Kmp ? "androidApp" : "app"
		text, _ := read_text(fmt.tprintf("%s/%s/build.gradle.kts", loc, app_dir))
		check(&fails, strings.contains(text, `"com.example.demoapp"`) && strings.contains(text, "minSdk = 26"), fmt.tprintf("%v: package and minSdk", t))
		check(&fails, strings.contains(text, "compose") == (t == .Compose || shared), fmt.tprintf("%v: Compose (%v)", t, shared))
		mods := detect_run_targets(loc, context.temp_allocator)
		check(&fails, len(mods) >= 1 && mods[0].kind == .Android && mods[0].module == app_dir && mods[0].app_id == "com.example.demoapp", fmt.tprintf("%v run targets: %v", t, mods))
		if t == .Kmp do check(&fails, len(mods) == 2 && mods[1].kind == .Desktop && mods[1].module == "desktopApp", fmt.tprintf("kmp desktop target: %v", mods))
	}
	if kun != "" {
		err := kun_new(kun, {"Demo", "com.class", fmt.tprintf("%s/bad", base), .Compose, 26, false})
		check(&fails, strings.contains(err, "reserved"), fmt.tprintf("kun's message is passed on: %s", err))
	}

	if fails == 0 do fmt.println("ui self-test: OK")
	return fails == 0
}
