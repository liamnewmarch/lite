# Lite

[Li]am’s [t]erminal [e]mulator

A small, fast, native macOS terminal with AppKit windows and tabs, Metal rendering, and [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) for the terminal emulation. It’s very much a work in progress, built mainly for my own use, so expect rough edges and things to change.

## Build

You need macOS 27 or later on Apple Silicon, and the Xcode Command Line Tools (`xcode-select --install`). Xcode itself isn’t needed.

```sh
git clone --recurse-submodules https://github.com/liamnewmarch/lite.git
cd lite
make            # builds build/Lite.app
make run        # builds and runs it
make install    # installs to /Applications
```

macOS asks for permission when a program in Lite first reads folders like Documents or Downloads. Ad-hoc-signed builds (the default) look like a new app to macOS each time, so it asks again after every build. To make permissions stick, create a signing certificate once; `make` then uses it automatically:

```sh
scripts/signing-cert.sh create
```

`make install` also links the `lite` command into `~/.local/bin`: `lite` opens the app, and `lite help` lists commands for scripting it (opening tabs, typing, reading the screen), which needs `control-socket = true` in the config.

## Find

Edit › Find… (Cmd-F) searches the scrollback and the screen. Matches on screen are highlighted, and the current one is orange. Typing selects the first match from the top of the scrollback; Return or Cmd-G goes to the next match below, Shift-Return or Shift-Cmd-G to the one above, wrapping around; Esc closes the bar. Case matters only when the text has a capital letter. Cmd-E searches for the selected text.

## Links

Hold Cmd to underline the link under the mouse, and Cmd-click to open it. Lite finds URLs in the text and the hyperlinks programs mark with OSC 8 (`ls --hyperlink`, `delta`, compilers), and opens them with macOS. It also finds file paths, like `Sources/Lite/AppDelegate.swift:239` in compiler or `grep -n` output: they open in `$EDITOR` in a new tab, at that line, and folders open in Finder. Cmd-click works even when a program like tmux or vim has the mouse.

Relative paths are found from the current directory. Inside tmux, screen, ssh or mosh, Lite can't know which directory the text came from, so only absolute and `~/` paths are links there.

