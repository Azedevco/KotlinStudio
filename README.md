# Kotlin Studio

A lightweight Android / Kotlin IDE written in [Odin](https://odin-lang.org) and raylib. It follows
Android Studio's workflow (Project panel, editor tabs, Problems / Build / Logcat, Gradle build and run,
hot reload, device mirroring) without running on a JVM: it opens in about 0.25 s and uses about 60 MB of
memory.

It is a user interface on top of **kun**, a command-line tool for Kotlin app development that works with
any other editor too. kun does the hot reload (`kun dev`), is the language server (`kun lsp`) and creates new projects (`kun new`).

## Build and run

```sh
./build.sh                                   # bin/kotlin-studio + bin/kun
./bin/kotlin-studio ~/path/to/AndroidProject
./bin/kotlin-studio                          # no argument: Welcome screen
```

| Needed for | Requirement |
|---|---|
| Building | `odin`, `raylib` (system package; `libs/raylib` links `system:raylib`), `go`, and the checkout of kun (`../kun`, or `KUN_SRC=<path>`) |
| Icons and text | JetBrains Mono Nerd Font at `/usr/share/fonts/TTF/JetBrainsMonoNerdFontMono-Regular.ttf` (`STUDIO_FONT` for another file) |
| Android projects | JDK, Android SDK, `adb` |
| Device panel | `scrcpy` 4.0 or newer and ffmpeg (`libavcodec`) |

Linux is the platform it is developed and tested on.

The IDE looks for kun in the environment variable `KUN` (a path), next to its own executable and in `PATH`,
in this order. Without kun, Run still installs and starts the app, but there is no Apply Changes, no hot
reload and no New Project. The language server is `kun lsp`; set `KOTLIN_LSP=<path>` to use a separate
`kotlin-lsp`, which is also used when kun is missing.

## Welcome screen and new projects

Without an argument, or when started in a folder that is not a Gradle project, the Welcome screen offers
**New Project**, **Open Folder** (`Tab` completes the path) and the recent projects. `$HOME` and `/` are
never opened as a project.

Templates: Empty Activity (Compose), Empty Views Activity, No Activity and Kotlin Multiplatform. They come
from kun: the same project is made by `kun new`. The package name is derived from the application name, with diacritics converted to ASCII.

## Shortcuts (Android Studio keymap)

| Shortcut | Action |
|---|---|
| Ctrl+Space | Completion (automatic after `.` and two letters) |
| Alt+Enter | Quick fixes / code actions |
| Ctrl+B, F12, Ctrl+click | Go to definition |
| Ctrl+Q, mouse hover | Documentation |
| Ctrl+Alt+L | Reformat code |
| Ctrl+F, F3 / Shift+F3 | Find, next / previous |
| Ctrl+/ | Toggle comment |
| Ctrl+D | Duplicate line / selection |
| Ctrl+Z / Ctrl+Shift+Z | Undo / redo |
| Ctrl+S | Save all |
| Ctrl+Tab, Ctrl+F4 | Switch / close tab |
| Ctrl+F9 | Build the selected target |
| Shift+F10 | Run the selected target |
| Alt+Shift+F10 | Choose the run target |
| Ctrl+Alt+F10 | Apply Code Changes |
| Ctrl+F10 | Apply Changes and Restart Activity |
| Alt+6 | Start / stop Logcat |
| Alt+7 | Device panel |
| Ctrl+Shift+T | Theme picker |
| Ctrl+Alt+V | Vim mode |

Clicking a compiler error in the Build panel opens the file at that position.

## Run targets and Kotlin Multiplatform

The selector next to Run lists what it finds in the modules of `settings.gradle(.kts)`:

