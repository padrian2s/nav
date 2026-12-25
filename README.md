# Nav

A copy of the macOS Dock that pops up next to the cursor, plus a window switcher with live previews.

| Shortcut | What it does |
|---|---|
| **⌘E** | A Dock popup next to the cursor (your real Dock's pinned and recent apps, folders and Trash). Right-click an icon for the Dock menu. Clicking **Chrome** or **iTerm2** opens a list of their tabs above the icon (↑ ↓ / [ ], 1…9, Return, ⌘W). |
| **⌘⇧E** | Previews of every open window, grouped by app. Chrome and iTerm2 windows appear as compact tab lists. Click one to bring that window or tab to the front. |
| **⌥Tab** | From any app, switches between your two most-used apps (keys 1 and 2 in the window view; iTerm2 and Chrome to start). If the first one is in front, you go to the second; from anywhere else, to the first. In Settings → Shortcuts you can pick the apps and add more: ⌥Tab then cycles A → B → C … → back to A, and from any other app goes to A (`"optionTabApps"` in `config.json`). |
| **⌘⇧Space** | Prompt Composer: a floating input panel over the front iTerm2 window that types into the active tab. **⌘I** rewrites your text with AI into a clear prompt for Claude Code (⌘Z brings yours back), **⌥↵** rewrites and sends. See [Prompt Composer](#prompt-composer). |
| **⌥1…⌥4** | From any app, go straight to your most-used apps 1…4 (the same ones as keys 1…4 in the window view). A short card with the app's icon, name and key appears over its window, then fades out. While the window view is open, ⌥1… still open Chrome profiles. |

To navigate: ← → / Tab, ↑ ↓ (in the window view), Return. In the window view, **1…4** (or **⌘1…⌘4**, so you can keep ⌘ held after ⌘Tab) go to the apps you switch to most: Nav learns them from what you pick (iTerm2 and Chrome to start) and shows the number on the app. The next keys up to **0** (then A–Z in Modern) jump straight to a window, and **[ ]** move the selection to the previous or next window. With the view open from ⌘Tab, **⌘Tab / ⌘⇧Tab** again jump to the next / previous app (to the active tab of its front window). **⌘W** closes the selected window or iTerm2 tab and **⌘Q** quits the app (**⌥⌘Q** force-quits it). The same actions are on the ✕ that appears on hover and in the right-click menu. Esc, the same shortcut again, or a click outside closes the popup.

Nav also has an icon in the menu bar. Its menu opens the windows view, the Dock and the Claude sessions, switches ⌘Tab between Nav and macOS, and has Settings and Quit.

## Install

Download `Nav.zip` from [Releases](../../releases/latest), then:

```sh
unzip Nav.zip -d /Applications && open /Applications/Nav.app
```

The app is signed with an Apple Development certificate but isn't notarized. If macOS blocks it, run `xattr -dr com.apple.quarantine /Applications/Nav.app` and open it again.

## Build & run

```sh
./scripts/bundle.sh && open build/Nav.app
```

The script builds `build/Nav.app` and signs it with your Apple Development certificate if you have one. That way macOS remembers the permissions between builds.

Permissions (only the first time):
- **Screen & System Audio Recording**: needed for the window previews.
- **Accessibility**: needed to bring a specific window to the front. Without it, Nav only activates the app.
- **Automation → Google Chrome / iTerm2**: needed to list and switch to their tabs.

## Prompt Composer

**⌘⇧Space** (from any app; it brings iTerm2 forward) opens a panel over the front iTerm2 window. What you type goes to the active tab, so it works in every tab, window and split.

| Key | What it does |
|---|---|
| **↵** | Send and press Enter |
| **⇧↵** | New line |
| **⌘I** | Rewrite the text with AI into a clear, expressive prompt for Claude Code, in place (**⌘Z** brings yours back). Also the ✦ Enhance button. |
| **⌥↵** | Rewrite and send |
| **⌘↵** | Send without pressing Enter |
| **↑ ↓** | History (on the first / last line) |
| **⌘P** | Your prompts: every prompt you wrote before, searchable by keywords (see below). Also the ☰ Prompts button. |
| **Esc** | Close |

- The header shows where the text goes (`→ tab name · ~/path`), updated live as you switch tabs. Each tab keeps its own draft and history while Nav runs; switching tabs swaps them. A rewrite that finishes after you switched lands in its own tab's draft.
- Same font, size and spacing as the active tab's iTerm2 profile, also updated live.
- Resize it from any edge: its size and place over the iTerm2 window are remembered.
- Multi-line text is sent as one bracketed paste, so Claude Code gets one prompt instead of submitting at the first line.
- Needs **Automation → iTerm2** (asked the first time).

**Prompts (⌘P)** lists every prompt you wrote before, newest first: the Claude Code history of every account (`~/.claude`, `~/.claude-*`), pastes included, and what the composer sent to other tabs and apps (kept in `~/Library/Application Support/Nav/prompts.jsonl`). The same prompt written again shows once, with how many times you used it. Type keywords to search: a prompt matches when it has all of them, in the text or the project folder, ignoring case and accents, and they're highlighted. The selected prompt is shown in full beside the list, with its project, date and word count. **↵** or a double-click puts it into the composer (⌘Z brings back what was there), **⌘C** copies it, **⌘1…⌘4** pick the period (today, 7 days, 30 days, all), **⇥** the source (an account or Nav), **Esc** clears the search, then closes.

Settings in `config.json` (the key stays on your Mac; `""` falls back to `$DEEPSEEK_API_KEY`):

```json
"composer": {
  "apiKey": "sk-…",
  "model": "deepseek-chat",
  "baseURL": "",               // "" = https://api.deepseek.com; any OpenAI-compatible API works
  "outputLanguage": "English",
  "systemPrompt": "",          // "" = the built-in rewrite instructions
  "enhanceShortcut": "cmd+i"
}
```

## iTerm2 tab lines for Claude Code

iTerm2 3.7.10 can show several lines in each tab. Two scripts put Claude Code's usage and project there:

```
Fix the login redirect (claude)
ctx 21% · 5h 9% (2h13m) · 7d 47% (3d4h)
~/personal/nav  2.1.347 idle
```

Line 2 is the context window and the 5-hour / 7-day plan usage (with the time left until each resets); line 3 is the project folder in bold, then the job and its status.

1. Copy `scripts/iterm-tab-vars.sh` somewhere (e.g. `~/.claude/iterm-tab-vars.sh`) and call it from your statusline script, right after it reads its input:
   ```sh
   input=$(cat)
   ( printf '%s' "$input" | CC_FROM=$PPID bash ~/.claude/iterm-tab-vars.sh ) >/dev/null 2>&1 &
   ```
   It sends `user.ccLine`, `user.ccPath`, `user.ccCtx`, `user.cc5h`, `user.cc7d` and `user.ccModel` to the tab, and only when a value changed. Do the same in every account's statusline (`~/.claude`, `~/.claude-work`, …).
2. Set up the profile's tab lines (needs Settings → General → Magic → Enable Python API):
   ```sh
   uvx --from iterm2 python scripts/iterm-tab-lines.py            # the "Default" profile
   uvx --from iterm2 python scripts/iterm-tab-lines.py "Work"     # another profile
   ```

## Customize

Settings has a sidebar with five panes (General, Windows view, Dock, Shortcuts, Popup border), follows the system Light / Dark look, and opens on the pane you used last.

**Updates**: Nav checks GitHub for a new release at launch and every 6 hours. Settings → General shows your version and a **Check for updates** / **Update to X** button (also in the menu bar icon's menu); updating downloads the release, replaces Nav.app and restarts Nav. `open -a Nav --args --update` updates without asking.

**General** (in ⚙︎ Settings):
- **Open Nav at login**: on by default. Nav registers itself as a macOS Login Item.
- **Hide the macOS Dock**: while Nav runs, the real Dock stays out of sight (it never slides in), so ⌘E takes its place. Quitting Nav brings it back: use the ⏻ at the bottom of ⌘⇧E or **Quit Nav** in Settings.
- **Dock (⌘E)**: Free / Left / Bottom / Right. Free opens it at the mouse. Left, Bottom or Right stick it to that edge of the screen the mouse is on; on the left / right edges the icons go top to bottom (↑ ↓ move too) and the tab lists open beside them. When the icons don't fit along the edge they shrink, like the real Dock. In `config.json` it's `"dockPosition"`. **Magnify on hover**: On (the default, icons grow to the Hover size under the mouse), Off, or Like macOS (follows the Dock's own Magnification); `"dockMagnify"` / `"dockHoverSize"`.
- **Automated browsers** (Playwright, Puppeteer, …): Chrome instances started by testing tools show up separately with a 🎭 / ⚙︎ badge, in ⌘E and ⌘⇧E. Tab lists and profiles always come from your own Chrome.
- **Chrome profiles**: Left / Right / Off. Chrome profiles with no open window appear as avatars, each with its short name, next to Chrome's tabs, in ⌘E and in ⌘⇧E. Click one to open a window with that profile.
- **⌘Tab switcher**: Nav (the default) or macOS. With Nav, ⌘Tab / ⌘⇧Tab open the windows view and ⌘⇧E shows the macOS app switcher; with macOS it's the other way round. The **⌘⇥ Nav / macOS** pill in the windows view's footer switches it too.
- **⌘E apps** (Settings → Windows view): the ⌘E dock's apps as a strip inside the windows view (⌘Tab); click one to open it. Choose Top / Bottom / Left / Right, the icon size, names under the icons, Dock-style magnification on hover (and how big the icon under the mouse gets), and which apps: switch any of the dock's off, or **Add app…** for others. In `config.json` it's `"appStrip"`.
- **App shortcuts**: pick what each of ⌥1…⌥4 opens: "Most used", any running app, Other… for any app in /Applications, or one of Nav's own features (Windows view, Dock, Claude Sessions, Settings). A picked app stays on its key, and if it isn't running, the key opens it. Keys left on "Most used" follow the apps you switch to most. Keys 1…4 in the window view follow the same choice. In `config.json`: `"appKeys": ["com.googlecode.iterm2", "com.google.Chrome", "", ""]` (`""` = most used).
- **Shortcuts**: every global shortcut can be remapped or turned off: Windows view (⌘⇧E), Dock (⌘E), Claude Sessions (⌥⌘E), Prompt Composer (⌘⇧Space), cycling through apps (⌥Tab), and the four app keys (⌥1…⌥4). Click a shortcut in Settings and press the new keys. Esc cancels, ⌫ turns it off, ↺ puts back the default. If you give a shortcut that's already used by another action, that action loses it. In `config.json` it's `"shortcuts": {"dock": "ctrl+opt+d", "key1": ""}` (`""` = off). ⌘Tab is set separately (Nav / macOS).
- **Editors**: windows of text editors (Zed, VS Code, Cursor, Windsurf, Sublime, Nova, JetBrains, Xcode, TextEdit, BBEdit) get **R, F, V** in the window view (then T, G, B), the column under your left hand. These letters are kept for editors, so other windows' letters skip them. To change the list, edit `"editorApps": [...]` (bundle ids) in `config.json`.
- **Full screen**: a full-screen window (a video in VLC, an app in its own full-screen Space) gets **F** in the window view; editors then use R, V, T, G, B.
- **YouTube**: a YouTube tab that's playing gets **Y** in the window view (Y is kept for it, so other windows' letters skip it).
- **Pinned apps**: iTerm2 and Chrome are always at the top of the windows view (the one you use more first), with the other apps below them. To change which apps are pinned, put their bundle ids in `"pinnedApps": [...]` in `config.json`.
- **Pass ⌘E / ⌘⇧E to remote desktops**: on by default. While Screen Sharing, Windows App / Remote Desktop, VNC, AnyDesk, TeamViewer, Parsec, RustDesk, Jump Desktop or a VM (Parallels, VMware, UTM) is in front, Nav releases its shortcuts so they reach the remote Mac. To add more apps, put their bundle ids in `"remoteApps": [...]` in `config.json`.

To install or update, run `./scripts/install.sh`. It builds Nav, copies it to `/Applications` and restarts it.


Open the settings from the ⚙︎ at the bottom of the ⌘⇧E popup (or with ⌘, while it's open). Every change is saved right away and shown in a live preview.

Settings live in `~/.config/nav/config.json` and can also be edited by hand:

```json
{
  "popupBorder" : {
    "enabled" : true,
    "palette" : "warm",      // "solid", "warm", "sunset", "cool", "ocean", "neon", "forest"
    "color" : "accent",      // for "solid": "accent", "#RRGGBB" or "#RRGGBBAA"
    "animate" : false,       // rotate the palette gradient
    "width" : 4,
    "cornerRadius" : 26,     // also the popup's corner radius
    "outset" : 2,
    "glow" : 12,
    "opacity" : 1,
    "fade" : true,           // false keeps the border while the popup is open
    "duration" : 3,
    "fadeIn" : 0.15,
    "fadeOut" : 0.6
  }
}
```
(The file itself is plain JSON, so it can't contain the comments shown above.)

- Shortcuts: `Sources/Nav/main.swift`
- Glass: `NAV_GLASS=regular` (frosted) or `clear` (the default, like the real Dock). `NAV_FROST=0.0–1.0` adds a light frost.
- `kill -USR1 $(pgrep -x Nav)` shows or hides the Dock, and `-USR2` the window view (useful for scripts).
