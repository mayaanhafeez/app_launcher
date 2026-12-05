import AppKit

enum RowKind: String, Sendable {
    case action
    case menu
    case app
    case notice
    case separator
    /// The synthetic row that leaves a submenu. It backs no `MenuNode`, so every
    /// place that looks a row up by id has to check for it first.
    case back
}

/// An action described by Lua and executed by the host. Provider states have no
/// execution globals, so a provider row *describes* what to run and the host runs
/// it — that is what keeps dynamic rows sandboxed but still actionable.
enum ScriptAction: Sendable, Equatable {
    case shell(String)
    case appleScript(String)
    case open(String)
    case url(String)

    static let queryToken = "{query}"
    /// The row's own `value`, on a command row. Same escaping as `{query}`, and the
    /// reason command output no longer needs to carry an action of its own: the node
    /// writes the command, the output only fills this hole in it.
    static let valueToken = "{value}"

    private var template: String {
        switch self {
        case .shell(let value), .appleScript(let value), .open(let value), .url(let value): return value
        }
    }

    var wantsQuery: Bool { template.contains(Self.queryToken) }

    /// Substitutes the live query into `{query}`, escaped for the destination.
    /// Shell values arrive already single-quoted, so `brew install {query}` is safe
    /// to write bare.
    func resolved(query: String) -> ScriptAction {
        resolved(query: query, value: nil)
    }

    /// Both tokens in **one pass**, so a substituted value containing the literal
    /// text `{query}` is not itself rewritten — the whole point is that nothing
    /// arriving from output gets a second reading.
    func resolved(query: String, value: String?) -> ScriptAction {
        let template = self.template
        guard template.contains(Self.queryToken) || (value != nil && template.contains(Self.valueToken)) else { return self }
        let substituted = Self.substitute(template, query: query, value: value, escape: escaper)
        switch self {
        case .shell: return .shell(substituted)
        case .appleScript: return .appleScript(substituted)
        case .open: return .open(substituted)
        case .url: return .url(substituted)
        }
    }

    private var escaper: (String) -> String {
        switch self {
        case .shell: return Self.shellQuoted
        case .appleScript: return Self.appleScriptQuoted
        case .open: return { $0 }
        case .url: return Self.urlEncoded
        }
    }

    private static func substitute(_ template: String, query: String, value: String?, escape: (String) -> String) -> String {
        var out = ""
        var rest = Substring(template)
        while true {
            // Whichever token comes first in what is left. Asking for them separately
            // is what makes this one pass: the replacement is appended to `out` and
            // never looked at again, so a value containing `{query}` stays literal.
            let queryHit = rest.firstRange(of: queryToken)
            let valueHit = value.flatMap { _ in rest.firstRange(of: valueToken) }
            let next: (range: Range<Substring.Index>, text: String)?
            switch (queryHit, valueHit) {
            case (let q?, let v?): next = q.lowerBound <= v.lowerBound ? (q, query) : (v, value ?? "")
            case (let q?, nil): next = (q, query)
            case (nil, let v?): next = (v, value ?? "")
            case (nil, nil): next = nil
            }
            guard let hit = next else { break }
            out += rest[rest.startIndex..<hit.range.lowerBound]
            out += escape(hit.text)
            rest = rest[hit.range.upperBound...]
        }
        return out + rest
    }

    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Newlines are escaped alongside quotes and backslashes: a raw newline inside an
    /// AppleScript string literal is a syntax error, not an injection, but it is still
    /// a value from outside deciding whether the script compiles.
    static func appleScriptQuoted(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }

    static func urlEncoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
    }
}

struct MenuNode: Sendable {
    let id: String
    let parent: String
    let kind: RowKind
    let label: String
    /// Header text while this submenu is open. Defaults to `label`.
    var title: String = ""
    let detail: String
    let symbol: String
    /// Path to a custom image, `~` allowed. Wins over `symbol` when set.
    var iconPath: String = ""
    /// Extra route names for `kitsunectl show <alias>`; also searchable.
    var aliases: [String] = []
    let provider: String?
    /// A shell command whose stdout becomes rows while this submenu is open. Like
    /// `provider`, it belongs to the menu that declares it, and may contain `{query}`.
    var command: String = ""
    /// What activating one of those command rows does. The output supplies text and
    /// nothing else, so the authority to run something stays here, on the node the
    /// config wrote — `{value}` is the only thing a row gets to fill in, escaped for
    /// its destination exactly as `{query}` is.
    var onSelect: ScriptAction? = nil
    let actionReference: Int32?
    let scriptAction: ScriptAction?
    let order: Int
    /// Exempt from the fuzzy filter and pinned below the filtered results. This is
    /// what makes `{query}` usable on a static row: an ordinary item goes through the
    /// filter, so typing the argument removes the very row meant to consume it.
    var keep: Bool = false
    /// Never listed, but still reachable by search, alias and `kitsunectl invoke` — the
    /// inverse of `keep`, and the same code path.
    var hidden: Bool = false

    var headerTitle: String { title.isEmpty ? label : title }
    /// Leaf id segment, so `install.editor.zed` is findable by typing "zed".
    var leafID: String { String(id.split(separator: ".").last ?? "") }
    var searchText: String { searchText(includingDetail: true) }

    func searchText(includingDetail: Bool) -> String {
        let base = "\(label) \(leafID) \(aliases.joined(separator: " "))"
        return includingDetail ? "\(label) \(detail) \(leafID) \(aliases.joined(separator: " "))" : base
    }
}

