# CrackCrew for Windows — port notes

This directory holds the Windows build. It is a port of the macOS app in `Sources/`, not a wrapper
around it: SwiftUI, AppKit, NaturalLanguage, Accelerate and `sandbox-exec` do not exist on Windows,
so every line is rewritten in C# (WPF, .NET 8) while the behaviour, the data model, the prompt
texts, the control protocol and the on-disk layout of the task directory follow the Swift code one
to one.

```
windows/
  CrackCrew.Core      the port of Sources/GlassCrewCore — no UI types, testable from a console
  CrackCrew.App       the port of Sources/GlassCrew — WPF windows and controls
  CrackCrew.Checks    the port of Tests/GlassCrewTests — a console runner, same check style
  scripts/            build_app.ps1 (app bundle), run-checks.ps1
```

Nothing in `windows/` is used by the macOS build and nothing outside `windows/` is modified.

## Build

```powershell
dotnet build windows/CrackCrew.Core/CrackCrew.Core.csproj     # core library
dotnet build windows/CrackCrew.App/CrackCrew.App.csproj       # the app (Windows 10 1903+)
pwsh windows/scripts/run-checks.ps1                           # regression checks
```

There are no NuGet dependencies. SQLite is the `winsqlite3.dll` that ships with Windows (FTS5
included); secrets are protected with DPAPI; HTTP is `HttpClient`.

## Mapping from Swift (the rules every ported file follows)

| Swift | C# |
|---|---|
| `struct` / `enum` model types, `Codable` | `record` in `Models/Models.cs`; collections are `ValueList<T>` / `ValueMap<K,V>` so `==` stays structural |
| `actor` | `sealed class X : AsyncActor`; each method's body runs inside `Exclusive(...)` |
| `@MainActor` | `MainActor.Run(...)` (the WPF dispatcher is registered at startup) |
| `ObservableObject`, `@Published` | `ObservableObject.SetProperty(...)` |
| `Mutex<State>.withLock { }` | `lock (gate) { }` |
| `NotificationCenter.default.post(name:)` | `CrewNotifications.StorageFailure` event |
| `DispatchQueue.main.async` | `MainActor.Post(...)` |
| `Process` (child) | `ChildProcess` — owns a job object, so killing it ends the whole tree |
| `Subprocess.run` | `await Subprocess.Run(...)` (same flags: timeout, output boundary, drain window) |
| `URL` | `string` path; `Paths.Append`, `Paths.RealPath`, `Paths.FileName` |
| `Date` | `DateTimeOffset` (`Dates.*` helpers) |
| `UUID` | `Guid` |
| `JSONEncoder` / resilient `init(from:)` | `CrewJson.Encode` / `CrewJson.Decode` (missing fields and unknown enum values fall back to defaults) |
| `NLTokenizer` | `NlTokenizer` (CJK bigrams — see below) |
| `Accelerate` vector math | plain loops / `Vector<T>` |
| Keychain `SecItem*` | `SecretStore` (DPAPI) |
| `CFNetworkCopySystemProxySettings` | `SystemProxy.Query()` |
| `ProcessInfo.beginActivity` | `PowerManagement.BeginActivity()` (returns `IDisposable`) |
| `NSRegularExpression` | `System.Text.RegularExpressions.Regex` |
| `String.count` / `prefix` / `suffix` | `Text.Count` / `Text.Prefix` / `Text.Suffix` (grapheme clusters, like Swift) |

## Views (SwiftUI → WPF)

`Sources/GlassCrew/Views/*.swift` map to `CrackCrew.App/Views/*.cs`. Views are built in C# from the
same primitives the macOS layout uses (stacks, grids, rounded surfaces); XAML is only used for the
window shells. The reference view is `WatchdogBannerView.cs` — read it before porting another one.

