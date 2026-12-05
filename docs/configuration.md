# Configuration reference

This is the complete reference for what `~/.config/kitsune/config.lua` and
`~/.config/kitsune/theme.lua` can express. For install/build instructions and the
`kitsunectl` command list, see the [README](../README.md).

Both files reload automatically on save. `config.lua` runs with full execution
privileges and rebuilds the entire menu tree; `theme.lua` runs in a separate,
more restricted Lua state and can only change how the panel looks — it can never
add, remove, or otherwise touch menu items.

- [File locations and `package.path`](#file-locations-and-packagepath)
- [Menu items](#menu-items)
- [Actions and `{query}`](#actions-and-query)
- [Providers](#providers)
- [Row actions](#row-actions)
- [Settings](#settings)
- [Theme](#theme)
- [Worked example: a plugin from scratch](#worked-example-a-plugin-from-scratch)

## File locations and `package.path`

| File | Purpose |
|---|---|
| `~/.config/kitsune/config.lua` | Menu tree, actions, providers, settings |
| `~/.config/kitsune/theme.lua` | Colors, spacing, typography |
| `~/.config/kitsune/plugins/*.lua` | Anything you `require "plugins.<name>"` |
| `~/.config/kitsune/lua/*.lua` | Anything you `require "<name>"` |
| `~/.config/kitsune/themes/*.{toml,yaml,yml,conf,theme}` | Local colour scheme files for `palette = "<name>"` |

`config.lua`'s Lua state points `package.path` at:

```
~/.config/kitsune/?.lua
~/.config/kitsune/?/init.lua
~/.config/kitsune/plugins/?.lua
~/.config/kitsune/plugins/?/init.lua
~/.config/kitsune/lua/?.lua
~/.config/kitsune/lua/?/init.lua
```

so a config splits up exactly the way a Neovim config does — `require
"plugins.git"` resolves `~/.config/kitsune/plugins/git.lua`, `require "foo"` resolves
`~/.config/kitsune/lua/foo.lua` or `~/.config/kitsune/foo.lua`. `package.cpath` is
emptied in every state: no C extension modules, ever — a launcher config has no
business `dlopen`-ing.

A global `kitsune` table is available everywhere:

| Field | Value |
|---|---|
| `kitsune.config_dir` | `~/.config/kitsune` |
| `kitsune.plugin_dir` | `~/.config/kitsune/plugins` |
| `kitsune.home` | The user's home directory |
| `kitsune.can_execute` | `true` in the config state, `false` inside a provider call |

If `~/.config/kitsune/config.lua` doesn't exist, Kitsune falls back to a small
built-in menu (Apps / System / Tools) rather than failing to launch.

## Menu items

`config.lua` returns a table with an `items` array. Each item is a table:

```lua
return {
  items = {
    { id = "dev", label = "Development", symbol = "hammer", aliases = { "code" } },
    {
      id = "dev.server",
      label = "Run local server",
      detail = "Opens in Terminal",
      shell = "cd ~/code/my-app && npm run dev",
    },
  },
}
```

| Field | Meaning |
|---|---|
| `id` | Unique row id. **Dotted ids infer their parent**: `dev.server` implicitly parents under `dev`, `dev.servers.web` under `dev.servers`. The one item with `id = "root"` is always the top level regardless of what `parent` says. |
| `parent` | Overrides the inferred parent. Ids without a dot default to `root` unless this is set. |
| `label` | Row text. |
| `title` | Header text shown while this item's submenu is open. Defaults to `label`. |
| `detail` | Subtitle. Visibility is controlled by `theme.lua`'s `detail_mode`. While the user is searching, an item found via drilldown has its `detail` replaced by a breadcrumb (e.g. `Development > Servers`) instead. |
| `symbol` | An SF Symbol name. |
| `icon` | Path to an image file (`~` allowed). **Wins over `symbol`** when both are set — the symbol glyph is simply not drawn. |
| `aliases` | Extra route strings for `kitsunectl show <alias>` / `kitsunectl invoke <alias>`. Also folded into fuzzy search alongside the label, detail, and the id's last dotted segment (`install.editor.zed` is found by typing `zed`). |
| `provider` | Name of a function in the top-level `providers` table that supplies this item's *children* at query time. See [Providers](#providers). |
| `command` | A shell command whose stdout becomes this item's rows while its submenu is open. See [Command rows](#command-rows). |
| `on_select` | What activating one of those command rows does: `{ shell = ... }`, `{ applescript = ... }`, `{ open = ... }` or `{ url = ... }`, with `{value}` standing in for the row's own value. |
| `shell` / `applescript` / `open` / `url` | What the row does. See below. |
| `action` | A Lua function `function(query) ... end`, run in the full config state (with `terminal`/`run`/`osascript` available). See below. |

An item with **no** action field and no `provider` is a category (a submenu with
static children only). An item with any of `shell`, `applescript`, `open`, `url`,
or `action` becomes an actionable row.

If more than one action field is set on the same item, only one runs, in this
priority order: `action` (the Lua function) first, then `shell`, then
`applescript`, then `open`, then `url`.

If no item in `items` has `id = "root"`, Kitsune inserts a default one for you so
there's always a top level to open.

## Actions and `{query}`

- **`shell = "..."`** — opens a terminal and runs the command there. Which
  terminal is [`terminal = ...`](#terminal); Terminal.app is the default. The command is
  Base64-transported into an `eval "$(printf %s ... | base64 -D)"` inside an
  AppleScript `do script`, which is what keeps quotes, newlines, pipes and
  redirects intact, and what lets an interactive `read -r '?Prompt: ' var` work
  (the decoded script lands on the Terminal window's own tty-backed shell, not on
  a pipe).
- **`applescript = "..."`** — run through `/usr/bin/osascript`.
- **`open = "..."`** — a bundle path launched through `NSWorkspace`. `~` is
  expanded.
- **`url = "..."`** — opened through the system's default handler for that
  scheme.
- **`action = function(query) ... end`** — called directly with the query the
  user typed. It has the same globals as the rest of `config.lua`, including
  `terminal(command)` (alias `run(command)`) and `osascript(source)`:

  ```lua
  {
    id = "dev.notify",
    label = "Notify",
    action = function(query)
      osascript('display notification "' .. (query ~= "" and query or "hi") .. '" with title "Kitsune"')
    end,
  }
  ```

  Lua has no `io`, and `os.execute` is removed in every Lua state Kitsune creates —
  `terminal`, `run` and `osascript` are the only way to run something external,
  and each call is logged by the host.

Any of `shell`, `applescript`, `open` or `url` may contain the literal token
`{query}`, which is substituted with what the user typed, **escaped for its
destination**:

| Destination | Escaping |
|---|---|
| `shell` | Single-quoted, with embedded `'` escaped as `'\''` |
| `applescript` | Backslashes and `"` are backslash-escaped |
| `url` | Percent-encoded (alphanumerics left bare) |
| `open` | Substituted verbatim, unescaped — `open` targets a file path, not something `{query}` is meant to build |

```lua
{ id = "install.query", label = "Install What I Typed", shell = "brew install {query}" }
```

### `{query}` only works reliably on provider rows

**A static item with `{query}` in it is filtered by the exact text meant to fill
`{query}`.** Rows go through the fuzzy matcher against their label/detail/id
before `{query}` is ever substituted, so typing `ripgrep` into "Install What I
Typed" scores no match against that label and the row disappears from the list
before it can be activated.

Use a [provider](#providers) for anything that should act on what the user
typed — provider rows are appended to the list *after* the static rows are
filtered, so they always survive. `{query}` inside a *provider* row's
`shell`/`applescript`/`open`/`url` is substituted exactly as described above.
`Config/plugins/brew.lua` is the shipped example of this pattern.

## Providers

A `provider = "name"` on a menu item makes that item's children dynamic: the
named function in the top-level `providers` table is called with the current
query every time that submenu is the open one, and its return value supplies
the rows.

```lua
providers = {
  websearch = function(query)
    if query == "" then return {} end
    return {
      { label = "Google " .. query, symbol = "globe", value = "google",
        url = "https://www.google.com/search?q={query}" },
    }
  end,
}
```

A provider **is not called with any execution helpers**. It runs in a throwaway,
short-lived Lua state that has no `io`, no `os.execute`, and none of `terminal`,
`run`, or `osascript` — those globals only exist in the main config state. A
provider must *describe* what a row should do (via `shell`/`applescript`/`open`/
`url` fields on the rows it returns) and let the host run it once the user picks
one; it cannot execute anything itself.

Two more constraints follow directly from how a provider actually runs:

- **Providers are serialized and reloaded on every call.** Kitsune `lua_dump`s the
  provider function out of the config state and reloads that bytecode into a
  fresh sandboxed state per query. That means **a provider function must be
  self-contained — no upvalues beyond `_ENV`.** A `local` declared outside the
  provider function and referenced inside it will come back `nil` when the
  function runs standalone. If you need a helper function, define it *inside*
  the provider closure (see `Config/plugins/smart.lua`'s `asquote`/`copyRow`, or
  `Config/plugins/projects.lua`'s trick of compiling a per-project path in as a
  string literal via `load(string.format(...))` rather than closing over a
  local).
- **Each call has a 0.15 second budget** (plus a shared 1,000,000 Lua
  instruction ceiling that applies to every script Kitsune runs). A provider has
  to be fast and pure — no network calls, no sleeping, no expensive scans.

### Provider row fields

A row returned by a provider is a plain table, not a `MenuNode` — it has no
backing item, so its shape is narrower than a static item's:

| Field | Meaning |
|---|---|
| `label` | Required. A row without a non-empty `label` is skipped. |
| `detail` | Subtitle. |
| `symbol` | SF Symbol name. |
| `icon` | Path to an image file, wins over `symbol`. |
| `value` | Used to build the row's id (`<menu-id>.<slugified value>`); defaults to a slug of `label` if omitted. |
| `shell` / `applescript` / `open` / `url` | Same as static items, evaluated in that priority order if more than one is present. `{query}` substitution and per-destination escaping both apply. |

A provider row has **no `action` function field** — providers describe actions
as data, they don't hand back closures. A row with none of `shell`,
`applescript`, `open`, or `url` set is purely informational (not activatable).

## Command rows

`provider` supplies rows from Lua; `command` supplies them from a subprocess. A
provider is re-loaded into a throwaway sandbox on every keystroke with no
execution globals, so it is a pure function of the query — anything that has to
*look at the machine* (`brew search`, `mdfind`, `aerospace list-windows`) has to
be a command instead.

```lua
item("wm.switch", "Switch Window", {
  command = "aerospace list-windows --all --format '%{window-id}\t%{app-name}'"
            .. " | awk -F'\t' '{ printf \"%s\\t%s\\n\", $2, $1 }'",
  on_select = { applescript = 'do shell script "aerospace focus --window-id " & quoted form of "{value}"' },
})
```

Like a provider, a command belongs to the submenu that **declares** it and runs
while that submenu is open, and its rows are appended *after* the fuzzy filter —
so nothing narrows them for you and the command has to filter on `{query}`
itself.

### Output format

One row per line. A line starting with `{` is JSON; anything else is tab
separated `label`, `detail`.

| JSON key | Meaning |
|---|---|
| `label` | Required. A line without a non-empty label is skipped. |
| `detail` | Subtitle. |
| `symbol` | SF Symbol name. |
| `value` | What `{value}` in `on_select` is replaced with, and what names the row's id. Defaults to the label. |
| `notice` | `true` marks the row informational: it ignores `on_select` and cannot be activated. Use it for "nothing found" and error lines. |

### Output is text, never behaviour

A command's output supplies those five keys and nothing else. It cannot name a
command of its own, because the lines are frequently not written by you — a
window title is set by whatever page a browser has open — and a row that could
carry its own action would make that title into code.

The authority to run something stays on the node, in `on_select`, which is
written once in your config. `{value}` is the only hole the output fills, and it
is escaped per destination exactly as `{query}` is: single-quoted for `shell`,
backslash-escaped for `applescript`, percent-encoded for `url`. A window id
arrives quoted, so a `;` or a `|` inside it stops meaning anything.

The one case that needs care is an `applescript` that itself runs a shell
command. `do shell script "..."` is a *shell* string inside an *AppleScript*
string, and Kitsune only escapes the layer it can see — the AppleScript one. Use
AppleScript's own `quoted form of` for the inner layer, as the example above
does; `Config/plugins/aerospace.lua` does the same thing for all four of its
menus.

## Row actions

Tab — or ⌘↩ — on the selected row opens what else can be done with it. Escape
returns to the list **with your query intact**.

| Row | Actions |
|---|---|
| An app | Reveal in Finder, Copy Path, Open With…, Copy Label |
| `shell = "..."` | Copy as Shell Command, Copy Label |
| `url = "..."` | Copy URL, Copy Label |
| `open = "..."` | Reveal in Finder, Copy Path, Open With…, Copy Label |
| `applescript = "..."` | Copy AppleScript, Copy Label |
| A command row | Whatever its item's `on_select` is, with `{value}` already filled in |
| Anything else | Copy Label |

Copy as Shell Command copies the command that would actually run, with `{query}`
already substituted and escaped — not the template.

The actions menu is an ordinary menu: it fuzzy-filters as you type, carries the
same back row, and works under vim mode. Open With… nests one level deeper, and
Escape unwinds one level at a time.

There is nothing to configure here yet. Lua-contributed entries are not
implemented; the built-in set ships first.

## Settings

These are top-level keys in the table `config.lua` returns (except `palette`,
which lives in `theme.lua` — see [Theme](#theme)).

### `hotkeys`

```lua
hotkeys = {
  { key = "space", mods = { "option" } },                       -- toggle the root menu
  { key = "t", mods = { "option" }, route = "tools" },          -- open a submenu directly
  { key = "l", mods = { "option" }, invoke = "system.lock" },   -- run a node, no panel
},
```

Every global chord Kitsune binds. Each entry does one of three things:

| Entry | Effect |
|---|---|
| neither `route` nor `invoke` | Toggles the panel at the root menu — the default, and what a single `hotkey` has always done |
| `route = "id"` | Toggles the panel already inside that submenu. Resolves like `kitsunectl show`: exact id first, then aliases |
| `invoke = "id"` | Fires that node's action **without ever showing the panel**, through the same path as `kitsunectl invoke` |

`invoke` wins if an entry sets both. A node that is a category, or an id that
matches nothing, can't be invoked — Kitsune logs it and shows a notice.

Registration is per slot, so **a chord Kitsune cannot bind costs only its own
line**: every other entry stays bound, and the failed slot keeps whatever it had
before. A chord can fail either because `key` isn't a name Kitsune knows, or
because another application already holds it system-wide; the notice names the
chords that failed and nothing else. An empty `hotkeys = {}` leaves the default
binding in place rather than leaving you with no way to open the launcher.

### `hotkey`

```lua
hotkey = { key = "space", mods = { "option" } },
```

The original single-chord form, kept working as a one-entry alias for `hotkeys`
so configs written before the list existed are unaffected. It takes the same
fields, `route` and `invoke` included. If both keys are present, `hotkeys` wins
and this is ignored.

Defaults to Option-Space. `key` accepts
a single letter or digit, or one of: `space`, `return`/`enter`, `tab`,
`escape`/`esc`, `delete`/`backspace`, `left`, `right`, `up`, `down`, `home`,
`end`, `pageup`, `pagedown`, `grave`/`backtick`, `period`, `comma`, `slash`,
`semicolon`, `f1`–`f12`. `mods` accepts any of `option`/`opt`/`alt`,
`command`/`cmd`/`super`, `control`/`ctrl`, `shift`. An unrecognized `key` name
is rejected and the previous binding is kept, so a typo can't leave the
launcher with no way to open.

### `vim`

```lua
vim = false,   -- default
```

Off by default. `vim = true` makes the panel modal, opening in NORMAL mode:

| Key | NORMAL | INSERT |
|---|---|---|
| `j` / `k` | move down / up | types |
| `/` | clear the query, switch to INSERT | types |
| `i` | switch to INSERT, keep the query | types |
| `a` | switch to INSERT at the end of the query | types |
| `s` | clear the query, switch to INSERT | types |
| `Escape` | clear query → back → hide, in that order | switch to NORMAL |
| `Enter` | activate | activate |

Unmapped letters are swallowed in NORMAL rather than typed into the field.
Anything held with Command or Control passes through untouched.

### `back`

```lua
back = { enabled = true, label = "Back", symbol = "chevron.left", detail = "", position = "top" },
-- or: back = false
```

Configures the synthetic row that leaves a submenu. `back = false` removes it
entirely. `position` is `"top"` or `"bottom"`; anything else is treated as
`"top"`. The back row never appears at the root menu, and it's skipped when
Kitsune picks which row starts selected on a fresh submenu (so pressing Return
immediately after opening a submenu never walks straight back out).

### `shortcuts`

```lua
shortcuts = {
  enabled = true,
  hints = true,                                          -- draw the chord on the right of each row
  mods = { "command" },
  keys = { "1", "2", "3", "4", "5", "6", "7", "8", "9", "0" },
},
-- or: shortcuts = false
```

Positional shortcuts: the *n*th key in `keys` activates the *n*th row currently
on screen (the back row is excluded from the count, so `⌘1` always lands on the
first real item). `mods` takes the same modifier vocabulary as `hotkey.mods`.
`shortcuts = false` disables the feature; `hints = false` keeps the shortcuts
working but stops drawing them.

### `apps`

```lua
apps = {
  paths = {},   -- extra roots to scan, e.g. { "~/dev", "~/Downloads" }
  depth = 3,    -- path components below a root to walk
},
```

`/Applications`, `/System/Applications` and `~/Applications` are always
scanned; `paths` adds more roots on top of them. `depth` bounds how far below
each root the scan descends — keep it small, since a root like `~/dev` can be
enormous. A `.app` bundle is never descended into, so an app's bundled helper
apps never show up as separate entries. Changing either field triggers a
re-scan, and a scan **replaces** the index rather than merging into it, so
removing a path (or deleting an app) removes it from the list on the next
reload.

### `files`

```lua
files = { enabled = true, show_hidden = false, limit = 40 },   -- defaults
```

A query starting with `/` or `~` at the **top level** stops being a menu search
and becomes a directory listing. `~/dev/pro` enumerates `~/dev` and filters it by
`pro`; the prompt shows the directory you are in, directories come first, and
each row carries the file's Finder icon.

- **Return on a directory** extends the query by that component and keeps
  browsing, so `~/dev/` → `~/dev/projects/` → … walks down the tree. What you
  typed is extended, not replaced, so a `~/`-rooted query stays `~/`-rooted.
- **Return on a file** opens it with `NSWorkspace`. A `.app` opens rather than
  being browsed into, the same way the app scan refuses to descend into a bundle.
- **Tab** opens the usual row actions — Reveal in Finder, Copy Path, Open With —
  for files *and* directories.

Dotfiles are hidden unless `show_hidden = true`, or unless the fragment you are
typing starts with a `.`, which is the only reason anyone types one. `limit` caps
how many entries a listing shows: a home directory is fine, `/usr/bin` is a
thousand rows nobody is going to read.

Only the top level does this. Inside a submenu a leading slash is just text to
match, and `files = false` switches the whole thing off.

The listing is read off the main thread under the same generation guard providers
use, so a slow directory — a network mount, a folder with thousands of entries —
cannot block a keystroke, and a listing you have already typed past is dropped
rather than drawn. It is *not* reported by `kitsunectl list`, for the same reason
provider rows are not: that is a synchronous snapshot of the static list.

### `clipboard`

```lua
clipboard = { enabled = false, limit = 100, poll_interval = 1, persist = false },   -- defaults
```

Adds a built-in **`clipboard`** menu (also reachable as `clip` or `history`, and
via `kitsunectl show clipboard`) listing the last `limit` strings you copied,
newest first and fuzzy-searchable. Return copies an entry back to the pasteboard
and dismisses.

`NSPasteboard` has no change notification, so `poll_interval` is how often — in
seconds, floored at `0.1` — Kitsune looks at it. This is also why the feature has
to be native and cannot be a Lua provider: a provider only runs while its menu is
open, and is re-loaded into a fresh state on every keystroke, so it can neither
watch nor remember anything.

**It is off by default, and while it is off nothing is recorded at all.**
Switching it off also drops whatever was already captured and deletes any file.

Two things are never captured:

- copies marked `org.nspasteboard.ConcealedType`, `TransientType` or
  `AutoGeneratedType` — the convention password managers and clipboard tools use
  to say "this is not for a history";
- whatever is already on the pasteboard when the feature is switched on, which
  was copied before you asked for any of this.

`persist = true` writes the history to `~/Library/Application
Support/Kitsune/clipboard.json`. It is opt-in separately from `enabled`, and
setting it back to `false` deletes the file rather than leaving what was already
written on disk.

### `terminal`

```lua
terminal = "Terminal",   -- default
terminal = "Ghostty",    -- or "iTerm", "Rex", "kitty", "WezTerm", "Alacritty", ...
terminal = { app = "Rio", args = { "-e", "{shell}", "-ic", "{command}" }, shell = "/bin/zsh" },
```

Which terminal a `shell = "..."` item — and the `terminal(cmd)` / `run(cmd)` Lua
globals — opens in. There are two ways in, and Kitsune picks by app name:

- **Terminal, iTerm and Rex are scripted.** The command is typed into a window
  that is already running your interactive shell (`do script` for Terminal,
  `write text` for iTerm, `run command` for Rex), which is what keeps an
  interactive `read -r '?Prompt: ' var` working. It travels Base64-encoded
  inside the AppleScript, so quotes, newlines, pipes and redirects survive
  intact. Rex works a little differently — see [Rex](#rex) below.
- **Everything else is spawned** with `open -na <app> --args …`, where argv is
  passed exactly and the command needs no quoting at all. Kitsune knows the flags
  for the common terminals; the majority take `-e <shell> -ic <command>`, which is
  also what an app it has never heard of gets.

`args` spells that argv out for a terminal whose flags differ. `{shell}` and
`{command}` are substituted, each into a single argument. Setting `args` also
*forces* the spawned path, so it is the way to bypass AppleScript for an app that
would otherwise be scripted (not for Rex — see [Rex](#rex)).

`shell` is the shell the spawned path runs the command in; empty — the default —
resolves to your `$SHELL`, falling back to `/bin/zsh`. The `-i` in the default
argv is load-bearing for the same reason the scripted path uses `eval`: a
non-interactive shell prints no prompts, so a `read` would sit there silently.

Unrelated to `commands = { shell = ... }`, which is the shell that runs
`command = "..."` rows for their output and never opens a window.

#### Rex

```lua
terminal = "Rex",
```

Each command normally opens a new Rex window with a new session of its own,
holding just the command's tab. When the command finishes, that tab exits.

**Set Rex → Settings → Interface → Closing tabs → Closing last tab to "Close
session".** Rex's default, "Keep session", leaves the session open with no tabs
once the command finishes, showing an "Empty session" screen. With "Close
session", the session ends with its last tab.

Known limitations, all from what Rex lets another app do:

- **The window is left open.** When the session ends, Rex points its window at
  another session rather than closing it, so close it yourself (⇧⌘W). Kitsune
  never closes a Rex window: Rex can only close whichever window was used last,
  not a named one, and after a long command that may well be one of yours.
- **Output does not stay on screen.** The tab ends with the command, so read the
  output before it finishes, or end the `shell` row with something that waits,
  such as `; read -k '?Done. Press a key.'`.
- **The new session's own shell tab is closed by the command's tab**, through
  the `rex` CLI Rex provides inside its terminals, and only ever within that
  tab's own session, and only when that is the single other tab there.
- **Sometimes not a window of its own.** If Rex would open the new window on a
  remote host, if its session never appears, or if you open a Rex session
  yourself at the same moment a command launches, the command runs instead in a
  new session on this Mac that Rex hands back directly — never remotely, and
  never in a session of yours — which may not get a window of its own.
- **`args` does nothing for Rex** — Rex.app ignores its launch arguments, so
  with `args` set it opens without running anything.

### `login_item`

```lua
login_item = false,   -- default
```

Registers Kitsune to launch at login via `SMAppService`. Off by default —
registering something with launchd isn't something to opt a user into silently.
Only takes effect when applied *value changes*, so toggling it from the menu
bar survives an unrelated `config.lua` save; editing this key back is still
what wins. Only works from the built `.app` bundle (`scripts/build-app.sh`) — a
bare `swift build` binary has no `Info.plist` for launchd to register against.

### `menu_bar`

```lua
menu_bar = { enabled = true, symbol = "circle.dashed", title = "" },   -- defaults
menu_bar = false,                                                     -- remove it
```

The `NSStatusItem` and its Open Config Folder / Reload Config / Open at Login /
Quit menu. Applied on reload like every other setting, so switching it off and
back on needs no restart.

`symbol` is any SF Symbol name, drawn as a template image so it tracks the menu
bar's light/dark appearance. An unknown name leaves the button's current icon in
place rather than blanking it — the same rule `hotkey` follows for an unknown key.
`title` draws text beside the symbol; empty is the icon-only default.

**Config errors show up here.** While a load is failing the status item turns red and
gains a **Show Last Error** entry; the panel also keeps a one-line summary on its
banner for as long as the problem lasts, so opening the launcher at all is enough to
find out that a save did not take. All of it clears on the next load that succeeds,
and the last good config keeps running in the meantime.

The message is reframed rather than dumped: paths are relative to the config
directory, every line Lua named is quoted from the file, and a parse error says out
loud that the line it names is where Lua *gave up* — a missing comma is usually the
line above.

```
config.lua:127: '}' expected (to close '{' at line 115) near 'items'

  115 │ return {
  127 │ items = items,

Lua names the line where it gave up, not the line to fix — a missing comma, `}` or
`end` is usually just above it.
```

**A plugin your config catches is reported too.** The sample config loads plugins with
`pcall(require, "plugins." .. name)` so one broken plugin does not take the whole menu
down. That used to swallow the error completely: the config loaded, nothing was said,
and the plugin's rows were simply missing. Kitsune now records what `require` failed
on before handing the error back to your `pcall`, so a syntax error in
`plugins/themes.lua` is reported like any other — while the rest of the menu keeps
working.

`kitsunectl reload` reports the same thing: it waits for the load to finish and exits
non-zero with the Lua error, so a config edit can be checked in a script.

```sh
kitsunectl reload || echo "config.lua is broken"
```

**Removing it costs you something.** Kitsune is `LSUIElement`: no Dock icon, and no
main menu. The status item is the only UI outside the panel, so with
`enabled = false` the only remaining ways to reload the config or quit are:

```sh
kitsunectl reload
kitsunectl hide
killall KitsuneLauncher
```

Kitsune raises a one-time alert saying exactly that the first time the item is
switched off, and never mentions it again.

### `palette`

Set in **`theme.lua`**, not `config.lua` — see [Theme](#theme) below.

## Theme

`theme.lua` returns a table of styling tokens. Layout itself is entirely
native (AppKit), so this token set really is the whole appearance surface —
there is no other place in Kitsune a color, spacing value, or font size can come
from.

### Per-screen overrides

Add a `screens` table to replace any theme tokens on a particular display. Each
entry inherits the global theme, so unspecified values keep their existing
defaults. An entry can also select its own `palette`; explicit values in that
entry are applied after the palette.

```lua
screens = {
  main = { palette = "rose-pine", width = 420 },
  ["123456789"] = { palette = "catppuccin", position = "top", offset_y = -20 },
  ["Studio Display"] = { spacing_scale = 1.15 },
}
```

The preferred key is the display's stable numeric `NSScreenNumber` (shown by
`system_profiler SPDisplaysDataType`). `main` and the localized display name are
also accepted. Numeric IDs keep the override attached when displays are reordered;
if a display is disconnected, its entry is simply unused and the global theme
continues to apply elsewhere.

### Colour

```lua
palette = "auto",   -- "auto" | a scheme name | "~/path/to/scheme.yaml"

-- bg = "17191f"
-- surface = "22252d"
-- fg = "d8dee9"
-- fg_muted = "7f8490"
-- accent = "7aa2f7"
-- border = "3b3f4a"
-- selection_bg = "d8dee9"   -- defaults to fg
-- selection_fg = "7aa2f7"   -- defaults to accent
```

`palette` imports an external colour scheme and seeds `bg`, `surface`, `fg`,
`fg_muted`, `accent`, `border` and `selection_bg`. Any of those keys set
explicitly below it in the same file still wins — `theme.lua` applies the
palette first, then your explicit overrides on top, which is why the shipped
`Config/theme.lua` keeps its overrides commented out (uncommenting all of them
would make `palette` inert).

- `palette = "auto"` follows `~/.config/theme` (the same pointer file tools
  like `set-theme` write), so switching the system theme retints Kitsune too.
  Kitsune watches that file and reloads automatically when it changes.
- `palette = "kanagawa"` — a bare name, searched in this order:
  ```
  ~/.config/kitsune/themes/<name>.{toml,yaml,yml,conf,theme}
  every palette_paths entry, in the order listed
  ~/.config/kitsune/colour_schemes/<name>.{toml,yaml,yml,conf,theme}
  ```
  **Nothing outside those is searched.** Your config directory is the whole lookup, so
  the file you edit is the file that is read; `~/.config/kitsune/themes/<name>` comes
  first and shadows a shipped scheme of the same name without touching it. A two-word
  name is tried hyphenated and underscored in each location before moving to the next.
- `palette = "~/schemes/dracula.yaml"` — an explicit path.
- `palette_paths` adds directories to the middle of that list — this is how a collection
  another tool ships is reached:
  ```lua
  palette_paths = {
    "~/omarchy/themes/{name}/colors.toml",   -- a template: exactly this path
    "~/.config/kitty/themes",                -- a directory: tried with each extension
  },
  ```
  An entry is a directory, tried with every extension above, or a template containing
  `{name}` for a collection that shapes the path some other way (Omarchy makes the theme
  a *directory*, which a directory entry cannot reach).

Supported formats — all flat `key → hex`, read by one tokenizer:

| Format | Looks like | Keys used |
|---|---|---|
| Base16 / Base24 YAML | `base00: "1e1e2e"` | `base00`–`base0F` |
| Omarchy `colors.toml` | `accent = "#89b4fa"` | `background`, `foreground`, `accent`, `selection`, `muted`, … |
| kitty `.conf` | `background  #1e1e2e` | `background`, `foreground`, `selection_background`, `color0`–`color15` |
| ghostty | `palette = 4=#7aa2f7` | same as kitty, plus indexed `palette` entries |
| btop `.theme` | `theme[main_bg]="#1e1e2e"` | `main_bg`, `main_fg`, `hi_fg`, `selected_bg`, `inactive_fg` |

A scheme file may also set `border` directly. No dialect names that role — it is
otherwise derived from whatever each one calls its lighter background — so a
`border = "#5fcfc9"` line in the scheme is the only way to pin it without moving the
colour in `theme.lua`. Every shipped scheme carries one: the colour `set-theme` gives
JankyBorders for that theme, so the panel's edge matches the window borders around it.

Hex is read the same way everywhere — in palette scheme files and in the
explicit `theme.lua` overrides alike: `#rrggbb`, `rrggbb`, `#rgb`, or
`0xaarrggbb` (the alpha byte is dropped, since the theme composes its own).
A value you copy out of a palette file therefore means the same thing when you
paste it into `theme.lua`. A colour that can't be parsed leaves the
palette-seeded value in place rather than overriding it.

### Full token reference

| Key | Default | Notes |
|---|---|---|
| `bg` | `17191f` | Panel background |
| `surface` | `22252d` | |
| `fg` | `d8dee9` | Primary text |
| `fg_muted` | `7f8490` | |
| `accent` | `7aa2f7` | |
| `border` | `3b3f4a` | |
| `selection_bg` | (= `fg`) | |
| `selection_fg` | (= `accent`) | |
| `bg_alpha` | `0.82` | 0–1 |
| `border_alpha` | `1.0` | 0–1 |
| `selection_alpha` | `0.10` | 0–1; the selected row is a soft wash, not a solid slab |
| `detail_alpha` | `0.55` | 0–1 |
| `chevron_alpha` | `0.36` | 0–1 |
| `divider_alpha` | `0.20` | 0–1 |
| `blur` | `0.82` | 0–1; `>0.66` uses `.hudWindow` material, `>0.33` `.menu`, else opaque |
| `radius` | `12` | Panel corner radius |
| `row_radius` | `8` | |
| `width` | `380` | Minimum `220` |
| `max_height` | `0.6` | Fraction (0–1) of the screen height the panel may grow to before scrolling |
| `border_width` | `1` | |
| `position` | `"center"` | Anchor: `center`, `top`, `mouse` (hangs below the pointer), `active-window` (centres on the focused window, falling back to `mouse`) |
| `screen` | `"mouse"` | Display: `mouse`, `main` (the menu-bar display), `active` (the one holding the focused window, falling back to `mouse`) |
| `offset_x` | `0` | Nudge from the anchor, in screen coordinates |
| `offset_y` | `28` | Nudge from the anchor; positive is **up**, so the default raises the `center` anchor. Both offsets are clamped to the visible frame, so no value here can push the card off-screen |
| `spacing_scale` | `1.0` | Multiplies every spacing token below |
| `panel_padding` | `12` | Inset on every edge, unless overridden per-edge |
| `padding_top` | (= `panel_padding`) | |
| `padding_bottom` | (= `panel_padding`) | |
| `padding_sides` | (= `panel_padding`) | |
| `row_gap` | `2` | |
| `row_padding_x` | `10` | |
| `icon_slot` | `34` | |
| `icon_gap` | `8` | |
| `label_gap` | `1` | |
| `row_height` | `44` | Minimum `20` |
| `row_height_detail` | `56` | Minimum `20`; used when a row's detail line is visible |
| `divider_height` | `15` | Height of the drilldown-marker divider strip |
| `header_gap` | `8` | |
| `selection_inset` | `0` | |
| `selection_bar` | `0` | Width of a left accent bar on the selected row |
| `font` | `""` (system font) | A named font family |
| `font_size` | `13` | Minimum `6` — drives the whole type scale, see below |
| `label_weight` | `"medium"` | |
| `detail_weight` | `"regular"` | |
| `detail_mode` | `"search"` | `"search"` \| `"always"` \| `"never"` — when the detail line renders |

Weight names accepted by `label_weight`/`detail_weight`: `ultralight`, `thin`,
`light`, `regular`/`normal`, `medium`, `semibold`, `bold`, `heavy`, `black`.

### Screen tint

`tint` washes the screen behind the panel while it is open. It is off unless set.

```lua
tint = {
  mode = "color",      -- "color" | "monochrome"
  color = "bg",        -- color mode only: a role (bg, surface, fg, fg_muted, accent, border) or a hex value
  alpha = 0.15,        -- default 0.15 for color, 0.35 for monochrome
  blur = 0,            -- 0–1, a blur of whatever is behind the panel; 0 draws none
  screens = "panel",   -- "panel" (the display the panel is on) | "all"
  fade = 0.12,         -- seconds; 0 appears instantly
},
-- shorthands: tint = "monochrome", tint = "color", tint = false
```

A table turns the tint on unless it says `enabled = false`. `color` names a
**role**, resolved against each display's own theme, so it follows `palette`
(including `"auto"`) and a display in `screens = { ... }` with its own palette
is tinted in that palette. `monochrome` is a neutral black dim that ignores the
palette — not a greyscale filter, which would need Screen Recording permission.

`blur` blurs other apps' windows without a capture, using a behind-window
material; the material's radius is fixed, so the value is how much of the
blurred screen shows through. With **Reduce transparency** switched on in
System Settings, macOS draws that material as a flat grey instead.

Clicking the tint closes the launcher, and the click does not reach the app
underneath. Under `screens = { ... }`, a display's `tint` is merged onto the
global one, so `{ mode = "monochrome" }` there keeps the global `alpha`, `blur`
and `fade`. Whether to tint at all — and `screens = "all"` — is decided by the
theme of the display the panel opens on; every other display is then washed in
its own theme, and one that sets `tint = false` is left alone.

### Rescaling the panel

`font_size` drives a proportional type scale rather than being one of many
independent sizes — every other text size is `font_size` times a fixed
multiplier: caption `×0.833`, small `×0.917`, body `×1.0`, title `×1.167`,
heading `×1.333`, icon `×1.5`. Raising `font_size` alone rescales all of that
coherently.

`spacing_scale` does the same job for layout: every spacing token above (gaps,
padding, row height, icon slot, …) is multiplied by it. Setting `spacing_scale
= 1.25` with the defaults otherwise untouched makes for a proportionally
roomier panel without hand-tuning each token.

The panel itself is content-sized — it shrinks to fit its rows and only
scrolls once it would exceed `max_height` of the screen.

## Worked example: a plugin from scratch

This walks through adding a small plugin end to end: a `Tools > Generate UUID`
item whose provider drops a fresh UUID on the clipboard.

**1. Create the file.**

```sh
mkdir -p ~/.config/kitsune/plugins
touch ~/.config/kitsune/plugins/uuid.lua
```

**2. Write the plugin.** It returns a table with `items` and `providers`, the
same shape every plugin returns:

```lua
-- ~/.config/kitsune/plugins/uuid.lua

return {
  items = {
    { id = "tools", label = "Tools", symbol = "hammer" },
    {
      id = "tools.uuid",
      label = "Generate UUID",
      symbol = "number",
      provider = "uuid_gen",
      detail = "Press Enter to copy a new one",
    },
  },
  providers = {
    -- Everything the provider needs lives inside the function body: a provider
    -- is dumped to bytecode and reloaded with none of its upvalues, so a
    -- `local function uuidv4` declared outside this closure would come back
    -- nil when the provider actually runs.
    uuid_gen = function(query)
      local function uuidv4()
        local template = "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx"
        return (template:gsub("[xy]", function(c)
          local value = (c == "x") and math.random(0, 15) or math.random(8, 11)
          return string.format("%x", value)
        end))
      end
      local id = uuidv4()
      return {
        {
          label = id,
          detail = "Copied to clipboard",
          symbol = "doc.on.clipboard",
          value = "uuid",
          applescript = 'set the clipboard to "' .. id .. '"',
        },
      }
    end,
  },
}
```

The provider ignores `query` entirely — a UUID doesn't need input — but the
signature has to accept it regardless, since Kitsune always calls a provider
with the current query as its first argument.

**3. Load the plugin from `config.lua`.** Plugins aren't auto-discovered; the
shipped `config.lua` loads the ones named in its `plugins` list, in that order:

```lua
plugins = {
  "smart", "text", "brew", "settings", "find", "currency", "units", "uuid",
},
```

Add `"uuid"` where its rows should sort. `lua/loader.lua` does the `require
"plugins.uuid"` and merges its `items` and `providers`; a plugin that fails to load is
reported (red menu bar icon, Show Last Error) and the rest of the menu still loads.

**4. Save.** Kitsune's file watcher picks up the change within about 80ms and
reloads `config.lua` automatically — no restart needed. Open the panel, type
into Tools, select "Generate UUID," and press Return: the row's `applescript`
action runs and the UUID lands on the clipboard.

From here, the same shape — a category item plus a `provider` function that
returns `{ label, detail, symbol, value, shell|applescript|open|url }` rows —
is how every dynamic list in Kitsune is built, from `plugins/brew.lua`'s
"install what I typed" to `plugins/projects.lua`'s per-project grep.