struct DisplayRow: @unchecked Sendable, Equatable {
    let id: String
    let kind: RowKind
    let label: String
    let detail: String
    let symbol: String
    let image: NSImage?
    let score: Int
    /// `var` so the drilldown divider can be marked on the row in place. Rebuilding
    /// the row to change it had to name every field, and dropped `rowAction`.
    var section: String
    /// Set on provider rows, which have no backing `MenuNode` to look up.
    var action: ScriptAction? = nil
    /// Set on the rows of an actions menu, which back no `MenuNode` either — and
    /// unlike `action`, describe something the host does rather than something it
    /// hands to Lua.
    var rowAction: RowAction? = nil
}

struct AppEntry: @unchecked Sendable {
    let id: String
    let name: String
    let path: String
    let searchText: String
}

/// What a chord does when it fires. A hotkey that only ever opened the root menu is
/// a launcher shortcut; one that can open a route, or run a node without showing
/// anything at all, is a keybinding daemon.
enum HotKeyTarget: Sendable, Equatable {
    /// Toggle the panel at a route. `"root"` is the historical behaviour.
    case toggle(String)
    /// Fire a node's action directly, with no panel. Resolved through
    /// `MenuController.invoke(id:)`, the same entry point `kitsunectl invoke` uses.
    case invoke(String)
}

/// One global chord, configurable from `config.lua`.
struct HotKeySpec: Sendable, Equatable {
    var key: String = "space"
    var modifiers: [String] = ["option"]
    var target: HotKeyTarget = .toggle("root")

    /// The chord as a user wrote it, for a notice naming the one that failed.
    var chord: String { (modifiers + [key]).joined(separator: "+") }
}

/// The row that leaves a submenu, configured by `back = { ... }` in config.lua.
/// `back = false` there switches it off entirely.
struct BackRowSpec: Sendable, Equatable {
    var enabled = true
    var label = "Back"
    /// SF Symbol name; empty leaves the icon slot blank.
    var symbol = "chevron.left"
    var detail = ""
    /// `"top"` or `"bottom"` — anything else reads as top.
    var position = "top"

    var atTop: Bool { position.lowercased() != "bottom" }
}

/// The status item, configured by `menu_bar = { ... }` in config.lua. `menu_bar = false`
/// removes it entirely — which also removes the only way to reload or quit without
/// `kitsunectl`, since the app is `LSUIElement` and builds no main menu.
struct MenuBarSpec: Sendable, Equatable {
    var enabled = true
    /// SF Symbol for the button. An unknown name leaves the button's image alone
    /// rather than blanking it, on the same argument as `GlobalHotKey.register`.
    var symbol = "circle.dashed"
    /// Text drawn beside the symbol. Empty is the icon-only default.
    var title = ""
}

/// Clipboard history, from `clipboard = { ... }` in config.lua. **Off by default**:
/// a launcher that starts recording everything you copy without being asked is not a
/// good default, and one that writes it to disk unasked is worse.
struct ClipboardSpec: Sendable, Equatable {
    var enabled = false
    /// How many entries to keep. The oldest fall off the end.
    var limit = 100
    /// `NSPasteboard` has no change notification, so this is how often it is looked
    /// at. Floored at 0.1s — this runs for the life of the process.
    var pollInterval: TimeInterval = 1
    /// Write the history to disk, so it survives a restart. Off unless asked for.
    var persist = false
}

/// Positional shortcuts for the visible list: the nth key activates the nth row.
/// Configured by `shortcuts = { ... }` in config.lua; `shortcuts = false` switches
/// them off. Kept pure — no AppKit state beyond the flags — so the key map is
/// testable without a window, like `VimKeys`.
struct ShortcutSpec: Sendable, Equatable {
    var enabled = true
    /// Modifier names from the same vocabulary as `hotkey.mods`.
    var modifiers: [String] = ["command"]
    /// Key characters by position: the first activates row 1, the second row 2, and
    /// so on. Ten by default, so "0" is the tenth row rather than the zeroth.
    var keys: [String] = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"]
    /// Draw each row's shortcut on its right-hand side.
    var hints = true

    var flags: NSEvent.ModifierFlags {
        modifiers.reduce(into: NSEvent.ModifierFlags()) { mask, name in
            switch name.lowercased() {
            case "command", "cmd", "super": mask.insert(.command)
            case "option", "opt", "alt": mask.insert(.option)
            case "control", "ctrl": mask.insert(.control)
            case "shift": mask.insert(.shift)
            default: break
            }
        }
    }

    /// Modifier glyphs in the order macOS writes them, so a hint reads the way the
    /// same chord would in any other menu.
    var modifierGlyphs: String {
        let flags = self.flags
        var glyphs = ""
        if flags.contains(.control) { glyphs += "\u{2303}" }
        if flags.contains(.option) { glyphs += "\u{2325}" }
        if flags.contains(.shift) { glyphs += "\u{21E7}" }
        if flags.contains(.command) { glyphs += "\u{2318}" }
        return glyphs
    }

    /// What to draw on the row at `position`, or nil where there is no key for it.
    func hint(at position: Int) -> String? {
        guard enabled, hints, keys.indices.contains(position) else { return nil }
        return modifierGlyphs + keys[position].uppercased()
    }

    /// The 0-based list position a key press selects, or nil if it isn't a shortcut.
    /// Only the four intent-carrying modifiers are compared: caps lock and the
    /// numeric-pad/function bits ride along on ordinary presses and would otherwise
    /// break an exact match.
    func position(for characters: String, modifiers pressed: NSEvent.ModifierFlags) -> Int? {
        guard enabled else { return nil }
        let considered: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        guard !flags.isEmpty, pressed.intersection(considered) == flags else { return nil }
        let needle = characters.lowercased()
        return keys.firstIndex { $0.lowercased() == needle }
    }
}

