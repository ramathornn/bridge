# Bridge

A small native macOS terminal that stays light with a lot of tabs open. Use it for
anything: a plain shell, Claude Code, Codex, OpenCode or whatever else you run.
Made by [UGO Media](https://ugomedia.ca).

![Bridge with three tabs, one running Claude Code](docs/screenshots/tabs.png)

## Features

Most of Bridge works with any program. Three things are made for Claude Code: History,
the Activity panel and the ⇧⌘A shortcut. You can point ⇧⌘A at another tool by changing
`claudeCommand` in `settings.json`.

**Tabs.** On top or in a sidebar (⇧⌘B). Drag to reorder, drag out of the window to tear
a tab off, drop it on another Bridge window to dock it. ⇧⌘A opens a new tab already
running `claude`. Open tabs and folders come back on the next launch.

![Tabs in the sidebar](docs/screenshots/sidebar.png)

**Splits.** Split a tab right (⌘D) or down (⇧⌘D), and zoom one pane to fill the tab (⇧⌘↩).

![A tab split into two panes](docs/screenshots/splits.png)

**Hotkey window.** ⇧⌘T shows or hides a terminal window from anywhere, pinned to the
side of the screen. Any window can also be pinned on top of other apps (⇧⌘P).

**Dictation.** Hold Fn, talk, release. The text lands in the active terminal. Speech is
transcribed on the Mac with Apple's speech models and the audio never leaves it.

![Dictation overlay showing the words as they are heard](docs/screenshots/dictation.png)

**Prompt.** Folder, git branch and change chips sit above the prompt. Click the folder to
`cd` somewhere else, click the branch to switch. While you type, Bridge suggests history,
commands, folders and files. A multi-line composer (⌃G) is there for longer prompts.

![The multi-line composer under the terminal](docs/screenshots/composer.png)

**Activity panel.** ⇧⌘I opens a readable history of the tab: what you asked and what
Claude answered, without the tool calls and diffs in between. Click a line to start a
follow-up question about it. This is read from Claude Code's own transcripts on disk.

![The activity panel beside a Claude Code session](docs/screenshots/activity.png)

**History and resume.** Bridge remembers the Claude chats whose tabs you closed. Open
History, click one, and it comes back in a new tab, in the same folder, where it stopped.

![The History panel listing two closed Claude chats](docs/screenshots/history.png)

**Remote.** Switch it on and Bridge serves a small page you open in the browser on your
phone or another computer: every tab, what each one last said, and a box to type into
it. It only answers devices on your local network that have entered the pairing code,
and it is off until you turn it on.

<img src="docs/screenshots/remote.png" width="390" alt="The remote page in a phone browser, listing each tab and what it last said">

**Plain settings.** Settings and shortcuts are JSON files that reload as you save them.

## Requirements

- macOS 26 (Tahoe) or newer, Apple Silicon or Intel
- Xcode 26 or newer (`xcode-select --install` is not enough, you need the full Xcode)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen), which generates the Xcode project:

```sh
brew install xcodegen
```

## Build and run

```sh
git clone https://github.com/ramathornn/bridge.git
cd bridge
Scripts/build.sh
open build/Build/Products/Debug/Bridge.app
```

The first build downloads SwiftTerm through Swift Package Manager, so it needs a network
connection and takes a few minutes.

For an optimized build that you keep in Applications:

```sh
Scripts/build.sh release
cp -R build/Build/Products/Release/Bridge.app /Applications/
```

`Scripts/build.sh` regenerates `Bridge.xcodeproj` from `project.yml` every time, so the
project file is not checked in. To work in Xcode instead, run `xcodegen generate` and
open `Bridge.xcodeproj`.

### Signing

The build signs the app ad hoc, so you do not need an Apple developer account. macOS
ties microphone and speech permissions to the signature, so with ad hoc signing it may
ask for them again after a rebuild.

To sign with your own certificate, create `Config/Local.xcconfig`:

```
CODE_SIGN_IDENTITY = Apple Development: Your Name (XXXXXXXXXX)
DEVELOPMENT_TEAM = XXXXXXXXXX
```

That file is in `.gitignore`. `security find-identity -v -p codesigning` lists the
identities on your Mac.

