# pi-ide.nvim

Use Neovim as the editor for [Pi](https://github.com/ldelossa/pi-ide) or as a drop-in IDE integration for Claude Code.
The plugin runs a local WebSocket server so the agent can see your selection, read diagnostics, list visible buffers and open diffs.
Your agent stays in the terminal.

## What Pi adds to the Claude Code IDE protocol

The same server supports two review flows.
The original `openDiff` request stays open until you accept or reject the diff.
Pi's optional `openReview` returns as soon as the tab opens, so Pi can read and revise your draft while you keep talking.
Both flows use `:w` in the proposal pane to accept and closing the diff to reject.

With the current [Pi extension](https://github.com/ldelossa/pi-ide), you can also:

- **Jump to a location.** Ask Pi to show you the line behind a test failure.
- **Follow a walkthrough.** Move between stops with `:PiWalkNext` and `:PiWalkPrev`, or ask Pi to move.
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

Server commands:

`PiStart` - Start the MCP server on a random free port and write the lockfile.

`PiStop` - Stop the server, close all connected clients, and reject any open
diffs.

`PiStatus` - Open a floating window showing the server port, connected client
count, and lockfile path.

Walkthrough commands work while a connected Pi session has a tour open:

- `:PiWalkNext` and `:PiWalkPrev` move one stop.
- `:PiWalkEnd` ends the walk. `:PiWalkDismiss` closes the peek overlay and
  `:PiWalkPeek` reopens it at the current stop.
- No keys are mapped by default. Map `<Plug>(PiWalkNext)`, `<Plug>(PiWalkPrev)`,
  `<Plug>(PiWalkEnd)`, or `<Plug>(PiWalkPeek)` to your preferred keys.

When Pi requests editor notes, a glance-style peek opens over the code window.
The right pane lists every stop in the tour; the left pane shows the current
stop's note. The overlay reserves space below the cursor and pushes the code
down rather than covering it.

Move through the list with `j`/`k` or the arrow keys, press `<CR>` to jump to
the highlighted stop, and `<Esc>` or `q` to dismiss. Jumping re-anchors Pi's
active stop so next and previous continue from there. Pi decides when to ask
permission and whether to show the peek; there is no Neovim-side policy to keep
in sync.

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
Do not join pages across revisions or treat a clipped line as complete.

`lspRequest` - Run a supported discovery or editing request through Neovim's
attached LSP client. It returns results without moving the cursor. Text edits
are returned to Pi for review; commands and resource operations are not applied.
When multiple attached clients support a method, Pi selects a server by ID.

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

The server sends `walkthrough_changed` to the tour's owning Pi session when the
stop changes or the tour ends. The payload says whether the editor showed the note.

### Diff Flow

A diff opens in a new tabpage with the original above the proposal when Neovim is narrower than 120 columns.
At 120 columns or wider, the panes open side by side.
Keep chatting with Pi while the diff is open; Pi can read your unsaved draft when you ask a question.
If Pi's revision races with your own edit, Pi asks what to do before replacing your work.
Edit the proposal buffer freely, then use `:w` to accept its contents, or close either window to reject.
The companion client writes accepted changes to disk; Neovim does not write the proposed buffer directly.
The plugin closes the tab when the review resolves or its client disconnects.