/// Extra places to look for `.app` bundles, from `apps = { ... }` in config.lua.
/// The built-in roots (`/Applications`, `/System/Applications`, `~/Applications`)
/// are always scanned; these are added to them.
struct AppScanSpec: Sendable, Equatable {
    /// Roots to scan, `~` allowed.
    var paths: [String] = []
    /// How many path components below a root to walk. A root like `~/dev` can be
    /// enormous, and an app buried deeper than this is not something a launcher
    /// should be turning up. Three covers every built-in root, down to
    /// `~/Applications/CrossOver/Steam/Steam.app`.
    var depth = 3
}

/// Frecency weighting, from `ranking = { ... }` in config.lua. Applied only to
/// searched results: with an empty query the config author's `order` is a deliberate
/// statement about the shape of the menu, and reordering it under the user would be
/// rearranging their furniture.
struct RankingSpec: Sendable, Equatable {
    var enabled = true
    /// Seconds after which a row's frecency discount halves. Two weeks by default.
    var halfLife: TimeInterval = 14 * 24 * 3600
    /// Ceiling on the discount, in fuzzy-score units. `FuzzyMatcher` charges roughly
    /// 8 per non-contiguous character, so 12 outranks a match one word deeper without
    /// overturning a genuinely better one.
    var weight: Double = 12
}

/// Result limits, from `search = { ... }` in config.lua. These were compile-time
/// constants in `MenuController`, which — by the same argument the theme is built on
/// — made them values no user could ever reach.
struct SearchSpec: Sendable, Equatable {
    /// Cap on app rows merged into `root` and `apps` under a non-empty query.
    var appLimit = 40
    /// Cap on the whole list. Zero means no cap, which is the historical behaviour.
    var rowLimit = 0
    /// How far `isDescendant` and `path(for:)` will walk before giving up. Guards
    /// against a cycle in hand-written `parent` links as much as against depth.
    var depth = 32
    /// Whether a node's `detail` line is part of its haystack.
    var matchDetail = true
}

/// How `command = "..."` rows are run, from `commands = { ... }` in config.lua.
/// Deliberately stricter than the Lua provider budget: this spawns a real process
/// while the user is typing.
struct CommandSpec: Sendable, Equatable {
    /// Wall-clock deadline before the process is killed. Generous next to a Lua
    /// provider's 0.15s, because a subprocess has to start before it can answer.
    var timeout: TimeInterval = 2
    /// Quiet period before a keystroke spawns anything. Non-zero by default, unlike
    /// the Lua provider debounce — spawning `brew search` on every keystroke is
    /// exactly the behaviour this feature has to avoid.
    var debounce: TimeInterval = 0.15
    var maxRows = 200
    /// Ceiling on captured stdout. A command that prints without stopping is bounded
    /// by this rather than by the deadline alone.
    var maxBytes = 1 << 20
    /// How many query results to remember, so backspacing does not respawn.
    var cacheSize = 32
    var shell = "/bin/sh"
    /// Run the shell as a login shell, sourcing the user's profile. Off by default:
    /// it is slower and inherits whatever that profile does. Turn it on when a
    /// command needs a PATH the launcher cannot guess.
    var login = false
}

/// Which terminal a `shell = ...` entry opens in, from `terminal = ...` in
/// config.lua. Terminal.app was hardcoded before this existed, which — by the same
/// argument the theme is built on — made the one thing every `shell` row touches a
/// value no user could reach.
///
/// Two families, and they are not variants of one command line. Terminal, iTerm and
/// Rex are *scripted*: the command is typed into a window that already has an
/// interactive shell on a tty, which is what keeps `read -r '?Prompt: '` working.
/// Everything else is *spawned* through `open -na <app> --args`, where argv is
/// exact and the terminal starts the shell itself.
struct TerminalSpec: Sendable, Equatable {
    /// The application name, as AppleScript and `open -a` know it: "Terminal",
    /// "iTerm", "Rex", "Ghostty", "WezTerm", "Alacritty", "kitty".
    var app = "Terminal"
    /// argv passed after `open -na <app> --args`, with `{command}` and `{shell}`
    /// substituted. Empty means "look the app up in `knownArguments`", so this only
    /// has to be written for a terminal Kitsune has no entry for — and setting it
    /// forces the spawned path even for an app that would otherwise be scripted —
    /// which, for Rex, opens the app and runs nothing, since it ignores its argv.
    var arguments: [String] = []
    /// The shell the spawned path runs the command in. Empty resolves to `$SHELL`,
    /// falling back to `/bin/zsh`, at launch time rather than at decode time.
    var shell = ""

    /// The apps driven by AppleScript rather than by argv. Each has a way to put a
    /// command into a live session; none takes one on the command line — Rex.app
    /// ignores its argv, so `open -na Rex --args` would only start a second copy.
    static let scripted: Set<String> = ["terminal", "apple terminal", "iterm", "iterm2", "rex"]

    /// Whether launches into this terminal must run one at a time. Only Rex's script
    /// reads back state another launch could be changing — see `rexScript`.
    var serializesLaunches: Bool { arguments.isEmpty && app.lowercased() == "rex" }

    /// argv templates for the terminals whose flags differ from the `-e` majority.
    /// Adding a terminal means adding a line here, not a code path.
    static let knownArguments: [String: [String]] = [
        "kitty": ["{shell}", "-ic", "{command}"],
        "wezterm": ["start", "--", "{shell}", "-ic", "{command}"],
    ]

    /// `-e <shell> -ic <command>` — Ghostty, Alacritty and most others. `-i` matters:
    /// a non-interactive shell prints no prompts, so an interactive `read` in a
    /// `shell = ...` entry would sit there silently.
    static let defaultArguments = ["-e", "{shell}", "-ic", "{command}"]
}

