# pi-ide.nvim

Use Neovim as the editor for [Pi](https://github.com/ldelossa/pi-ide) or as a drop-in IDE integration for Claude Code.
The plugin runs a local WebSocket server so the agent can see your selection, read diagnostics, list visible buffers and open diffs.
Your agent stays in the terminal.

## What Pi adds to the Claude Code IDE protocol

The same server supports two review flows.
The original `openDiff` request stays open until you accept or reject the diff.
Pi's optional `openReview` returns as soon as the tab opens, so Pi can read and revise your draft while you keep talking.
Both flows use `:w` in the proposal pane to accept and closing the diff to reject.

With pi-ide 0.8.0 or later, Pi presents changes one file at a time.
A successful save wakes Pi to continue with the next file or confirm completion.
To change direction **before saving**, use `:PiReplan` from either pane of a staged diff.
Pi pauses the step and keeps the current draft, including your edits, in the current session.
No file is saved or rolled back by Replan.
If the draft changes while Pi is collecting it, it stays open so you can try again.
Closing a diff normally discards it instead.

With the current [Pi extension](https://github.com/ldelossa/pi-ide), you can also:

- **Jump to a location.** Ask Pi to show you the line behind a test failure.
- **Follow a walkthrough.** Move between stops with `:PiWalk next` and `:PiWalk prev`, or ask Pi to move.
  Questions about the current stop do not advance the tour.
- **Discuss unsaved code.** Pi can read a loaded file buffer without saving it, separately from a pending diff.
- **Use attached language servers.** Pi can find definitions, references and callers, check indexing progress, and propose renames, code actions or formatting.
  Supported single-file edits go through diff review.
  Multi-file edits and file operations are inspection only, and the bridge never executes server commands.

Pi discovers these extensions through `tools/list`.
You do not need to enable Claude Code compatibility to use them.
The compatibility option below lets Claude Code discover the same Neovim instance without changing the original diff protocol.

## Claude Code Compatibility

`pi-ide.nvim` is wire compatible with the `claude-code` IDE integration
protocol. To enable it, set `claude_code_compatibility = true` in your setup
call:

```lua
require("pi-ide").setup({
    claude_code_compatibility = true,
})
```

When enabled, the plugin writes a second lockfile to `~/.claude/ide/<port>.lock` alongside the usual `~/.pi/ide/<port>.lock`.
The server accepts the session token via either the `x-pi-ide-authorization` or `x-claude-code-ide-authorization` header.
This setting controls discovery, not which Pi-specific tools a client uses.

## Opinionated Design

`pi-ide.nvim` is opinionated about where the agent runs. The plugin assumes
`pi` or `claude-code` are running as external processes, outside of Neovim.
The plugin does not embed an agent, does not call out to an LLM directly, and
does not hold any prompt state.

If you are looking for an in-editor AI chat experience, this is not the plugin
you want. Look at `avante.nvim`, `codecompanion.nvim`, or one of the many
in-editor agent plugins instead.

## Setup

Install via your favorite plugin manager.

Using [lazy.nvim](https://github.com/folke/lazy.nvim):
```lua
{
    "ldelossa/pi-ide.nvim",
    config = function()
        require("pi-ide").setup()
    end,
}
```

The default configuration is:
```lua
require("pi-ide").setup({
    auto_start = true,                 -- start the server on plugin load
    claude_code_compatibility = false, -- write claude-code lockfile too
    log_level = "warn",                -- trace, debug, info, warn, error
})
```

## Commands

Three commands, each with subcommands.
Tab completion offers only what fits where you are: subcommands first, then that subcommand's arguments.
While you type, a dim line above the command line describes the command, subcommand or argument under the cursor; set `setup({ command_hints = false })` to turn it off.
Running a command without a subcommand prints its usage.

| Command | Subcommands |
| --- | --- |
| `:Pi` | `start` (server and lockfile), `stop` (close clients, reject open diffs), `status` (port, clients, lockfile) |
| `:PiReview` | `next [unreviewed]`, `prev [unreviewed]`, `overview`, `commit N`, `jump N`, `mark`, `layout NAME\|next`, `nav`, `note`, `more`, `explain`, `help`, `end`, `recover` |
| `:PiWalk` | `next`, `prev`, `jump N`, `peek` (show or hide), `explain`, `more`, `end` |

The verbs mean the same in both modes: `next`/`prev` move (`back` also works), `explain` regenerates the current hint or explanation (retry after a failure, resume after a model change), `more` expands or collapses the latest explanation card in Pi, and `end` ends.

Walkthrough notes:

- `:PiWalk jump 4` goes directly to stop 4, for example when stop 3 is no longer valid.
- In the peek, `Ctrl-o` is `more` and `R` is `explain`; during a tour `Alt-o` works from any window unless you already map it
  (`peek.keys.more`, `peek.keys.source_more` and `peek.keys.explain` in `setup()`; `false` disables).
- While Pi prepares the current stop's explanation, the peek note header shows "preparing explanation · Ns", or why it failed.

No global keys are mapped by default. These `<Plug>` maps run the matching subcommands:
`<Plug>(PiReviewNext)`, `(PiReviewPrev)`, `(PiReviewNextUnreviewed)`, `(PiReviewPrevUnreviewed)`, `(PiReviewMark)`, `(PiReviewOverview)`, `(PiReviewExplain)`, `(PiReviewMore)`, `(PiReviewEnd)`,
`<Plug>(PiWalkNext)`, `(PiWalkPrev)`, `(PiWalkEnd)`, `(PiWalkPeek)`, `(PiWalkExplain)` and `(PiWalkMore)`.

When Pi requests editor notes, a glance-style peek opens over the code window.
The right pane lists every stop in the tour; the left pane shows the current
stop's note. The overlay reserves space below the cursor and pushes the code
down rather than covering it.

The peek uses at most 21 rows or 60% of the source window, including its shortcut footer.
It uses the full editor width in narrow splits.
Inline code, function calls, constants and fields use the current colorscheme.
It uses Glance highlights when present, but does not require glance.nvim.
If space is too limited, the note remains in Pi.

- In the list, `j`/`k` and the arrow keys jump immediately.
  Pi explains the stop you settle on, not each stop you pass.
  When the peek shows the note, Pi does not repeat it in chat.
  Moving away can cancel a stale automatic explanation.
  Revisits show the original note and the cached answer in Pi.
  Use `/ide-answer` in Pi to read the full answer without another model request.
- `<Tab>` and `<S-Tab>` move between stops from either pane.
- `Ctrl-u` and `Ctrl-d` scroll the note from the list.
- `<leader>l` switches panes.
  `<Esc>` in the note returns to the list.
- `Ctrl-w k` moves to the source and `Ctrl-w p` returns to the previous pane.
  Moving the source cursor does not move the stop.
  Scrolling the stop out of view hides the peek without ending the tour.
- `q` hides either pane and retains the tour.
  In the list, `<Esc>`, `<CR>` or `o` returns to the current source location.
- **`Q` now ends the walkthrough**, including its background work and explanation cache.
  To preserve the old behavior, map `finish` to another key and `dismiss` to your preferred key.

The footer uses the actual buffer mappings, including the configured leader.
Override any of these defaults in your existing setup call:

```lua
require("pi-ide").setup({
  peek = {
    keys = {
      down = "j", up = "k", switch = "<leader>l",
      scroll_up = "<C-u>", scroll_down = "<C-d>",
      next = "<Tab>", prev = "<S-Tab>", dismiss = "q", finish = "Q",
    },
  },
})
```

Native list cursor movements (including arrows and counts) still select stops.
Only Pi can initiate a walkthrough.
Once it starts, you can ask Pi to navigate or use `/ide-walk next|prev|jump N|dismiss|peek|status|end`.

When the peek is focused, Pi receives the source location and its unsaved-change flag.
A standalone reveal dismisses the overlay without advancing the tour.
Pi decides when to ask
permission and whether to show the peek; there is no Neovim-side policy to keep
in sync.

## Local commit review

With the development Pi extension, use `/ide-review BASE HEAD` in Pi to review a local linear Git range.
Both processes must use the same clean checkout.
The overview does not switch revisions, but opening a hunk can switch that checkout into detached HEAD, including other tabs and terminals.
End with `Q` or `:PiReview end` to safely restore the original branch or commit.
The review never force-switches, stashes or discards changes.

Review navigation buffers provide these controls:

| Key | Action |
| --- | --- |
| `Enter` | Open a commit's overview (also from a hunk), a file or a hunk |
| `]h` / `[h` | Next / previous hunk |
| `]u` / `[u` | Next / previous unreviewed hunk in the current scope |
| `m` | Toggle reviewed |
| `d` | Details of the commit the row belongs to |
| `L` / `1`–`3` | Cycle / select inline, stacked or split layout |
| `N` | Hide or show the navigator |
| `E` | Hide or reopen the hunk hint |
| `Ctrl-u` / `Ctrl-d` | Scroll the hint |
| `Ctrl-o` | Expand or collapse the latest explanation card in Pi (like Pi's Ctrl+O) |
| `R` | Regenerate the hint or explanation (retry after a failure, resume after a model change) |
| `O` | Overview / return to the current hunk |
| `?` | Show the keys for this pane |
| `Q` | End and restore the checkout |

Commit rows show reviewed progress once started (`2/5`, then `✓`).
Reviewed marks are remembered across sessions for the same repository, commit and hunk contents, so a rewritten commit starts fresh.
They are stored in `stdpath('state')/pi-ide/reviewed.json`.

Keys are configurable.
Each value is a key, a list of keys, or `false` to disable it; `?` always lists the keys in effect.

```lua
require('pi-ide').setup({ review = { keys = {
  next = 'J', back = { 'K', '[h' }, mark = 'x', help = 'g?',
  source = { help = '<LocalLeader>h' },
} } })
```

View actions are `open`, `next`, `back`, `next_unreviewed`, `back_unreviewed`, `mark`, `overview`, `details`, `note`, `nav`, `layout_next`, `layout_inline`, `layout_stacked`, `layout_split`, `pane_left`, `pane_right`, `scroll_down`, `scroll_up`, `help`, `explanation` (the `more` key), `explain`, `quit`, and `copy` (inside the details popup).
Source actions are `note`, `scroll_down`, `scroll_up`, `explanation`, `explain`, `nav`, `layout_next`, `layout_inline`, `layout_stacked`, `layout_split` and `help`.

The review windows keep their contents.
Navigation panes, the hint and popups use `winfixbuf`, so `:edit` or `:bnext` there fails instead of replacing the pane.
In the review source and the parent pane, opening another file (`:edit`, `gd`, `gf`, pickers, `:b`) shows it in one reused exploration tab at the target position, and the review window keeps its own view.
Ending the review closes that tab unless something there is modified; unsaved edits block the end like any other buffer.

Binary, symlink, submodule, mode-only and empty-file changes are listed as `⊘ path · reason` rows and in the overview, but are not navigable.
A commit with only such changes opens its overview.

If Neovim exits during a review, the checkout stays on a review commit.
The next start notices this and suggests `:PiReview recover`, which restores the original branch or commit with the usual safety checks and never discards changes.

The three layouts cycle `inline → stacked → split → inline`.
`1` uses a left sidebar tree beside annotated source; `2` puts the parent above the current version; `3` puts the parent on the left and current version on the right.
Stacked and split have docked commit/file/hunk selectors below the comparison.
Use `N` to hide the inline sidebar for a source-only view without changing the hint.

Review navigators, the overview chooser and the walkthrough stop list are row selectors.
They use full-row `CursorLine` selection without a cell cursor; vertical motion and mouse clicks select rows, skipping non-action headings where applicable.
Existing Enter actions and `h`/`l` drawer pane switching are preserved.
Source, parent diffs, explanation text and command input retain normal cursor behavior, and user cursor settings are restored when leaving menus.

From source, use `:PiReview layout NAME`, `:PiReview nav`, `:PiReview note`, `:PiReview more`, `:PiReview explain` and `:PiReview help`.
In the source, `Alt-e` hides or shows the hint, `Alt-d` / `Alt-u` scroll it, `Alt-r` regenerates it and `Alt-o` expands the explanation in Pi, so the hint never needs focus; showing it never moves focus.
Other buffer-local shortcuts are `<LocalLeader>rl`, `<LocalLeader>rn`, `<LocalLeader>re` and `<LocalLeader>r?`, plus `<LocalLeader>r1` through `r3` for layouts.
Existing mappings are not replaced.
The hint's footer lists the keys that work from the focused window: the source, a review pane, or the hint itself (`q` Hide, `Esc` Back).

The inline tree is dense: numbered commits (`▸ 1`, `▾ 2`), dim guides to the open commit's files and hunks, and hunk states `○` new, `·` seen, `✓` reviewed and `●` current.
**All changes** sits above the commits and coalesces the whole range at the branch tip against the range base, with dim contributing-commit numbers per hunk from local `git blame`.
It has its own numbering and reviewed marks; `next`/`back` do not cross between it and the commits.
The Commits drawer of stacked/split layouts lists it first.
The checked-out commit is marked `*` in the tree (`▾*2`); its hash and checkout state are in the details.
`d` on any commit, file or hunk row (tree or drawers) previews that commit beside the row.
The header shows the subject with the short hash and position at the right; below come the author, the authored time (relative first), the committer only when it differs, every Git trailer as a labeled field (Co-author, Signed-off, Reviewed, Fixes, …), and the checkout state.
A thin rule separates them from the message, which is reflowed to the popup width: hard-wrapped paragraphs are rejoined, while indented code, lists, quotes and long URLs keep their lines.
On All changes it summarizes the branch and lists each commit with its short hash.
`c` copies the full hash (or the range) to the clipboard and the unnamed register; set `review.keys.copy` to change or disable it.
A second `d` focuses the popup, and the footer shows a scroll position for long messages; cursor movement in the selector, or `q`/`Esc`/`Ctrl-[` inside, dismisses it.

Pi generates larger prose about the full commit's algorithm or goal once per visited commit, available in Pi and `/ide-answer`.
All changes gets one whole-branch explanation instead, with separate per-hunk hints and caches.
Each opened hunk receives a separately generated, terse hint about its changed lines' contribution to that algorithm, informed by the commit explanation and pinned file context.
Hints are not excerpts of the commit prose, and each hunk has its own cached hint.
Adjacent-hunk navigation reuses commit prose already generated or still in progress.
The note shares the actual walkthrough note-pane renderer: a borderless theme-aware surface, compact hunk/location header and bottom shortcut strip, without a second navigation list.
Its height follows wrapped display rows and is capped at ten total rows including header and footer; longer notes scroll.
The hint opens immediately before the first edited row, leaving preceding context above and changed code contiguous below.
Removed virtual rows count as edits; an EOF-only deletion places the hint after the last real context line.
It reserves source rows instead of covering code, preserves actual bytes/line numbers/cursor position and mirrors space at the corresponding parent edit boundary.
The header, body and footer begin after the editor-reported number/sign/fold/status gutter and use only the text-area width, leaving the native gutter outside the annotation.
Gutter option changes and resizing reflow cached text without changing global gutter settings.
The peek retains shared Glance header/footer typography and remains independent of navigator visibility.
The hint body (`PiIdeReviewHintNormal`) uses the theme’s `NormalFloat` or `Pmenu` when it stands clearly apart from the code without mimicking cursor, selection or diff line colors, otherwise a neutral tint of the theme’s own background.
The header and footer rows share a stronger band (`PiIdeReviewHintChrome`) marking where the hint starts and ends, with `PiIdeReviewHintTitle`, `PiIdeReviewHintKey` and `PiIdeReviewHintMuted` taken from `Title`, `Special` and `Comment` and kept readable on it.
Global Glance groups and walkthrough colors stay unchanged.
The default follows colorscheme changes and preserves explicit user highlight overrides.
For custom colors, set any of these groups using `nvim_set_hl`; they affect review hints only.
Manual source exploration and async delivery do not pull the viewport back; explicit navigation/layout/reopen can reveal a nearby hunk boundary without moving the real cursor.
Scrolling moves the hint with its hunk, hides it while partly out of view and keeps its reserved rows, so code never jumps; the parent pane keeps matching rows, and `E` in review panes or `<LocalLeader>re` in the source brings a scrolled-away hint back.
Very small views may need the navigator hidden before the hint and context fit.
Walkthrough peeks retain their existing below-stop placement.
`q` hides the focused explanation and `Esc` returns to source.
Reopening and changing layouts reuse the cached answer without another model request.
Small windows or an offscreen anchor can leave the answer in Pi as a fallback.

The gutter distinguishes added and changed lines and marks deletion boundaries without altering source bytes or line numbers.
Commit, file and hunk counts compare each commit with its parent, not the working tree.
File statuses use `A`, `M` and `D`.
Icons and count columns stay aligned while long labels truncate by terminal display width.
GitSigns colors are reused when available, but Gitsigns is not required.

Review navigators are docked and use theme-colored separators.
The walkthrough-style explanation peek remains available in all three layouts.
If layout attachment fails, the review falls back to inline with the navigator hidden; `N` or `:PiReview nav` reopens it when space permits.
The quiet review presentation puts subjects and filenames first, with muted revision/range metadata and compact shortcut footers.
Metadata, spacer and footer rows are not choices.
Long paths retain their basename, hunk line fields align and count columns remain fixed, with zero counts muted.
Pane-local headers identify the source and parent versions without replacing user-global tabline/statusline options.
When an explanation or hint takes longer than about 1.5 seconds, the source or overview header shows what Pi is preparing and for how long, for example `preparing commit explanation · 18s`; it clears when the content arrives, and a failure (`hint failed · move or /ide-review explain`) stays until you move. It never reserves rows, so code does not move.

Review highlight groups include `PiIdeReviewNormal`, `PiIdeReviewHeader`, `PiIdeReviewHeaderTitle`, `PiIdeReviewSelected`, `PiIdeReviewMeta`, `PiIdeReviewLine`, `PiIdeReviewCurrentCommit`, `PiIdeReviewCurrentFile`, `PiIdeReviewSeparator`, `PiIdeReviewAdded`, `PiIdeReviewChanged` and `PiIdeReviewDeleted`.
Defaults follow native `NormalFloat`, `WinBar`, `CursorLine`, `Comment` and Git highlight groups, with no fixed palette.
Current commit/file emphasis uses inheritable bold styling so selection backgrounds remain intact.
The internal `PiIdeMenuCursor` highlight hides only the focused selector's cell cursor.

## Virtual buffer identities and lifecycle

Plugin-owned views use a common `pi-ide://` namespace with feature, session and role paths.
For example:

```text
pi-ide://review/<id>/overview
pi-ide://review/<id>/tree
pi-ide://review/<id>/commits
pi-ide://review/<id>/parent/<sha>/search.js
pi-ide://review/<id>/hint
pi-ide://walkthrough/<id>/stops
pi-ide://edit/<id>/proposed/<path>
pi-ide://status/<id>/status
```

IDs and file-path components are encoded, while pane titles and `b:pi_ide_label` provide readable roles.
`b:pi_ide_kind`, `b:pi_ide_role` and `b:pi_ide_source_path` describe the private view without making it a real file.
The URI is an identity, not a path to write.

Private views are unlisted, non-file buffers with no swap or persistent undo file.
Edit proposals are the deliberate exception: they stay editable `acwrite` drafts with the existing acceptance/save hooks.
Source buffers retain their real names and user state.
A new review creates the overview and tree only; parent/deleted snapshots, drawers and hints are allocated when needed.
Used review panes can be hidden and reused until the session ends; owned buffers are then released after safe checkout restoration.
Walkthrough peeks, hints and status views clean up with their own lifecycle.
Parent snapshots use the reviewed file's syntax in their own window, and deleted-file patch views use diff syntax.

Owned views are excluded from ordinary-file tools and URI listings even if marked listed manually.
Source association still resolves review/walkthrough panes to real files, and edit snapshots/proposals retain intentional logical source context.
The manager tracks actual ownership rather than wiping buffers by URI prefix, and preserves unrelated or explicitly repurposed user buffers.

## Architecture

`pi-ide.nvim` runs a single MCP server per Neovim instance, listening on a
random free port on `127.0.0.1`. The server speaks JSON-RPC 2.0 in WebSocket
text frames using MCP protocol version `2024-11-05`. Tool calls flow from
the connected agent into Neovim.

On startup the plugin writes a lockfile to `~/.pi/ide/<port>.lock`. Clients
discover the server by reading lockfiles in this directory and matching the
`workspaceFolders` field against their `cwd`. A random per-session auth token
gates access. The token is included in the lockfile and validated on every
connection.

### Tools

`openReview` - Open a staged diff and reply as soon as it is ready.
The `review_resolved` notification tells the originating client when the user accepts or rejects it.

`parkReview` - When the caller opts into `allow_replan` on `openReview`, `:PiReplan` sends `review_replan` to that caller.
The owner reads the draft and supplies its revision to park it without a save or rejection.
A stale revision leaves the draft open.

`refreshReview` - After Pi writes an accepted review, refresh its loaded, unchanged source buffer.
Clients opt in with `refresh_after_save` on `openReview` and acknowledge the save with the original `tab_name`.
Only the owning client can use the acknowledgement, once, within 30 seconds.
A modified buffer or different disk contents prevent refresh.
Older clients retain the delayed file check.

`getReviewDraft` - Read the current proposal, including unsaved edits, and its revision token.

`updateDiff` - Replace the proposal in an open review without changing its tab or windows.
The expected revision must still be current, so updates cannot silently overwrite newer user edits.
Legacy updates without a revision are refused if the proposal has user edits.

`openDiff` - Legacy blocking diff RPC, including for Claude Code.
The JSON-RPC response is held open until the user saves (accept) or closes the window (reject).

`close_tab` - Close a previously opened diff tab by name.

`getDiagnostics` - Return LSP diagnostics for a single file (by URI) or for
all loaded buffers if no URI is given.

`getOpenEditorTabs` - List the buffers visible in the current tabpage.

`revealFile` - Reveal a file location without changing the active walkthrough stop.

`startWalkthrough` and `navigateWalkthrough` - Start and navigate an ordered
set of source locations with notes. The editor owns the current stop and can
show a peek overlay (a stop list plus the current note) when requested by Pi.

`readEditorBuffer` - Read a bounded slice of an already-loaded ordinary file
buffer. Returns unsaved text, a revision, and the modified flag without writing.
Complete pages preserve line boundaries and the final newline state.
If a line is clipped, pass the returned `continuation` with the same path instead of `offset` until the line is complete.
Do not join pages across revisions.

`lspRequest` - Run a supported discovery or editing request through Neovim's
attached LSP client. It returns results without moving the cursor. Text edits
are returned to Pi for review; commands and resource operations are not applied.
When multiple attached clients support a method, Pi selects a server by ID.

### From LSP results to editor locations

For local file locations, `lspRequest` returns optional `navigationTargets` alongside the original LSP result.
Each key is a JSON Pointer to a raw range, such as `/result/0/range` for the first reference.
Use the corresponding path, 1-based line and optional 1-based UTF-8 byte column unchanged for a reveal or walkthrough.
Definition links and symbols prefer their selection range.
Call-site ranges use the caller's file, even for outgoing calls.

Neovim checks live buffers first, including unsaved changes.
For unopened files, it reads bounded prefixes of local regular files without creating buffers or moving the cursor.
Column lookup covers up to 32 files per reply, 1 MiB of disk reads in total and lines up to 64 KiB.
An unverifiable column is omitted, and non-file or remote URIs get no target.
Raw results take priority under the response size limit; `navigationTargetsTruncated` flags a shortened target map.

### Language server readiness

Pi can observe startup and recognized indexing tasks without starting or reconfiguring a server.
Task titles are hints, and finishing one task does not imply the entire workspace is ready.
Without an explicit readiness signal, the plugin reports `unknown` when no indexing task is visible.
Pi can still issue queries and request reviewed edits in this state.

For rust-analyzer's explicit status signal, merge these fields into your existing server configuration before starting the client:

```lua
capabilities = { experimental = { serverStatusNotification = true } },
handlers = {
    ["experimental/serverStatus"] = require("pi-ide.readiness").server_status,
},
```

If you already handle this notification, call `require("pi-ide.readiness").server_status(err, params, ctx)` inside your handler instead.
A healthy, quiescent server reports `ready`.
While the server reports background work, queries may be incomplete and the bridge withholds edit proposals.
Pi decides when to wait or retry.

### Protocol checks

The Pi repository ships JSON Schema contracts in `protocol/`.
Run the following from the Pi extension checkout to check this plugin's advertised schemas, responses and notifications against them:

```sh
PI_IDE_NVIM_DIR=/path/to/pi-ide.nvim node --test test/protocol.test.mjs
```

### Notifications

The server pushes `selection_changed` on cursor movement, mode change, buffer entry, and text change. The notification is
debounced at 100ms to avoid flooding the client during rapid editing. The
payload includes the current file, cursor position, selected range and text if
any, and the modified flag for ordinary buffers.

The server sends `walkthrough_changed` only to the tour's owning Pi session.
Clients opting into `expectedRevision` on start receive numbered snapshots on visits, visibility changes and end.
Navigation checks the tour ID and connection revision before changing anything.
Stale requests return the current snapshot without advancing the tour.
Legacy clients receive only visit and end notifications.
Each stop reports whether the editor showed the note and whether Pi or an editor action initiated the move.
`:PiWalk explain` sends the tour ID, stop index and negotiated revision in a separate `walkthrough_explain` notification to the same owner.
`:PiReview explain` (and `R` / `Alt-r`) sends `code_review_explain { id }`; `:PiReview more` and `:PiWalk more` send `code_review_explanation { id }`.

### Diff Flow

A diff opens in a new tabpage with the original above the proposal when Neovim is narrower than 120 columns.
At 120 columns or wider, the panes open side by side.
Keep chatting with Pi while the diff is open; Pi can read your unsaved draft when you ask a question.
If Pi's revision races with your own edit, Pi asks what to do before replacing your work.
Edit the proposal buffer freely, then use `:w` to accept its contents, or close either window to reject.
The companion client writes accepted changes to disk; Neovim does not write the proposed buffer directly.
The plugin closes the tab when the review resolves or its client disconnects.