| Swift | C# |
|---|---|
| `struct XView: View` + `var body` | `sealed class XView : StoreView` + `Update()` (rebuilds the visible content from the store) |
| `@ObservedObject var store` | the `Store` property of the base class; `Update()` runs after every store change while loaded |
| `@State var x` | a field; views may pass a `Binding<T>` (`$x`) down so a child can write it |
| `.onChange(of: store.selectedRoomId)` | compare the last seen value inside `Update()` |
| `onReceive(NotificationCenter…)` for the shell's names | subscribe to the `AppShell.*` events in `Loaded`, unsubscribe in `Unloaded` |
| `.sheet(isPresented:)` | `new SheetWindow(new XSheetView(store))` shown with `ShowDialog()` (or owner-set `Show()`) |
| `.popover(isPresented:)` | `Popovers.Show(anchor, content)` |
| `.frame(width:height:)` | `Width` / `Height` (same point values: WPF units are points) |
| `HStack` / `VStack` / `Spacer` | `ViewKit.Row(spacing)` / `ViewKit.Column(spacing)` / `ViewKit.Spacer()` (`SpacedPanel`) |
| `Text(...).font(.system(size:))` | `ViewKit.Caption(...)` (one line) / `ViewKit.Body(...)` (wraps) |
| `Image(systemName:)` | `ViewKit.Icon(name)` / `Icons.Element(name)` — keep the SF Symbol name |
| `Button(label).buttonStyle(.plain)` | `ViewKit.TextButton(...)` / `ViewKit.IconButton(...)` |
| `.animation(...)` / `.transition(.opacity)` | `ViewKit.Fade(element, visible, seconds)`; other animations are omitted |
| `TimelineView(.periodic)` | a `DispatcherTimer` that exists only while the view shows something |
| `GlassTheme.*` colours | theme brushes by key: `TextPrimaryBrush`, `TextSecondaryBrush`, `TextTertiaryBrush`, `HairlineBrush`, `SubtlePillFillBrush`, `UserBubbleBlueBrush`, `AppleBlue/Green/Orange/Red/Purple/YellowBrush`, `Accent*Brush`; surfaces: the styles `GlassCard`, `GlassCapsule`, `ChatSurface`, `ChatSurfaceError`, `UserBubble`, `SubtlePill`, `SurfaceCard` |
| `@Environment(\.colorScheme)` | `ViewKit.IsDark`; the brushes swap on their own when the theme changes |
| `@AppStorage("glasscrew.appearance")` | `App.LoadAppearance()` / `App.SaveAppearance(mode)` |
| `.help("…")` | `ToolTip`; also set the automation name on icon-only buttons |
| `String(format: "%02d:%02d")` | `string.Format(CultureInfo.InvariantCulture, "{0:00}:{1:00}", …)` |
| Charts (`Charts` framework) | WPF `Canvas` / `Shapes` drawn by the view (keep dependency-free) |

Rules for every view:

- Re-read the store in `Update()`; never cache room or message objects across updates — the store
  replaces them. `RefreshesOn` may skip the property names a view does not display (the chat timeline
  should not rebuild on every unrelated change).
- Text is the Chinese text of the Swift file, unchanged.
- Commands that need `Ctrl` go through `AppMenu`; views only expose buttons.
- Verify what you port: add a case to `Previews.Show` (`CRACKCREW_PREVIEW=<name>`), run the app with
  `CRACKCREW_SCREENSHOT=<png>` and look at the PNG. Failures land in `<png>.err`.

## Platform substitutions

These are the places where the Windows build cannot do what the macOS build does, and what it does
instead. Everything not listed here is a direct translation.

### Sandbox (`WorkspaceSandbox.swift` → `WorkspaceSandbox.cs`)

The macOS profile is `(allow default) (deny file-write*)` plus write allowances for the temp
directory, the room (Auto mode) and OpenCode's XDG directories, with the room's `.git` denied.

Windows has no seatbelt. The build uses **Windows Integrity Control**, the mechanism browser
sandboxes use: the child gets a token derived from the app's own token, lowered to Low integrity, so
it cannot write to anything that is not labelled Low. The writable paths get an inheritable Low
label; `.git` keeps a Medium label; Safe mode relabels the room Medium. Scope is unchanged: the
outer sandbox applies to OpenCode and custom CLI members only, exactly as on macOS; `agy` and
`codex` rely on their own sandbox flags; Turbo has no sandbox.