/// Execution limits for Lua providers, from `providers = { ... }` in config.lua.
struct ProviderSpec: Sendable, Equatable {
    /// Wall-clock deadline for one provider call.
    var timeout: TimeInterval = 0.15
    /// Instruction ceiling enforced by the count hook.
    var instructions = 1_000_000
    /// Quiet period before a keystroke runs the provider. Zero — the default — fires
    /// on every keystroke, exactly as before.
    var debounce: TimeInterval = 0
}

struct Settings: Sendable {
    /// Every bound chord. A single-element list is the default, and `hotkey = { ... }`
    /// still decodes into one, so a config written before this existed is unaffected.
    var hotKeys: [HotKeySpec] = [HotKeySpec()]
    var ranking = RankingSpec()
    var search = SearchSpec()
    var providers = ProviderSpec()
    var commands = CommandSpec()
    /// Quiet period after a config-directory event before reloading.
    var watchDebounce: TimeInterval = 0.08
    /// Modal navigation, off unless `vim = true` in config.lua.
    var vimMode = false
    /// Open as a bare search field, the way Spotlight does: at root with nothing typed
    /// the list is not drawn at all, and the first keystroke expands the card. Off by
    /// default, because the menu tree is the point of a launcher that has one — this
    /// trades discoverability for a quieter opening.
    var showSearchOnly = false
    /// Launch at login, off unless `login_item = true` in config.lua. Registering
    /// something with launchd is not a thing to do to a user by default.
    var loginItem = false
    var back = BackRowSpec()
    var shortcuts = ShortcutSpec()
    var apps = AppScanSpec()
    var menuBar = MenuBarSpec()
    var clipboard = ClipboardSpec()
    var files = FileSpec()
    var terminal = TerminalSpec()
}

/// Path completion, configured by `files = { ... }` in config.lua; `files = false`
/// switches it off. On by default, unlike the clipboard: this reads a directory only
/// while a path is on screen and remembers nothing.
struct FileSpec: Sendable, Equatable {
    var enabled = true
    /// Dotfiles stay hidden unless asked for — or unless the fragment being typed
    /// starts with a dot, which is the only reason anyone types one.
    var showHidden = false
    /// How many entries a listing may show. A home directory is fine; `/usr/bin` is
    /// a thousand rows nobody is going to read.
    var limit = 40
}

// MARK: - Vim mode

enum InputMode: Sendable {
    case normal
    case insert
}

/// What a normal-mode key press means. Kept free of AppKit state so the key map is
/// testable on its own.
enum VimAction: Equatable, Sendable {
    case moveDown
    case moveUp
    /// `/` — clear the query and start typing.
    case beginSearch
    /// `i` — resume typing where the cursor was left.
    case insertAtCursor
    /// `a` — append at the end of the query.
    case insertAtEnd
    /// `s` — replace the query and start typing.
    case substitute
    /// Normal mode swallows unmapped keys, so letters never reach the field.
    case ignore
    /// Modified keys stay with AppKit so system shortcuts keep working.
    case passThrough
}

enum VimKeys {
    static func normalModeAction(characters: String, modifiers: NSEvent.ModifierFlags) -> VimAction {
        if !modifiers.intersection([.command, .control, .function]).isEmpty { return .passThrough }
        switch characters {
        case "j": return .moveDown
        case "k": return .moveUp
        case "/": return .beginSearch
        case "i": return .insertAtCursor
        case "a": return .insertAtEnd
        case "s": return .substitute
        default: return .ignore
        }
    }
}

// MARK: - Editing keys

/// A standard text-editing command, named by the responder action the field editor
/// already implements. Dispatching to those is what keeps selection, undo
/// registration and the pasteboard's own rules with `NSTextView` instead of
/// reimplementing any of it here.
enum EditingAction: Equatable, Sendable {
    case selectAll
    case copy
    case paste
    case cut
    case undo
    case redo

    var selector: Selector {
        switch self {
        case .selectAll: return #selector(NSResponder.selectAll(_:))
        case .copy: return #selector(NSText.copy(_:))
        case .paste: return #selector(NSText.paste(_:))
        case .cut: return #selector(NSText.cut(_:))
        // No AppKit class declares `undo:`/`redo:` — they are nil-targeted menu
        // actions that the responder chain resolves onto the field editor's undo
        // manager, so there is no method for `#selector` to name.
        case .undo: return Selector(("undo:"))
        case .redo: return Selector(("redo:"))
        }
    }
}

/// The Edit menu's key equivalents, as a map. The app is `LSUIElement` and never
/// builds a main menu, so nothing in the process supplies ⌘A/⌘C/⌘V/⌘X/⌘Z to the
/// field editor — this stands in for the menu that isn't there. Pure, like
/// `VimKeys`, so the chord rules are testable without a window.
enum EditingKeys {
    /// Only the four intent-carrying modifiers are compared, as in `ShortcutSpec`:
    /// caps lock and the function/numeric-pad bits ride along on ordinary presses.
    /// The chord has to be exactly ⌘ (⌘⇧ for redo) — ⌘⌥C belongs to somebody else.
    static func action(characters: String, modifiers: NSEvent.ModifierFlags) -> EditingAction? {
        let considered: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        let flags = modifiers.intersection(considered)
        guard flags == .command || flags == [.command, .shift] else { return nil }
        // Shift is the one modifier `charactersIgnoringModifiers` still applies, so
        // ⌘⇧Z arrives as "Z".
        switch characters.lowercased() {
        case "a" where flags == .command: return .selectAll
        case "c" where flags == .command: return .copy
        case "v" where flags == .command: return .paste
        case "x" where flags == .command: return .cut
        case "z": return flags == .command ? .undo : .redo
        default: return nil
        }
    }
}