In tmux, OSC 8 hyperlinks need the `hyperlinks` feature (see [tmux](#tmux)).

## tmux

tmux only passes some things through to the terminal when it's told the terminal supports them. For Lite, add this to `tmux.conf`, then detach and reattach:

```
set -as terminal-features ',xterm-256color:hyperlinks:strikethrough:sync:usstyle:extkeys'
set -g extended-keys always
set -g extended-keys-format csi-u
```

- `hyperlinks`: OSC 8 hyperlinks, which tmux otherwise removes.
- `strikethrough`: crossed-out text.
- `sync`: synchronized output, so tmux's redraws appear all at once instead of in pieces.
- `usstyle`: curly, dotted, dashed and double underlines, and underline colours (Helix and Neovim use them for diagnostics and spelling).
- `extkeys`, with the two `extended-keys` lines: keys like Shift-Enter and Ctrl-Enter reach programs as themselves instead of as plain Enter (Claude Code uses Shift-Enter for a new line). `always` is needed for Claude Code, which doesn't ask tmux for them; with `on`, only programs that ask get them.

Lite's defaults already cover the rest (24-bit colour, the clipboard, cursor styles, focus events, titles).

Bells in any tmux window reach Lite with tmux's defaults, so they show notifications (see `notify-on-bell`). Notifications programs send themselves (OSC 9 and OSC 777) only get through tmux if the program wraps them for tmux's passthrough (`set -g allow-passthrough on`), so for Claude Code inside tmux, its terminal bell notifications are the reliable choice.

## Updates

Lite checks for a new release when it starts. When there is one, Lite › Check for Updates… becomes Download Update…, then Restart to Update. Updates are signed, and Lite only installs ones it can verify.

## Config

Settings live in `~/.config/lite/config.toml`, which uses [TOML 1.1](https://toml.io/en/v1.1.0). Open it with Lite › Settings… (<kbd>⌘</kbd> <kbd>,</kbd>), which creates it if needed. Changes apply as soon as you save.

A new config starts with these lines:

```toml
# Lite config reference https://github.com/liamnewmarch/lite#config
#
#:schema /Applications/Lite.app/Contents/Resources/config.schema.json
```

The schema ships inside Lite.app, so editors with a TOML language server (such as [tombi](https://tombi-toml.github.io/tombi/)) can complete, describe and check every setting.

### Settings

| Setting | Value | Default |
| --- | --- | --- |
| `font-family` | Font name, e.g. `'Menlo'` | System monospaced font (SF Mono) |
| `font-size` | Points, 4–200 | `13` |
| `background` | Colour, `'#rrggbb'` | `'#000000'` |
| `background-opacity` | How solid the background is: `0` (see-through) to `1` (solid). Text stays solid | `1` |
| `background-blur` | Blur what's behind a see-through background (only shows with `background-opacity` below 1) | `true` |
| `background-blur-radius` | How much `background-blur` blurs: `1` to `64` | `20` |
| `background-opacity-cells` | Coloured cell backgrounds (tmux's status line, editor themes) get `background-opacity` too; `false`: only the default background | `true` |
| `foreground` | Colour | `'#d8d8dc'` |
| `cursor-color` | Colour | `'#e8e8ec'` |
| `cursor-text` | Colour of text under a block cursor | `'#000000'` |
| `selection-background` | Colour | `'#3e4a63'` |
| `selection-foreground` | Colour, or `''` to keep each cell's colour | `''` |
| `palette` | The 16 ANSI colours (0–7 normal, 8–15 bright); set only the ones to change: `palette = { 1 = '#e0616b', 4 = '#6aa6e8' }` | Lite's palette |
| `cursor-style` | `'block'`, `'bar'` or `'underline'` (programs can still change it) | `'block'` |
| `cursor-blink` | `true` or `false` | `false` |
| `option-as-meta` | Option sends ESC+key (for shell and Emacs shortcuts) instead of typing special characters: `'none'`, `'left'`, `'right'` or `'both'` | `'none'` |
| `clipboard-access` | Lets programs copy to the clipboard with OSC 52 (tmux, or Helix and Neovim over ssh): `'write'`, `'read-write'` (programs can also read it, remote ones too) or `'none'`. For programs inside tmux, add `set -g set-clipboard on` to `tmux.conf` | `'write'` |
| `notifications` | Show macOS notifications: for bells (see `notify-on-bell`), and when programs send them (OSC 9, OSC 777). `false`: bells only beep | `true` |
| `notify-on-bell` | A bell in a tab you're not looking at shows a notification, and bounces the Dock icon once if Lite isn't active. `false`: bells only beep | `true` |
| `scrollback-limit` | Lines of scrollback per tab | `10000` |
| `window-padding` | Space around the text: points (`12`), or a multiple of `font-size` (`'1em'`) | A few points |
| `window-width` | New windows' width in columns, 10–1000 | 800 points |
| `window-height` | New windows' height in rows, 2–500 | 500 points |
| `window-maximize` | New windows fill the screen (not full screen mode) | `false` |
| `inherit-working-directory` | New tabs and windows start in the focused tab's directory instead of your home directory | `false` |
| `command` | Program to run instead of your login shell: a full path then arguments, as a command line or a list: `['/opt/homebrew/bin/fish', '-l']`. Run directly, not through a shell | Your login shell |
| `env` | Environment variables for new tabs (see below) | None |
| `control-socket` | Let the `lite` command control Lite (open tabs, type, read the screen). Typing into a shell runs commands, so it's off by default. Top level only | `false` |
| `quit-after-last-window-closed` | Quit when the last window closes. Top level only | `false` |
| `profile` | The profile's name (see below) | `'Default'` |

### Key bindings

Bindings go in a `[keybind]` table, after the top-level settings (everything below a `[table]` header belongs to it). Each maps a shortcut to an action, and takes priority over menu shortcuts.

```toml
[keybind]
'cmd+k' = 'key:ctrl+k'          # send a key combination
'shift+enter' = 'text:\e\r'      # send text, with \e, \xNN, \n, \r and \t escapes
'cmd+shift+t' = 'new-tab:Work'  # run a command: here, a new tab with the Work profile
```

Shortcuts are modifiers (`cmd`, `ctrl`, `opt`, `shift`) and a key: a character, or `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`, `enter`, `tab`, `escape`, `backspace`, `delete`, `space`, `plus`, `equal` or `f1`–`f12`.

Actions without `key:` or `text:` are commands:

| Command | Does |
|---|---|
| `new-window`, `new-window:<profile>` | Open a window, with the default or the named profile |
| `new-tab`, `new-tab:<profile>` | Open a tab, with the default or the named profile |
| `close-tab`, `close-window` | Close the tab, or every tab in the window |
| `previous-tab`, `next-tab` | Show the previous or next tab |
| `select-tab:<1–8>`, `last-tab` | Show that tab |
| `increase-font-size`, `decrease-font-size`, `reset-font-size` | Change this tab's font size |
| `copy`, `paste`, `select-all` | As in the Edit menu |
| `clear` | Clear the scrollback and the screen, keeping the current line (Edit › Clear, Cmd-K) |
| `find`, `find-next`, `find-previous` | Open the find bar, or go to the match above or below (Edit › Find, Cmd-F, Cmd-G, Shift-Cmd-G) |
| `use-selection-for-find` | Search for the selected text (Cmd-E) |
| `open-settings`, `reload-config` | Open the config, or reload it |
| `toggle-full-screen` | Enter or leave full screen |
| `toggle-debug-overlay` | Show or hide frame timings (View › Toggle Debug Overlay, Shift-Opt-Cmd-D) |
| `command-palette` | Show or hide the command palette (View › Command Palette…, Shift-Cmd-P) |
| `quit` | Quit Lite |

View › Command Palette… (<kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>P</kbd>) lists these commands with their shortcuts: type to search (`clr` finds Clear), use the arrow keys, then Return to run one or Esc to close.

The menus show the default profile's bindings: a command's menu item shows its new shortcut, and a menu item whose shortcut you've bound to something else shows none.

### Environment variables

Variables in an `[env]` table are set for each new tab's program: your login shell, or `command`. Like `[keybind]`, the table goes after the top-level settings.

```toml
[env]
EDITOR = 'hx'
PATH = '~/bin:$PATH'   # ~ and $NAME / ${NAME} expand; $$ is a literal $
NODE_ENV = false       # remove a variable
```

`$NAME` reads the environment Lite gives tabs, before any `[env]` entries, so `PATH = '~/bin:$PATH'` adds to the usual `PATH`. Your login shell's profile runs afterwards and may change them again. Inside tmux, a pane gets the tmux server's environment, so restart tmux to pick up changes. `lite new-tab --env NAME=value` (repeatable) adds more for one tab.

### Profiles

The top-level settings are the default profile. Each `[[profiles]]` table adds another, which starts from the default and changes only what it sets (`palette`, `keybind` and `env` change entry by entry). Open them from Shell › New Tab with Profile or New Window with Profile, or with `lite new-tab --profile Work`.

```toml
profile = 'Personal'  # names the default profile

[[profiles]]
profile = 'Work'  # creates a ‘Work’ profile
background = '#c0ffee'
foreground = '#000000'
command = '/opt/homebrew/bin/tmux new -A'

[[profiles]]
profile = 'SSH remote'  # creates an ‘SSH remote’ profile
background = '#bada55'
foreground = '#000000'
command = '/usr/bin/ssh user@remote'
```
