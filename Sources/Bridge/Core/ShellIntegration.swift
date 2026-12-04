import Foundation

/// Hooks zsh without touching the user's dotfiles: ZDOTDIR points at a shim `.zshenv` that restores
/// the real ZDOTDIR, sources the user's own `.zshenv`, then adds a precmd hook that prints a couple
/// of blank lines before every prompt so the folder chip can sit above the prompt (Warp-style).
enum ShellIntegration {
    static var shimDir: URL { BridgePaths.appSupport.appendingPathComponent("zsh", isDirectory: true) }

    private static let shim = """
    # Bridge zsh shim (generated; edits are overwritten on launch).
    if [[ -n "$BRIDGE_ORIG_ZDOTDIR" ]]; then ZDOTDIR="$BRIDGE_ORIG_ZDOTDIR"; else unset ZDOTDIR; fi
    unset BRIDGE_ORIG_ZDOTDIR
    _bridge_zd="${ZDOTDIR:-$HOME}"
    [[ -r "$_bridge_zd/.zshenv" ]] && source "$_bridge_zd/.zshenv"
    unset _bridge_zd
    if [[ -n "$BRIDGE_PROMPT_PAD$BRIDGE_HIDE_PROMPT$BRIDGE_AUTOCOMPLETE" ]]; then
      autoload -Uz add-zsh-hook add-zle-hook-widget
      # Report the live command line to Bridge (over OSC 7, which every terminal engine forwards)
      # so it can show Warp-style suggestions. Nothing is printed on screen.
      _bridge_report_line() {
        local b="${BUFFER//\\%/%25}"; b="${b//$'\\n'/%0A}"; b="${b//$'\\t'/%09}"; b="${b//$'\\e'/%1B}"; b="${b//$'\\a'/%07}"
        print -n $'\\e]7;bridge://line?c='"$CURSOR"'&b='"$b"$'\\a' > /dev/tty
      }
      _bridge_line_finish() { print -n $'\\e]7;bridge://line?c=0&b=\\a' > /dev/tty }
      # Report each command as it runs, with the folder it ran in, so suggestions can be per-folder.
      _bridge_preexec() {
        [[ -n "$BRIDGE_AUTOCOMPLETE" ]] || return
        local d="${PWD//\\%/%25}"; d="${d//&/%26}"
        local b="${1//\\%/%25}"; b="${b//$'\\n'/%0A}"; b="${b//$'\\t'/%09}"; b="${b//$'\\e'/%1B}"; b="${b//$'\\a'/%07}"
        print -n $'\\e]7;bridge://ran?d='"$d"'&b='"$b"$'\\a' > /dev/tty
      }
      add-zsh-hook preexec _bridge_preexec
      _bridge_precmd() {
        # Tell Bridge where we are (OSC 7) so the folder chip and tab title follow `cd`.
        local p="${PWD//\\%/%25}"; p="${p// /%20}"
        print -n $'\\e]7;file://'"$HOST$p"$'\\a'
        if [[ -n "$BRIDGE_PROMPT_PAD" ]]; then
          # Move to the last row (so the prompt returns to the bottom after a full-screen program exits),
          # then scroll in the blank rows the folder chip sits on.
          local i; print -n $'\\e[999B'; for ((i = 0; i < BRIDGE_PROMPT_PAD; i++)); do print; done
        fi
        [[ -n "$BRIDGE_HIDE_PROMPT" ]] && { PROMPT=''; RPROMPT=''; }
        # Install the line reporter after .zshrc has run so nothing in it can replace our hooks.
        if [[ -n "$BRIDGE_AUTOCOMPLETE" && -z "$_bridge_zle_ready" ]]; then
          _bridge_zle_ready=1
          add-zle-hook-widget line-pre-redraw _bridge_report_line
          add-zle-hook-widget line-finish _bridge_line_finish
        fi
      }
      add-zsh-hook precmd _bridge_precmd
    fi

    """

    static func install() {
        try? FileManager.default.createDirectory(at: shimDir, withIntermediateDirectories: true)
        let file = shimDir.appendingPathComponent(".zshenv")
        if (try? String(contentsOf: file, encoding: .utf8)) != shim {
            try? shim.write(to: file, atomically: true, encoding: .utf8)
        }
    }

    /// Environment additions for a zsh session that should pad its prompt by `padLines`.
    static func environment(shell: String, padLines: Int, hidePrompt: Bool, base: [String: String]) -> [String: String] {
        guard (shell as NSString).lastPathComponent == "zsh" else { return [:] }
        install()
        var env = ["BRIDGE_ORIG_ZDOTDIR": base["ZDOTDIR"] ?? "", "ZDOTDIR": shimDir.path]
        if padLines > 0 { env["BRIDGE_PROMPT_PAD"] = String(padLines) }
        if hidePrompt { env["BRIDGE_HIDE_PROMPT"] = "1" }
        env["BRIDGE_AUTOCOMPLETE"] = "1"
        return env
    }
}