/// What one Escape press does: clear what was typed, and only on an empty field go
/// back a level — which at root hides the panel. Doing both in one press made a
/// search at root dismiss the panel outright, taking the query with it.
enum EscapeStep: Equatable {
    case clearQuery
    case back

    static func next(query: String) -> EscapeStep {
        query.isEmpty ? .back : .clearQuery
    }
}

// MARK: - Placement

/// Where the card sits on its display.
enum PanelAnchor: String, Sendable, CaseIterable {
    /// The historical placement: centred on the visible frame.
    case center
    /// Flush with the top of the visible frame, centred horizontally.
    case top
    /// Hanging below the pointer, the way a context menu does.
    case mouse
    /// Centred on the focused window, falling back to `.mouse` when the
    /// Accessibility API has nothing to report.
    case activeWindow = "active-window"
}

/// Which display the card lands on.
enum PanelScreenChoice: String, Sendable, CaseIterable {
    /// The display under the pointer — what the panel has always used.
    case mouse
    /// The primary display, the one holding the menu bar.
    case main
    /// The display holding the focused window, falling back to `.mouse`.
    case active
}

/// The wash drawn over the screen behind the panel while it is open. Off unless
/// `theme.lua` sets `tint`.
///
/// The colour is held as a *role* rather than a resolved `NSColor` because a display in
/// `screens = { ... }` can pick its own palette: resolving at decode time would fix the
/// global palette's `bg` onto every display, where resolving against each display's
/// theme tints that display in its own scheme.
struct TintSpec: Sendable, Equatable {
    enum Mode: String, Sendable, CaseIterable {
        /// A palette role or a fixed colour — `bg` by default, so it dims in the
        /// theme's own tone.
        case color
        /// A neutral black wash that ignores the palette. A real greyscale of what is
        /// behind the panel would need Screen Recording, so this is a dim, not a filter.
        case monochrome
    }

    enum Color: Sendable, Equatable {
        case role(String)
        case fixed(NSColor)
    }

    enum Screens: String, Sendable, CaseIterable {
        /// Only the display the panel landed on.
        case panel
        case all
    }

    /// The roles `color` may name — the same names `theme.lua` sets them by.
    static let roles = ["bg", "surface", "fg", "fg_muted", "accent", "border"]

    var enabled = false
    var mode: Mode = .color
    var color: Color = .role("bg")
    /// Nil means the mode's default, so switching a display to `monochrome` picks up the
    /// heavier alpha a black wash needs rather than inheriting the colour wash's.
    var alpha: CGFloat? = nil
    /// 0...1, the opacity of a behind-window blur under the wash. 0 draws no effect view.
    var blur: CGFloat = 0
    var screens: Screens = .panel
    var fade: TimeInterval = 0.12

    var resolvedAlpha: CGFloat { alpha ?? (mode == .monochrome ? 0.35 : 0.15) }

    /// The wash colour against one display's theme, alpha already applied.
    func resolvedColor(in theme: Theme) -> NSColor {
        let base: NSColor
        switch (mode, color) {
        case (.monochrome, _): base = .black
        case let (.color, .fixed(value)): base = value
        case let (.color, .role(name)): base = theme.color(role: name) ?? theme.bg
        }
        return base.withAlphaComponent(resolvedAlpha)
    }

    /// Whether the overlay has anything to draw: a tint at zero alpha with no blur is
    /// switched on in name only, and is not worth a window per display.
    var isVisible: Bool { enabled && (resolvedAlpha > 0 || blur > 0) }
}

/// The panel's geometry, resolved without touching AppKit: the caller supplies the
/// visible frame, the pointer and the focused window, so every anchor and every
/// clamp is testable without a screen.
enum PanelPlacement {
    /// The display to place the card on, as an index into `screens` — which is
    /// `NSScreen.screens`, whose first element is the primary display.
    ///
    /// A point no display contains resolves to the **nearest** display, not to the
    /// primary one. Those two only differ while the display set is changing: a monitor
    /// that has just been unplugged leaves the pointer outside every remaining screen,
    /// and falling back to the primary display there anchors the card on a display the
    /// user isn't looking at — and clamps it into that display's coordinates, which is
    /// what put the card far above its anchor. Empty `screens` still yields 0, which
    /// callers treat as the fallback frame.
    static func screenIndex(
        _ choice: PanelScreenChoice,
        screens: [NSRect],
        pointer: NSPoint,
        focusedWindow: NSRect?
    ) -> Int {
        func index(containing point: NSPoint) -> Int? { screens.firstIndex { $0.contains(point) } }
        /// Squared distance from `point` to the rect, zero inside it: comparing
        /// distances needs no square root.
        func nearest(to point: NSPoint) -> Int {
            let distances = screens.map { screen -> CGFloat in
                let dx = max(screen.minX - point.x, 0, point.x - screen.maxX)
                let dy = max(screen.minY - point.y, 0, point.y - screen.maxY)
                return dx * dx + dy * dy
            }
            guard let best = distances.indices.min(by: { distances[$0] < distances[$1] }) else { return 0 }
            return best
        }
        switch choice {
        case .main: return 0
        case .mouse: return index(containing: pointer) ?? nearest(to: pointer)
        case .active:
            guard let focusedWindow else { return index(containing: pointer) ?? nearest(to: pointer) }
            // The centre rather than the origin: a window straddling two displays
            // belongs to the one showing most of it.
            let centre = NSPoint(x: focusedWindow.midX, y: focusedWindow.midY)
            return index(containing: centre) ?? index(containing: pointer) ?? nearest(to: centre)
        }
    }