## First run

- **Hotkey window (⇧⌘T).** If another app already uses ⇧⌘T as a global shortcut, quit
  it or change the shortcut on one side.
- **Dictation.** macOS uses the Fn/Globe key itself by default. Set System Settings ›
  Keyboard › "Press Globe key to" to **Do Nothing**. The first time you dictate, macOS
  asks for microphone and speech recognition access and may download the speech model.
- **Launch at login** only works once the app lives in `/Applications`.

## Settings

Everything lives in `~/Library/Application Support/Bridge/` as JSON and reloads when
you edit it:

| File | What's in it |
| --- | --- |
| `settings.json` | Theme, font, tab layout, hotkey window, voice, terminal behaviour |
| `keybindings.json` | Every shortcut, as `"action": "shift+cmd+t"` |
| `workspace.json` | Open tabs and folders, restored on launch |
| `zsh/.zshenv` | Generated shim that pads the zsh prompt for the folder chip. Don't edit. |

There is also a Settings window (⌘,) that writes to the same files.

## Default shortcuts

| Shortcut | Action |
| --- | --- |
| ⌘T | New tab |
| ⇧⌘A | New tab running `claude` |
| ⌘W | Close tab (warns if something is running) |
| ⌘1 … ⌘9 | Jump to tab |
| ⇧⌘] / ⇧⌘[ or ⌃Tab | Next / previous tab |
| ⇧⌘R | Rename tab inline |
| ⌘N | New window |
| ⌘D / ⇧⌘D | Split right / down |
| ⌘] / ⌘[ | Next / previous pane |
| ⇧⌘↩ | Zoom pane |
| ⌘K | Clear terminal |
| ⌘+ / ⌘− / ⌘0 | Font size (saved for all tabs) |
| ⇧⌘T | Show / hide the hotkey window (works system-wide) |
| ⇧⌘P | Pin window on top |
| ⇧⌘B | Tabs on top / in sidebar |
| ⇧⌘I | Activity panel |
| ⌃G | Toggle the multi-line composer |
| Hold Fn | Dictate; release to insert |
| ⌘, | Settings |
| ⌘/ | Show all shortcuts |

## Layout of the code

```
Sources/Bridge/
  App/        AppDelegate, menu bar
  Core/       Settings, keybindings, config watcher, zsh shim
  Terminal/   TerminalSurface (SwiftTerm wrapper; swap point for another engine)
  Sessions/   Session / Tab / Workspace models, session factory
  Window/     Main window, tab bar and sidebar (SwiftUI), prompt block
  Hotkey/     Carbon global hotkey, hotkey window
  Voice/      Fn hold detection, SpeechAnalyzer dictation, HUD
  Input/      Multi-line composer, suggestions
  Activity/   Activity panel, reads Claude Code transcripts
  History/    Closed chats
  Remote/     Phone remote server and page
  Settings/   Settings window
Config/       Signing settings (xcconfig)
Scripts/      build.sh, make-icon.swift
project.yml   XcodeGen spec
```

## Credits

Bridge would not exist without [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)
by Miguel de Icaza. It is the terminal engine: everything you see inside a tab is drawn
by it. Thank you, Miguel, and thank you to the [xterm.js](https://github.com/xtermjs/xterm.js)
authors whose work SwiftTerm builds on.

| Project | Used for | License |
| --- | --- | --- |
| [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) | Terminal emulation and rendering | MIT |
| [swift-png](https://github.com/tayloraswift/swift-png) | Pulled in by SwiftTerm | Apache 2.0 |
| [swift-argument-parser](https://github.com/apple/swift-argument-parser) | Pulled in by SwiftTerm | Apache 2.0 |
| [h](https://github.com/rarestype/h) | Pulled in by SwiftTerm | Apache 2.0 |
| [XcodeGen](https://github.com/yonaskolb/XcodeGen) | Generates the Xcode project (build tool, not shipped) | MIT |

Bridge is not affiliated with Anthropic, OpenAI or the makers of any other tool you run
in it. The dictation uses Apple's on-device speech recognition.

## License

MIT. See [LICENSE](LICENSE). Use it, change it, ship it.