- **Android**: application modules (`:module:installDebug` and launch; Build = `assembleDebug`).
- **Desktop / JVM**: modules with a `mainClass` (`:module:run`; Build = the module's jar).
- **Gradle task**: any task you type, for example `:shared:jvmTest`.

The choice is remembered per project. In the Project panel, KMP source sets (`commonMain`, `androidMain`,
`iosMain`, …) have their own icons, and the status bar shows the module and source set of the current file.

The KMP template has three modules, because AGP 9 no longer allows the Android application plugin and the
multiplatform plugin in one module:

| Module | Contents |
|---|---|
| `shared` | KMP library: `commonMain`, `androidMain`, `jvmMain`; with "Compose Multiplatform UI" the UI is shared here |
| `androidApp` | Android application |
| `desktopApp` | Desktop (JVM) application |

## Hot reload

The equivalent of Android Studio's **Apply Changes**, for Android targets:

- **Run** builds, installs and starts the app. It also starts a kun session, which stays open for the changes.
- **Apply** puts the changed code into the running app and re-renders Compose.
- **Apply & Restart** also restarts the current activity.
- **Hot reload** does an Apply on every save of a `.kt` / `.java` file. It does not start an app that you have closed.
- **Stop** stops the job; the session stays open. During the first Run, or when pressed twice, it ends the session too,
  and the next Run starts a new one.

kun takes the fastest way that is possible for a change:

| Way | For | Shown as |
|---|---|---|
| Literal patch | Only the values of literals changed (texts, numbers, colours, sizes) | `Reloaded in 0.48 s (literal patch)` |
| Warm compiler | Changes inside of functions | `Reloaded in 1.71 s (warm compiler)` |
| Gradle | The same, while the compiler still warms up or cannot do it | `Reloaded in 5.49 s (Gradle)` |
| Reinstall | New functions, classes or lambdas, changed signatures, resources, manifest, Gradle files | `Reinstalled in 16.8 s: <reason>` |

The time runs from the key press or click to the new code running. The Build panel lists the steps, why a
faster way was not possible and whether `remember` state was reset. After a literal patch the compiler checks
the result in the background; if its code differs, that code is pushed and the IDE reports
"Corrected after verification". Compile errors do not touch the running app; click one to open its line.

Right after Run, kun prepares the first Apply. An Apply in that time waits until it is ready.

The literal time is the median of 14 edits (0.33–0.60 s; the first one after Run took 1.02 s), the others are
single runs. All on an i5-6500 that was busy with other work, with an API 34 emulator, the device panel open
and small Compose and Kotlin Multiplatform projects.

Limits: `debug` variant only; not possible while another debugger is attached (an explicit or automatic Apply
then installs again); swapped code is gone when the process ends; one kun session per project, so end a
`kun dev` in a terminal first. An open session keeps a compiler process in memory (about 1 GB in a small project). kun's own documentation
says more.

## Device panel (scrcpy)

The screen of a phone or emulator inside the IDE, like Android Studio's "Running Devices".

- **Open:** "Device" in the toolbar or `Alt+7`; Run opens it for Android targets. Without a ready device, Run waits for one.
- **Mouse:** click and drag to touch, wheel to scroll, right click for Back.
- **Keyboard:** click the screen to type on the device (`Esc` = Back, `Ctrl+V` pastes the computer's clipboard); click elsewhere to return to the editor.
- **Several devices:** click the panel title for the next one. Gradle and adb use the selected device too.
- **Emulators:** with no device connected, the panel lists your AVDs. An emulator started here runs without its own window and is closed with the IDE.
- **Settings** in `~/.config/kotlin-studio/config`: `mirror_size=1024` (longest side in pixels) and `mirror_fps=60`. Try `720` and `30` on slow computers.

If scrcpy is installed in an unusual place, point `SCRCPY_SERVER_PATH` to its server file.

## Themes

Catppuccin Mocha (default), Tokyo Night, Catppuccin Latte (light), Dracula, One Dark, Gruvbox Dark, Nord,
Rosé Pine, GitHub Light (light) and Darcula. Choose with the brush button, `Ctrl+Shift+T`, or `:theme <name>`
in Vim mode.

## Vim mode

Toggle with the **Vim** button, `Ctrl+Alt+V`, or `:set vim` / `:set novim`. Off by default; the choice is saved.

| Area | Supported |
|---|---|
| Motions | counts, `h j k l w b e W B E 0 ^ $ gg G g_ f F t T ; , % H M L { } _ + -`, `Ctrl-d/u/e/y`, `zz zt zb` |
| Insert | `i a I A o O`, with counts |
| Edit | `x X s S r ~ J D C Y p P u Ctrl-r .`, `>> <<` |
| Operators | `d c y > < = gq g~ gu gU` with any motion or text object |
| Text objects | `iw aw iW aW ip ap`, and `i`/`a` with quotes and brackets |
| Search | `/ ? n N * #` (plain text, case-sensitive), `:noh` |
| Visual | `v V`, with motions, text objects and operators |
| Registers | unnamed (synced with the system clipboard; `:set noclipboard` turns that off), `"a`–`"z`, `"A`, `"_` |
| Ex commands | `:w :wa :q :q! :wq :x :qa :e :<line> :s :%s :d :noh :set :theme`, `ZZ ZQ` |
| IDE | `gd` definition, `K` documentation, `ga` code actions, `==` / `gq` reformat |

Not supported: regular expressions in search and `:s`, visual block mode, macros, marks, and `.` for visual commands.

## Performance

Measured on an i5-6500 under Linux, `kotlin-studio` process only:

| Scenario | Start to first frame | Memory | Idle CPU |
|---|---|---|---|
| Small project | ~0.24 s | ~57–59 MB | 0.1–0.2 % |
| 20,000-line file open | ~0.25 s | ~86 MB | ~0.1 % |
| Device panel open, still screen | – | ~85 MB | 0.6 % |
| Device panel open, animated screen | – | – | 3.2 % |

Nothing is drawn while nothing changes. The language server (`kun lsp`) is a separate process and needs 390–500 MB after
indexing a mid-size Android project.

Binary files are shown as a read-only card and never written.

## Source layout

| File in `src/` | Purpose |
|---|---|
| `main.odin` | State, project tree, LSP message handling, build / run |
| `lsp.odin` | JSON-RPC / LSP client |
| `buffer.odin` | Text buffer, selection, undo, UTF-16 columns |
| `input.odin`, `vim.odin` | Keyboard and mouse, Vim mode |
| `draw.odin`, `ui.odin`, `theme.odin` | Rendering and highlighting, widgets, themes |
| `welcome.odin`, `wizard.odin` | Welcome screen, New Project |
| `targets.odin` | Run targets, KMP source sets |
| `runner.odin` | Streaming output of Gradle / adb |
| `kun.odin` | Finding kun, `kun new` |
| `hotreload.odin` | Apply Changes / hot reload: client of `kun dev --json` |
| `mirror.odin` | Device panel (native client for scrcpy's server) |
| `config.odin` | `~/.config/kotlin-studio/config` (`key=value`) |

## Tests

```sh
STUDIO_VIMTEST=1 ./bin/kotlin-studio   # Vim engine
STUDIO_UITEST=1  ./bin/kotlin-studio   # wizard, `kun new`, paths
```

UI smoke tests are driven by environment variables: `STUDIO_OPEN=<file>` with `STUDIO_SHOT=<png>` opens a file,
takes a screenshot and exits. `STUDIO_SHOT_AT`, `STUDIO_SIZE`, `STUDIO_CLICK`, `STUDIO_ACTION`, `STUDIO_THEME`,
`STUDIO_HRTEST` and others refine that; each is documented where it is read (`grep -rn STUDIO_ src`). Set
`STUDIO_CONFIG=<file>` to keep test settings away from your own.

## License

[MIT](LICENSE). The raylib bindings in `libs/raylib` keep the zlib license stated in their source.