    /// The card's frame: `size` anchored inside `visible`, nudged by `offset`, then
    /// clamped so neither a large offset nor a small display can push it off-screen.
    static func frame(
        size: NSSize,
        visible: NSRect,
        anchor: PanelAnchor,
        offset: CGPoint,
        pointer: NSPoint,
        focusedWindow: NSRect?
    ) -> NSRect {
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        let centred = NSPoint(x: visible.midX - width / 2, y: visible.midY - height / 2)

        var origin: NSPoint
        switch anchor {
        case .center:
            origin = centred
        case .top:
            origin = NSPoint(x: centred.x, y: visible.maxY - height)
        case .mouse:
            // Top edge at the pointer, so the list grows downwards and the card's top
            // stays put as rows come and go.
            origin = NSPoint(x: pointer.x - width / 2, y: pointer.y - height)
        case .activeWindow:
            guard let focusedWindow else {
                return frame(size: size, visible: visible, anchor: .mouse,
                             offset: offset, pointer: pointer, focusedWindow: nil)
            }
            origin = NSPoint(x: focusedWindow.midX - width / 2, y: focusedWindow.midY - height / 2)
        }

        origin.x = (origin.x + offset.x).clamped(to: visible.minX...max(visible.minX, visible.maxX - width))
        origin.y = (origin.y + offset.y).clamped(to: visible.minY...max(visible.minY, visible.maxY - height))
        return NSRect(origin: NSPoint(x: origin.x.rounded(), y: origin.y.rounded()),
                      size: NSSize(width: width.rounded(), height: height.rounded()))
    }

    /// `frame` re-anchored to hang from `top`, so a card already on screen grows and
    /// shrinks downwards instead of being placed afresh: a centred anchor moves the top
    /// edge by half of every height change, which reads as a jump rather than a resize.
    /// Still clamped to `visible`, so a card that outgrows the space below `top` slides
    /// up rather than off the screen.
    static func hanging(_ frame: NSRect, from top: CGFloat, visible: NSRect) -> NSRect {
        let y = (top - frame.height).clamped(to: visible.minY...max(visible.minY, visible.maxY - frame.height))
        return NSRect(origin: NSPoint(x: frame.origin.x, y: y.rounded()), size: frame.size)
    }
}

private extension CGFloat {
    func clamped(to range: ClosedRange<CGFloat>) -> CGFloat { Swift.min(Swift.max(self, range.lowerBound), range.upperBound) }
}

// MARK: - Theme

/// Every value the panel draws with. Layout is native, so this token set *is* the
/// entire appearance surface — anything hardcoded in Panel.swift is a value the
/// user can never reach, which is why spacing, sizing and typography all live here.
struct Theme: Sendable {
    // Palette
    var bg = NSColor(hex: "17191f")
    var surface = NSColor(hex: "22252d")
    var fg = NSColor(hex: "d8dee9")
    var fgMuted = NSColor(hex: "7f8490")
    var accent = NSColor(hex: "7aa2f7")
    var border = NSColor(hex: "3b3f4a")
    var selectionBg: NSColor? = nil
    var selectionFg: NSColor? = nil

    // Alphas, composed onto the palette rather than baked into it
    var bgAlpha: CGFloat = 0.82
    var borderAlpha: CGFloat = 1
    var selectionAlpha: CGFloat = 0.10
    var detailAlpha: CGFloat = 0.55
    var chevronAlpha: CGFloat = 0.36
    var dividerAlpha: CGFloat = 0.20
    var blur: Double = 0.82

    // Geometry
    var radius: CGFloat = 12
    var rowRadius: CGFloat = 8
    var width: CGFloat = 380
    /// Cap on panel height as a fraction of the visible screen.
    var maxHeight: CGFloat = 0.6
    var borderWidth: CGFloat = 1
    /// Nudges applied to whichever anchor `position` resolves to, in screen
    /// coordinates — positive `y` is up — and clamped along with it, so no offset can
    /// push the card off the display. The default pairs with `.center` to reproduce
    /// the placement the panel has always had.
    var offsetX: CGFloat = 0
    var offsetY: CGFloat = 28
    var position: PanelAnchor = .center
    var screen: PanelScreenChoice = .mouse

    // Spacing, all multiplied by `spacingScale`
    var spacingScale: CGFloat = 1
    var panelPadding: CGFloat = 12
    /// Per-edge overrides for `panelPadding`. Unset means "follow panelPadding", so a
    /// theme that only sets `panel_padding` keeps the uniform inset it has today.
    var paddingTop: CGFloat? = nil
    var paddingBottom: CGFloat? = nil
    var paddingSides: CGFloat? = nil
    var rowGap: CGFloat = 2
    var rowPaddingX: CGFloat = 10
    var iconSlot: CGFloat = 34
    var iconGap: CGFloat = 8
    var labelGap: CGFloat = 1
    var rowHeight: CGFloat = 44
    var rowHeightDetail: CGFloat = 56
    var dividerHeight: CGFloat = 15
    var headerGap: CGFloat = 8
    var selectionInset: CGFloat = 0
    var selectionBar: CGFloat = 0

    // Typography — one base size with a proportional scale, so `font_size` alone
    // rescales the whole panel coherently.
    var family = ""
    var fontSize: CGFloat = 13
    /// When the detail line renders: "search" (omarchy's behavior), "always", "never".
    var detailMode = "search"
    var labelWeight: NSFont.Weight = .medium
    var detailWeight: NSFont.Weight = .regular

