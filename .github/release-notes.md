Live status and usage limits for **Claude Code** and **OpenAI Codex**: a traffic light for each agent, right at the top of your screen.

- 🟢 working · 🟡 finished, waiting for your next prompt · 🔴 needs approval or an answer, or blocked
- Hover to expand: a usage bar and reset time for every limit, and every session with what it's doing and how full its context is
- Pops out briefly when a session needs you, a long turn finishes, or usage crosses 80 % / 100 %
- Read-only: installs no hooks, changes no Claude/Codex settings, never sees your passwords

### New in 0.3.1

- **Codex's bars start full and drain, as in the Codex app.** They now match the number next to them: `68% left` is a bar about two thirds full. At 0 % left the empty bar turns dark red.
- **Sign in from ClaudexBar.** When your limits can't be read, the panel offers to sign in to Claude Code or Codex. It opens the tool's own sign-in page in your browser, and ClaudexBar never sees your password. There's also an Accounts section in Settings.
- **Claude's limits stay current.** When Claude Code's login has expired, ClaudexBar now asks Claude Code itself, which renews it.
- **Much lighter on the battery.** The lamps used to pulse the whole time an agent worked, which kept the display system busy. Now they pulse for a few seconds after a change and then stay lit.
- **Old Claude numbers are no longer shown as current.** If you only use the Claude app, it stops saving its usage numbers a day after you last right-clicked its menu-bar icon (tray icon on Windows). ClaudexBar now shows old numbers in grey, as `17%+` or `—`, and offers to sign in instead.

### New in 0.3.0

- **Limit forecast:** "5h runs out around 15:40 at this pace", when a limit looks set to run out before it resets. It also pops out once per window as an early warning, which you can turn off.
- **Context meter:** every session shows how full its context is, counted the way Claude Code and Codex count it. It turns orange at 80 %, so you know when to compact or start fresh.
- **Update notice:** the panel tells you when a new version is out, with a link to it. It asks GitHub once a day, installs nothing, and can be turned off.
- **Codex's ring fills up with usage, like Claude's.** Little used means a short line.

### Download

| System | File |
|---|---|
| macOS 14+ (Apple Silicon and Intel) | `ClaudexBar-<version>-macOS-universal.zip` |
| Windows 10/11, x64 | `ClaudexBar-<version>-windows-x64.zip` |
| Windows 11 on ARM | `ClaudexBar-<version>-windows-arm64.zip` |

**macOS:**
1. Unzip and move **ClaudexBar.app** to Applications.
2. The app is not notarized, so on first launch right-click it → **Open** → **Open**. Alternatively, run `xattr -dr com.apple.quarantine /Applications/ClaudexBar.app`.
3. The island appears around the notch (on Macs without one, at the top center).

**Windows:**
1. Unzip and run **ClaudexBar.exe**. It is self-contained, so no .NET install is needed.
2. The exe is not code-signed, so SmartScreen may warn: click **More info** → **Run anyway**.
3. The island appears at the top center of your main screen, and there's a tray icon near the clock.

Made by **Farrukh Yuldashev** · MIT license · Not affiliated with Anthropic or OpenAI.