One label timing note: integrity labels are applied per child launch and cannot be set on a
`.git` directory that does not exist yet. The checkpoint engine creates the repo between launches,
so it is labelled from the next launch on; a CLI that runs `git init` itself mid-session is only
labelled at the next launch. Like the seatbelt profile this is a guardrail, not a security
boundary.

A write-restricted token was tried first — it maps onto the profile more literally — and rejected
after measuring that Windows does not enforce it for file writes (a child holding one wrote to every
location tested). Details are in the comment at the top of `WorkspaceSandbox.cs`.

Differences that remain:

- Labels are not scoped to one process. Any Low integrity process on the machine can write a
  Low-labelled directory, so the OpenCode allowance applies to that program's whole data directory.
- The temp allowance is a private scratch directory (`%LOCALAPPDATA%\CrackCrew\SandboxTemp`), not
  the user's temp directory.
- The room directory must be on NTFS or ReFS.
- OpenCode's data, state and cache directories are created and labelled if they do not exist yet,
  because a sandboxed child cannot create them. Its *config* directory stays unwritable, exactly as
  on macOS — and since OpenCode creates that directory on first launch, it has to have been started
  once outside the app before it can be used in Safe or Auto mode.

Like the seatbelt profile this is a guardrail, not a security boundary: reads and network are open.

### Process control (`Subprocess.swift` → `Subprocess.cs`)

- Windows has no `SIGTERM` for pipe-attached console children. A stop request and a forced kill both
  end the process tree; the stdin pipe is closed first so CLIs can flush their session.
- Every child runs in a job object, so nothing a CLI spawns outlives the run.
- npm installs CLIs as `.cmd` shims. A shim is resolved to its target — `node.exe <entry.js>` for a
  script package, the program itself when the package ships a native executable (opencode ≥ 1.19
  does) — and never routed through `cmd.exe`, which would reinterpret `&`, `|`, `%` and `"` inside a
  prompt passed as an argument.
- `opencode` is the one driver that could be exercised against the real CLI and a real model on
  Windows (opencode 1.19.6, the version the macOS arguments were verified against): answering,
  tool use, usage reporting and prefix-cache hits all behave as on macOS in Safe and Auto mode.
  `agy`, `codex` and the OpenAI-compatible API driver are translated but were not available to run.
- The custom-CLI host shell is PowerShell (`-NoProfile -NonInteractive -Command`) instead of
  `/bin/zsh -c`. PowerShell doubles a literal apostrophe (`''`) where zsh uses the `'''` trick —
  the port escapes per host, so prompts containing `'` survive either shell.

### Environment (`EnvironmentResolver.swift` → `EnvironmentResolver.cs`)

The macOS build probes the login shell because an app launched from Finder lacks shell exports. The
Windows counterpart of that problem is an app launched from Explorer missing PATH and API-key
changes made after sign-in, so the persisted user and machine environments are merged in through the
same allow-list. Standard CLI install locations (`%APPDATA%\npm`, `~\.opencode\bin`,
`%LOCALAPPDATA%\Microsoft\WinGet\Links`) are put on PATH.

### Tokenization (`GalaxySearchText.swift`)

Windows has no inbox dictionary segmenter. CJK runs are indexed as overlapping character bigrams
and Latin runs as words. Indexing and querying share the function, so retrieval is self-consistent,
but the term statistics differ from the macOS build and the two builds' `galaxy.db` files are not
interchangeable.

### Stopping the system from sleeping

`ProcessInfo.beginActivity` becomes `SetThreadExecutionState`, held by a dedicated thread for as
long as the lease is alive.

### Visuals

Liquid Glass, SF Symbols and Apple Charts have no equivalents. The WPF build draws its own acrylic
surfaces, uses Segoe Fluent Icons in place of SF Symbols, and renders the usage dashboard charts
with its own vector code so the project stays dependency-free.