    /// The screen tint behind the panel. Lives here rather than on `Settings` because it
    /// is appearance: it reloads with the theme and a display in `screens` can override it.
    var tint = TintSpec()
}

struct ScreenTheme: Sendable {
    let key: String
    let theme: Theme
    let paletteName: String
}

struct ThemeSet: Sendable {
    var global = Theme()
    var paletteName = ""
    var screens: [ScreenTheme] = []

    func resolved(screenNumber: String?, localizedName: String?, isMain: Bool) -> ScreenTheme {
        for alias in [screenNumber, localizedName, isMain ? "main" : nil].compactMap({ $0?.lowercased() }) {
            if let match = screens.last(where: { $0.key.lowercased() == alias }) { return match }
        }
        return ScreenTheme(key: "", theme: global, paletteName: paletteName)
    }
}

extension Theme {
    func space(_ value: CGFloat) -> CGFloat { value <= 0 ? 0 : max(1, (value * spacingScale).rounded()) }

    // Resolved, scaled edge insets. Every call site uses these rather than
    // `space(panelPadding)`, so an override reaches the layout and the content
    // sizing together.
    var topPadding: CGFloat { space(paddingTop ?? panelPadding) }
    var bottomPadding: CGFloat { space(paddingBottom ?? panelPadding) }
    var sidePadding: CGFloat { space(paddingSides ?? panelPadding) }

    private func scaled(_ multiplier: CGFloat) -> CGFloat { max(1, (fontSize * multiplier).rounded()) }

    var captionSize: CGFloat { scaled(0.833) }
    var smallSize: CGFloat { scaled(0.917) }
    var bodySize: CGFloat { scaled(1.0) }
    var titleSize: CGFloat { scaled(1.167) }
    var headingSize: CGFloat { scaled(1.333) }
    var iconSize: CGFloat { scaled(1.5) }

    /// A colour role by the name `theme.lua` sets it with, for the tokens — like
    /// `tint.color` — that refer to a role rather than carry a colour of their own.
    func color(role: String) -> NSColor? {
        switch role {
        case "bg": bg
        case "surface": surface
        case "fg": fg
        case "fg_muted": fgMuted
        case "accent": accent
        case "border": border
        default: nil
        }
    }

    var selectionFill: NSColor { (selectionBg ?? fg).withAlphaComponent(selectionAlpha) }
    var selectionText: NSColor { selectionFg ?? accent }
    var cardBackground: NSColor { bg.withAlphaComponent(bgAlpha) }
    var borderColor: NSColor { border.withAlphaComponent(borderAlpha) }
    var detailColor: NSColor { fgMuted.withAlphaComponent(detailAlpha) }
    var chevronColor: NSColor { fg.withAlphaComponent(chevronAlpha) }
    var dividerColor: NSColor { fg.withAlphaComponent(dividerAlpha) }

    /// `blur = 0` means *no effect view*, not a transparent one: the card paints
    /// `cardBackground` over a clear window either way, so switching the material off
    /// must never touch the alpha of anything the card is drawn in.
    var showsBlur: Bool { blur > 0 }
    var blurMaterial: NSVisualEffectView.Material {
        blur > 0.66 ? .hudWindow : (blur > 0.33 ? .menu : .windowBackground)
    }

    var headerHeight: CGFloat { max(space(30), headingSize + space(12)) }
    /// Leading edge of the label column: icon slot plus its gutters.
    var labelInset: CGFloat { space(rowPaddingX) + space(iconSlot) + space(iconGap) }

    func rowHeight(hasDetail: Bool) -> CGFloat { space(hasDetail ? rowHeightDetail : rowHeight) }

    /// Resolves the themed family, falling back to the system font. A named family
    /// keeps its requested weight instead of silently dropping to regular.
    func font(size: CGFloat, weight: NSFont.Weight) -> NSFont {
        guard !family.isEmpty, let base = NSFont(name: family, size: size) else {
            return .systemFont(ofSize: size, weight: weight)
        }
        let descriptor = base.fontDescriptor.addingAttributes([
            .traits: [NSFontDescriptor.TraitKey.weight: weight.rawValue]
        ])
        return NSFont(descriptor: descriptor, size: size) ?? base
    }

    static func weight(named name: String) -> NSFont.Weight? {
        switch name.lowercased() {
        case "ultralight": return .ultraLight
        case "thin": return .thin
        case "light": return .light
        case "regular", "normal": return .regular
        case "medium": return .medium
        case "semibold": return .semibold
        case "bold": return .bold
        case "heavy": return .heavy
        case "black": return .black
        default: return nil
        }
    }
}

extension NSColor {
    convenience init(hex: String) {
        let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard clean.count == 6, let value = UInt64(clean, radix: 16) else {
            self.init(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            return
        }
        self.init(
            srgbRed: CGFloat((value >> 16) & 0xff) / 255,
            green: CGFloat((value >> 8) & 0xff) / 255,
            blue: CGFloat(value & 0xff) / 255,
            alpha: 1
        )
    }
}

enum FuzzyMatcher {
    /// A query folded once, then matched against many candidates.
    ///
    /// The fold is the expensive part — `folding(options:locale:)` is a locale-aware
    /// Unicode pass and `Array(String)` allocates and breaks graphemes — and it used to
    /// happen *inside* `score`, so a keystroke folded the identical needle once per
    /// candidate: 250 times for the menu, again for every app. Preparing it once and
    /// reusing it across the loop is the whole point of this type.
    struct Query {
        /// Lowercased ASCII bytes, or nil when the query is not pure ASCII. Almost
        /// every query is, and the byte path avoids the fold and the allocation
        /// entirely; anything else still goes through the general path below.
        fileprivate let ascii: [UInt8]?
        fileprivate let characters: [Character]
        /// The query's whitespace-separated words, split once here rather than once
        /// per candidate. Only `startsWords` reads them.
        private let asciiWords: [[UInt8]]
        private let characterWords: [[Character]]

