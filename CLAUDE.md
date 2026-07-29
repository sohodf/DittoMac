# DittoMac — Codebase Guide

> **For AI agents:** Read this file before scanning source files. It covers architecture,
> critical gotchas, and hard-won platform knowledge that is not obvious from the code alone.
> **Update this file whenever you change a file listed below** (add/remove/rename files, fix
> a non-obvious bug, or discover a new platform constraint). Append to "Known Gotchas" when
> you hit a macOS platform issue that took more than one attempt to solve.

---

## Project summary

Native macOS clipboard manager, a functional clone of Ditto (Windows). Menu-bar app, no Dock
icon. Built with Swift + SwiftUI/AppKit hybrid, GRDB for SQLite, Carbon for global hotkeys.
No Xcode project — uses Swift Package Manager + a Makefile.

- **Repo:** https://github.com/sohodf/DittoMac
- **Min macOS:** 13 Ventura (tested on 15 Sequoia)
- **Releases:** GitHub Releases, manual-dispatch workflow, ad-hoc-signed DMG (CI only — see gotcha #2)

---

## File map

```
DittoMac/
├── CLAUDE.md                          ← this file
├── README.md                          ← user-facing docs
├── Package.swift                      ← SPM manifest (GRDB dep, macOS 13, -strict-concurrency=minimal)
├── Info.plist                         ← LSUIElement=YES (hides Dock icon), bundle ID com.dittomac.app
├── Makefile                           ← build / run / debug / clean / test targets (NO codesign)
├── .github/workflows/build.yml        ← manual-dispatch release workflow (does NOT run tests);
│                                         ad-hoc signs the packaged .app (CI only, see gotcha #2)
├── Tests/DittoMacTests/
│   └── DatabaseManagerTests.swift     ← Swift Testing suite; each test uses a fresh temp-file DB
└── Sources/DittoMac/
    ├── main.swift                     ← @NSApplicationMain entry; sets NSApp.activationPolicy = .accessory
    ├── AppDelegate.swift              ← app lifecycle, status item, hotkey wiring, accessibility prompt
    ├── Core/
    │   ├── ClipboardEntry.swift       ← data model (GRDB FetchableRecord + MutablePersistableRecord)
    │   ├── ClipboardMonitor.swift     ← NSPasteboard polling every 0.5 s; fires onNewClip closure
    │   ├── DatabaseManager.swift      ← GRDB DatabasePool, migrations, FTS5, history-limit enforcement
    │   └── ShortcutManager.swift      ← Carbon global hotkeys + NSEvent local monitor; see gotchas
    ├── UI/
    │   ├── Popup/
    │   │   ├── PopupWindowController.swift  ← NSPanel controller; tracks previousApp for paste flow
    │   │   ├── MainView.swift               ← root SwiftUI view (search bar + clip list)
    │   │   ├── ClipRowView.swift            ← individual row; double-tap fires .pasteSelectedClip notification
    │   │   ├── SearchBarView.swift          ← NSTextField wrapper with focusSearchField observer
    │   │   └── EmptyStateView.swift         ← shown when list is empty
    │   └── Settings/
    │       ├── SettingsWindowController.swift   ← singleton; show() opens or focuses window
    │       ├── SettingsView.swift               ← tab container
    │       ├── GeneralSettingsView.swift        ← launch-at-login, history limit
    │       ├── CaptureSettingsView.swift        ← per-app exclusions, image/file toggles
    │       ├── StorageSettingsView.swift        ← db path, size, vacuum, clear
    │       └── ShortcutsSettingsView.swift      ← per-action key recorder
    ├── ViewModels/
    │   ├── ClipsViewModel.swift         ← @MainActor ObservableObject; selectedEntry, refresh, selectNext/Prev
    │   └── SettingsViewModel.swift      ← @MainActor ObservableObject; wraps UserDefaults
    └── Utilities/
        ├── PasteHelper.swift            ← write to NSPasteboard + CGEvent Cmd+V injection
        ├── AppIconFetcher.swift         ← NSWorkspace icon lookup by bundle ID
        ├── CRC32.swift                  ← deduplication checksum
        └── RelativeDate.swift           ← human-readable timestamps
```

---

## Architecture overview

### Startup sequence
1. `main.swift` creates `NSApplication`, sets `.accessory` policy, runs `AppDelegate`
2. `AppDelegate.applicationDidFinishLaunching`:
   - `DatabaseManager.shared.setup()` — opens/migrates SQLite
   - Creates `PopupWindowController` (panel not yet shown)
   - Creates `ClipboardMonitor`, wires `onNewClip`, calls `monitor.start()`
   - `setupStatusItem()` — creates menu-bar icon
   - `ShortcutManager.shared.registerGlobalHotKeys()` — Carbon hotkeys
   - `ShortcutManager.shared.onGlobalAction = { ... }` — **set once here, never overwritten**
   - `requestAccessibilityIfNeeded()` — system prompt if not granted

### Clipboard capture flow
```
NSPasteboard (poll 0.5s) → ClipboardMonitor.poll()
  → capture-setting checks → DatabaseManager.store() → enforceHistoryLimit()
  → ClipsViewModel.shared.refresh()
```
`store()` is find-or-insert in one write transaction: if a clip with the same
`(crc32, contentType)` already exists it bumps that row's `createdAt` to the top instead of
inserting a duplicate; otherwise it inserts. This replaced an older `isDuplicate(crc32)` guard
that *silently dropped* any re-copied content (see gotcha #12). `isDuplicate(crc32:)` still
exists but is no longer on the capture path.

### Paste flow (critical — see gotchas)
```
User presses Enter in popup
  → ShortcutManager local monitor fires onLocalAction(.paste)
  → PopupWindowController.paste()
      1. PasteHelper.write(entry) — loads entry into NSPasteboard.general
      2. recordPaste(id) — async, fire-and-forget
      3. previousApp stored before dismiss
      4. dismiss() — stops local monitor, hides panel
      5. +80ms: previousApp.activate(ignoringOtherApps: true)
      6. +50ms more: PasteHelper.postCmdV() — synthesizes Cmd+V via CGEvent
```

### Shortcut routing (two separate channels)
- **Global** (`isGlobal == true`): `togglePopup`, `openSettings` — registered via Carbon
  `RegisterEventHotKey`, fired from C callback → `_shortcutManager?.handleGlobalHotKey(id:)`
  → `onGlobalAction` (set in AppDelegate, never changed)
- **Local** (all others): registered via `NSEvent.addLocalMonitorForEvents` while popup is
  open; `onLocalAction` set in `PopupWindowController.show()`, cleared on dismiss

---

## SQLite schema

**Table: `clips`**

| Column | Type | Notes |
|---|---|---|
| id | INTEGER PK | AUTOINCREMENT |
| contentType | TEXT | `text \| rtf \| image \| file` |
| content | TEXT | plain-text representation (always populated) |
| contentRTF | BLOB | raw RTF bytes |
| contentImage | BLOB | PNG data |
| contentFiles | TEXT | newline-separated paths |
| sourceApp | TEXT | bundle ID |
| sourceAppName | TEXT | display name |
| createdAt | DATETIME | |
| lastPastedAt | DATETIME | |
| pasteCount | INTEGER | default 0 |
| isPinned | INTEGER | 0/1 |
| pinOrder | INTEGER | NULL when unpinned |
| title | TEXT | user label (nullable) |
| crc32 | INTEGER | dedup checksum |

**FTS5 virtual table `clips_fts`** mirrors `content` + `title` with triggers for insert/
update/delete. **No longer used by `search()`** — see gotcha #13. The table and its triggers
are retained (they still index on write) but the query path now uses `LIKE` substring matching.

**Fetch order:** `isPinned DESC, pinOrder ASC (pinned only), createdAt DESC`

---

## UserDefaults keys

| Key | Type | Default | Set by |
|---|---|---|---|
| `historyLimit` | Int | 500 | StorageSettingsView |
| `captureImages` | Bool | true | CaptureSettingsView |
| `captureFiles` | Bool | true | CaptureSettingsView |
| `excludedApps` | [String] | [] | CaptureSettingsView |
| `shortcut_<action.rawValue>` | Data (JSON KeyCombo) | — | ShortcutsSettingsView |

---

## Default keyboard shortcuts

| Key | Action | `ShortcutAction` rawValue |
|---|---|---|
| ⌘⇧V | Open/close popup (global) | `togglePopup` |
| ↑ / ↓ | Navigate clips | `navigateUp` / `navigateDown` |
| ↩ | Paste selected clip | `paste` |
| ⇧↩ | Paste as plain text | `pastePlainText` |
| ⌘D | Toggle pin | `pin` |
| ⌫ | Delete clip | `delete` |
| ⎋ | Dismiss popup | `dismiss` |
| ⌘F | Focus search | `focusSearch` |
| ⌘, | Open Settings (global) | `openSettings` |

All configurable via Settings → Shortcuts. Stored in UserDefaults as JSON-encoded `KeyCombo`.

---

## Build & run

```bash
# Local development
make app          # release build → DittoMac.app
make run          # build + open
make debug        # debug build → DittoMac-Debug.app
make test         # swift test — runs Tests/DittoMacTests
make clean

# After rebuild, kill any running instance first:
pkill DittoMac; make run
```

**Do NOT add codesign to the Makefile.** The CI release workflow *does* ad-hoc sign the
packaged app (see "Release workflow" below and gotcha #2) — that's deliberate and different
from local builds. Local builds via the Makefile must stay unsigned so Accessibility grants
survive repeated `make run` cycles during development.

**Always run `make test` (or `swift test`) before pushing.** The test suite is local-only —
it is *not* wired into `build.yml`, so nothing else will catch a regression before it ships.
`swift test` only needs the Xcode Command Line Tools (uses the `Testing` framework, not
`XCTest`, so it works without a full Xcode install).

### Release workflow

File: `.github/workflows/build.yml`

- Trigger: `workflow_dispatch` with `version` input (e.g. `v1.0.2`)
- Builds with `swift build -c release` on `macos-15`
- Packages `.app` manually (no Xcode)
- Ad-hoc signs the packaged app (`codesign --deep --force --sign -`) — CI only, see gotcha #2
- Creates UDZO-compressed DMG with `/Applications` symlink
- Auto-generates release notes from `git log` since previous tag
- Uploads DMG to a new GitHub Release via `softprops/action-gh-release@v2`
- Requires `permissions: contents: write` in the workflow

**User install steps for downloaded build:**
```bash
# Control-click (or right-click) DittoMac.app in Applications -> Open, confirm Open
# Grant Accessibility when prompted on first launch
# If permission shows "already enabled" but doesn't work:
tccutil reset Accessibility com.dittomac.app
# Then relaunch and grant again
```

---

## Known gotchas (platform constraints, hard-won)

### 1. Upgrade path — version must be injected at build time
`Info.plist` in the repo always has `CFBundleShortVersionString = "1.0.0"`. The CI workflow
(`build.yml`) uses `PlistBuddy` to overwrite it with the dispatch version tag *before* building.
Without this, `AppDelegate.requestAccessibilityIfNeeded()` cannot detect upgrades (it compares
the plist version against `UserDefaults["lastLaunchedVersion"]`). On upgrade detection, the app
runs `tccutil reset Accessibility com.dittomac.app` to clear the stale TCC entry, then
re-prompts. If `tccutil` fails (requires sudo), `showManualAccessibilityResetAlert()` guides
the user to toggle the switch in System Settings → Privacy & Security → Accessibility.

### 2. TCC identity — never codesign the Makefile build; CI ad-hoc signs, deliberately
macOS TCC (Transparency, Consent, Control) tracks apps by *code identity*. An ad-hoc signed
app (`codesign --force --sign -`) gets a new identity on *every build*, so Accessibility
permission is lost after each rebuild. An app with only the bare linker-applied ad-hoc stub
(no `codesign` step at all — what `swift build` produces on its own) is tracked more loosely
by **bundle path**, so the grant mostly persists across repeated rebuilds at the same path.

This is why **the Makefile must never add codesign** — `make run` during active development
rebuilds constantly, and minting a new identity on every single run would mean re-granting
Accessibility every time.

**The CI release workflow is different and *does* ad-hoc sign** (`codesign --deep --force
--sign -`, added in `build.yml`). Verified locally (built the DMG, stamped a real
`com.apple.quarantine` attribute, installed via a real Finder copy, opened it): without this
signing step, the packaged app's linker-applied stub has no `Info.plist` binding and no sealed
Resources, which macOS reads as a broken signature — first launch shows a dead-end **"DittoMac.app
is damaged and can't be opened. You should move it to the Trash"** dialog with no bypass option,
forcing the `xattr -dr` Terminal workaround. Full `--deep` ad-hoc signing fixes that: the
identifier matches (`com.dittomac.app` instead of the mismatched default `DittoMac`), the seal is
complete, and the dialog becomes the standard, bypassable "unidentified developer" Gatekeeper
prompt.

This doesn't reintroduce the TCC churn problem for end users specifically because each CI
release is the *only* build of that version anyone will run — one release, one new identity,
same cadence the version-bump + `tccutil reset` logic in gotcha #1 already handles. It only
would be a problem if applied to the Makefile, where the identity would change on every local
rebuild instead of once per release.

Note: on macOS 13+, even a bundle-path-tracked (non-codesigned) app loses its TCC entry when
the binary is replaced, which is why upgrade detection (gotcha #1) was added regardless of
signing.

### 3. CGEvent tap must be `.cghidEventTap`
On macOS 14+, `.cgAnnotatedSessionEventTap` silently fails to inject keyboard events.
Only `.cghidEventTap` works, but it requires Accessibility permission. See
`PasteHelper.postCmdV()`. If paste stops working in a future macOS, check this first.

### 4. Arrow key modifier flags include `.numericPad`
macOS sets `.numericPad` (and sometimes `.function`) on *all* arrow key events, even from a
regular keyboard. `deviceIndependentFlagsMask` includes these bits, so naive comparisons break.
`ShortcutManager` strips them by intersecting with `realMods = [.command, .shift, .option, .control]`
before comparing.

### 5. `onGlobalAction` vs `onLocalAction` — do not conflate
`onGlobalAction` is set once in `AppDelegate` and must never be overwritten. Early versions
let `PopupWindowController` overwrite the single `onAction` closure, breaking the global
hotkey after the first popup open. The fix was two separate closures.

### 6. ⌫ guard for search text field
The `.delete` shortcut uses keyCode 51 (backspace). When the search `NSTextField` is focused,
backspace must reach the text field, not delete the selected clip. `ShortcutManager` checks
`NSApp.keyWindow?.firstResponder is NSTextView` and passes the event through when true.

### 7. Paste timing — two nested `asyncAfter` delays
The paste flow needs 80ms for the previous app to activate before Cmd+V is sent, then a
further 50ms for the event injection. Collapsing to a single delay or using 0ms causes missed
pastes in some apps (especially Electron-based ones). Do not reduce these delays.

### 8. Carbon callback — file-scope global, not `Unmanaged`
The Carbon `InstallEventHandler` callback is a plain C function — it cannot capture Swift
context. The manager instance is stored in a `nonisolated(unsafe) private var _shortcutManager`
file-scope global. Using `Unmanaged` is fragile across rebuilds. This pattern is intentional.

### 9. Swift concurrency — `-strict-concurrency=minimal`
`Package.swift` passes `-strict-concurrency=minimal` because GRDB 6.x + AppKit have many
`Sendable` violations under `complete` checking. Do not remove this flag without a significant
migration effort.

### 10. `ClipboardMonitor` self-capture and DittoMac exclusion
The monitor checks `sourceApp == Bundle.main.bundleIdentifier` and drops its own pastes to
avoid feedback loops when loading clips into `NSPasteboard` during paste flow.

### 11. `.contextMenu` on macOS can serve a stale menu — pair state into row `.id()`
SwiftUI's `.contextMenu(menuItems:)` on macOS is backed by an `NSMenu` that AppKit builds and
caches against the hosting view's identity. If a `ForEach` row's `.id()` doesn't change across
a state update, right-clicking the *same* row can keep showing the menu content that was true
the first time that identity rendered, even though the underlying `@Published` data has since
changed. Symptom hit in practice: pinning a clip left the context menu showing "Pin" instead of
"Unpin" forever, because the row's `.id()` was just `entry.id` and didn't change when
`isPinned` flipped. Fix: fold any state the menu depends on into the row's `.id()` (see
`MainView.rowID(for:)`, which uses `"\(id)-\(isPinned)"`) so a state change forces SwiftUI to
fully rebuild the row and its `NSMenu`. Pair this with making the underlying toggle logic
itself DB-authoritative (`DatabaseManager.togglePin(id:)` reads-then-writes the current DB
state inside one transaction, never trusting a possibly-stale Swift-side struct) — the `.id()`
trick fixes the *display*, but the decision logic must not depend on stale state either.

### 12. Dedup must bump-to-top, not drop — re-copies are the common case
The original capture path guarded inserts with `isDuplicate(crc32)` over *all-time* history and
`return`ed on a match, so any content the user had *ever* copied before was silently dropped —
felt like "the app misses many clips." Most everyday copies are repeats (URLs, snippets, emails,
commands), so this hit constantly, and the matched older entry wasn't resurfaced either. Fix:
`DatabaseManager.store(_:)` does find-or-insert atomically in one write transaction — on a
`(crc32, contentType)` match it bumps the existing row's `createdAt` to the top (same mechanism as
`recordPaste`), else inserts. This mirrors the app's existing "paste/⌘C moves clip to top" UX and
removes the check-then-insert race between concurrent `onNewClip` `Task`s. Match on `contentType`
too, so a CRC32 collision across types can't merge unrelated clips. Regression tests:
`store_*` in `DatabaseManagerTests.swift`.

---

### 13. Search must be substring, not FTS5 prefix — LIKE, not MATCH
`search()` originally used FTS5 (`clips_fts MATCH '"token"*'`). FTS5 prefix queries only match
at *token boundaries* — `"foo"*` matches `foobar` but never `barfoo` or the middle of a word.
Symptom: searching `Manager` would not find `DatabaseManager`, and users complained they had to
type the *complete* word/phrase to get any result. Fix: `search()` now matches with
`lower(content) LIKE '%token%' ESCAPE '\'` (also over `title`), one clause per whitespace token,
ANDed — so every token must appear as a substring, in any order, anywhere. `lower()` on both
sides gives full (incl. non-ASCII) case-insensitivity; SQLite's built-in `LIKE` only folds ASCII.
User wildcards (`%`, `_`) and the escape char are escaped via `escapeLikePattern`. Ordering is
most-recent-first (pinned lead), matching `fetchRecent` — the old `bm25()` relevance ranking is
gone by design. Trade-off: `LIKE '%…%'` can't use an index, so it's a full scan — fine at the
default 500-row `historyLimit`, revisit if the limit grows large. Regression tests: `search_*`
in `DatabaseManagerTests.swift`.

## Where to look for common tasks

| Task | File(s) |
|---|---|
| Add a new shortcut action | `ShortcutAction` enum in `ShortcutManager.swift`, then `handleAction` in `PopupWindowController.swift` |
| Change popup size/position | `PopupWindowController.init` and `show(relativeTo:)` |
| Add a database column | New migration in `DatabaseManager.setup()`, update `ClipboardEntry` struct |
| Change polling interval | `ClipboardMonitor.pollInterval` |
| Add a new settings pane | New SwiftUI view under `UI/Settings/`, add tab to `SettingsView.swift` |
| Debug search missing/partial results | `DatabaseManager.search(_:)` — LIKE substring matching, not FTS5; see gotcha #13 |
| Debug paste not working | Check Accessibility grant, verify `.cghidEventTap` tap, check timing delays in `paste()` |
| Debug hotkey not firing | Check `_shortcutManager` is set, verify `onGlobalAction` not overwritten |
| Debug pin/unpin UI not updating | `DatabaseManager.togglePin(id:)` (DB-authoritative toggle), `MainView.rowID(for:)` (forces row/menu rebuild) — see gotcha #11 |
| Release a new version | Trigger `build.yml` workflow dispatch with version tag |
| Run the test suite | `make test` / `swift test` — see `Tests/DittoMacTests/` |
