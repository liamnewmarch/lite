/// What `lite --skill` prints: instructions for an AI agent driving Lite. Keep it in
/// step with `lite help` and the control commands.
enum Skill {
    static let text = #"""
    ---
    name: lite
    description: "Drive the Lite terminal app with the `lite` command: open tabs and windows, type into them, read the screen, wait for output, take screenshots."
    ---

    # Driving Lite

    Lite is a macOS terminal emulator. The `lite` command controls the running app
    over a private socket. Use it to run programs in Lite and to check how Lite
    behaves: what keys send, what the screen shows, how it renders.

    ## Before you start

    - The socket must be on: `control-socket = true` in `~/.config/lite/config.toml`. If a
      command says "Lite isn't running, or its control socket is off", tell the person.
      Do not edit their config yourself unless they ask.
    - To test a build of Lite itself (in the Lite repo), run your own instance on its
      own socket instead of using the person's app:

      ```sh
      export LITE_CONTROL_SOCKET="$TMPDIR/lite-agent.sock"
      build/Lite.app/Contents/MacOS/Lite &   # the socket is on in this instance
      lite list                               # talks to it (same variable)
      ```

      Kill it (`kill %1`) when you're done. It opens real windows on the person's screen.

    ## Safety rules

    1. Typing into a shell runs commands. Type only into tabs you opened, unless the
       person asks you to use one of theirs.
    2. `send-text`, `send-keys` and `close` need `-t ID`; they never guess. `lite list`
       shows the ids. Read a tab's screen before you type into it.
    3. Close only the tabs you opened. `close` doesn't ask, even if a program is running.
    4. Screens can show secrets (tokens, prompts). Don't copy them anywhere they weren't.

    ## Tasks

    | I want to | Run |
    | --- | --- |
    | See the tabs | `lite list` (`--json` for pid, cwd, running program) |
    | Open a window running a command | `id=$(lite new-window --exec 'htop')` |
    | Open a shell in a window | `id=$(lite new-window --cwd "$PWD")` |
    | Open a tab beside another | `lite new-tab -t "$id" --exec 'tail -f log'` |
    | Use one of the person's profiles | `lite new-window -p Work` (`lite list` shows each tab's) |
    | Open with different settings | `lite new-window --font-size 18 --background '#101010'` |
    | Open with environment variables | `lite new-tab --env NODE_ENV=test --env DEBUG=1` |
    | Change an open tab's settings | `lite set-option -t "$id" --font-size 18` |
    | See a tab's settings | `lite get-option -t "$id" font-size background` |
    | Type text | `lite send-text -t "$id" 'echo hello'` then `lite send-keys -t "$id" enter` |
    | Press keys | `lite send-keys -t "$id" ctrl+c` (several: `up up enter`) |
    | Read the screen | `lite read-screen -t "$id"` (`--json`: cursor, title, modes) |
    | Wait for output | `lite wait-for -t "$id" 'BUILD OK' --timeout 60000` (regex; exit 2 on timeout) |
    | See what it looks like | `lite screenshot -t "$id" /tmp/tab.png`, then view the PNG |
    | Close a tab | `lite close -t "$id"` |

    `new-window` and `new-tab` print the new tab's id. `--exec` (`-e`) runs through the
    person's login shell, so their PATH applies; the tab closes when the command exits
    (end it with a shell, e.g. `--exec 'make; exec bash'`, to keep it open). Settings
    (`--font-size 15`, `-c` for `--command`) go on top of the profile; `lite help` lists
    which each command takes. A bad setting or profile name is an error and opens nothing.

    Key names are the config's `keybind` names: modifiers `cmd`, `ctrl`, `opt`, `shift`
    and a key: a character, or `enter`, `tab`, `escape`, `backspace`, `delete`, `space`,
    `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`, `f1`–`f12`, `plus`,
    `equal`. Keys go through Lite's real keyboard path (US layout): key bindings, the
    menu (`cmd+t` opens a tab in the focused window), and the kitty keyboard protocol
    when the program enabled it.

    ## Checking results

    - Use `wait-for`, not `sleep` and `read-screen` in a loop.
    - `read-screen --json` gives `alternateScreen` (a full-screen program is showing)
      and `kittyKeyboardFlags` (non-zero: the program enabled the kitty protocol).
    - A screenshot is rendered by Lite's own renderer from the tab's current screen:
      the same pixels the window shows, without the window's title bar.
    - Report in the person's words what you saw, not the commands you ran.
    """#
}