        init(_ query: String) {
            let folded = query.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            characters = Array(folded)
            characterWords = characters.split(whereSeparator: \.isWhitespace).map(Array.init)
            let bytes = Array(folded.utf8)
            ascii = bytes.allSatisfy { $0 < 0x80 } ? bytes : nil
            asciiWords = ascii?.split(whereSeparator: { $0 == 32 || $0 == 9 }).map(Array.init) ?? []
        }

        var isEmpty: Bool { characters.isEmpty }

        func score(in candidate: String) -> Int? {
            rank(in: candidate) { 0 }
        }

        /// The score a row is *ranked* by: the fuzzy score, discounted by frecency
        /// only when the query's words start words of the candidate (`startsWords`).
        ///
        /// The discount grows with the log of the use count and is unbounded against
        /// match quality, while a fuzzy score only separates a clean hit from a
        /// letter-strung one by a few dozen points. Applied to every match, "dia" put
        /// the Clipboard menu — opened often, and matched by `d`…`i`…`a` strung across
        /// "clipboard … clip history" — above the Dia app whose name *is* the query.
        /// Gating the discount rather than adding a tier to every score keeps a row
        /// with no usage ranked exactly as the fuzzy score says, and no weight can lift
        /// a strung match. `bonus` is a closure so neither it nor the word check runs
        /// for a candidate that did not match, and the candidate is folded once for both.
        func rank(in candidate: String, bonus: () -> Int) -> Int? {
            if isEmpty { return 0 }
            // Both sides must be ASCII to take the byte path: folding a non-ASCII
            // candidate can change its length and its content, and only the general
            // path knows how.
            if let needle = ascii {
                let bytes = Array(candidate.utf8)
                if bytes.allSatisfy({ $0 < 0x80 }) {
                    return Self.rank(needle, asciiWords, bytes.map(Self.lowercased), bonus: bonus, isBoundary: Self.isByteBoundary)
                }
            }
            let folded = Array(candidate.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current))
            return Self.rank(characters, characterWords, folded, bonus: bonus, isBoundary: Self.isCharacterBoundary)
        }

        /// True when each of the query's words appears *whole* at the start of a word
        /// of `candidate`, in order and without overlapping — "dia" in "Dia", "sys set"
        /// in "System Settings", "wi-fi" in "Wi-Fi" but not in "Wi Finder - Profile".
        /// A word of the query is matched as one contiguous run, separators and all,
        /// so this can only approve text the candidate actually contains.
        func startsWords(in candidate: String) -> Bool {
            if isEmpty { return true }
            if ascii != nil {
                let bytes = Array(candidate.utf8)
                if bytes.allSatisfy({ $0 < 0x80 }) {
                    return Self.startsWords(asciiWords, bytes.map(Self.lowercased), isBoundary: Self.isByteBoundary)
                }
            }
            let folded = Array(candidate.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current))
            return Self.startsWords(characterWords, folded, isBoundary: Self.isCharacterBoundary)
        }

        private static func isByteBoundary(_ byte: UInt8) -> Bool {
            byte == 32 || byte == 47 || byte == 46 || byte == 95 || byte == 45
        }

        private static func isCharacterBoundary(_ character: Character) -> Bool {
            " /._-".contains(character)
        }

        private static func rank<Element: Equatable>(_ needle: [Element], _ words: [[Element]], _ haystack: [Element],
                                                      bonus: () -> Int, isBoundary: (Element) -> Bool) -> Int? {
            guard let base = match(needle, haystack, isBoundary: isBoundary) else { return nil }
            let discount = bonus()
            guard discount != 0, startsWords(words, haystack, isBoundary: isBoundary) else { return base }
            return base - discount
        }

        /// Greedy is exact here: taking the earliest place each word can start ends it
        /// earliest too, which never leaves less room for the words after it.
        private static func startsWords<Element: Equatable>(_ words: [[Element]], _ haystack: [Element],
                                                             isBoundary: (Element) -> Bool) -> Bool {
            var from = 0
            for word in words {
                guard let start = (from..<max(from, haystack.count)).first(where: { index in
                    (index == 0 || isBoundary(haystack[index - 1])) && haystack[index...].starts(with: word)
                }) else { return false }
                from = start + word.count
            }
            return true
        }

        private static func lowercased(_ byte: UInt8) -> UInt8 {
            (byte >= 65 && byte <= 90) ? byte + 32 : byte
        }

        /// One scoring rule, generic over the element so the byte and character paths
        /// cannot drift apart. `boundaries` are the characters a match just after
        /// scores a bonus for starting a word.
        private static func match<Element: Equatable>(_ needle: [Element], _ haystack: [Element],
                                                       isBoundary: (Element) -> Bool) -> Int? {
            var position = 0
            var score = 0
            var previous = -2
            for element in needle {
                guard let index = haystack[position...].firstIndex(of: element) else { return nil }
                score += index == previous + 1 ? 1 : 8 + index - position
                if index == 0 || isBoundary(haystack[max(0, index - 1)]) { score -= 5 }
                previous = index
                position = index + 1
            }
            return max(0, score + haystack.count / 12)
        }
    }

    /// Convenience for a one-off comparison. Anything matching a query against more
    /// than one candidate should build a `Query` once and reuse it.
    static func score(_ query: String, in candidate: String) -> Int? {
        Query(query).score(in: candidate)
    }
}

extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
