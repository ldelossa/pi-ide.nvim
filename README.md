# pi-ide.nvim

`pi-ide.nvim` is a Neovim plugin that serves the [`pi-ide`](https://github.com/ldelossa/pi-ide)
protocol over a local WebSocket. External AI agents like `pi` and `claude-code`
connect to the plugin to open diffs in Neovim, read LSP diagnostics, list open
buffers, and receive cursor and selection notifications.

This is the reference editor implementation for the
[`pi-ide`](https://github.com/ldelossa/pi-ide) Pi extension. The `pi-ide`
extension expects an editor that speaks this protocol, and `pi-ide.nvim` implements
this in Neovim.

## Claude Code Compatibility

`pi-ide.nvim` is wire compatible with the `claude-code` IDE integration
protocol. To enable it, set `claude_code_compatibility = true` in your setup
call:

```lua
require("pi-ide").setup({
    claude_code_compatibility = true,
})
```

When enabled, the plugin writes a second lockfile to `~/.claude/ide/<port>.lock`
alongside the usual `~/.pi/ide/<port>.lock`, and the handshake accepts either
the `x-pi-ide-authorization` or `x-claude-code-ide-authorization` header. From
`claude-code`'s perspective the plugin appears as a standard IDE integration
and discovery just works.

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

Three user commands are installed:

`PiStart` - Start the MCP server on a random free port and write the lockfile.

`PiStop` - Stop the server, close all connected clients, and reject any open
diffs.

`PiStatus` - Open a floating window showing the server port, connected client
count, and lockfile path.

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

### Notifications

The server pushes `selection_changed` on cursor movement, mode change, buffer entry, and text change. The notification is
debounced at 100ms to avoid flooding the client during rapid editing. The
payload includes the current file, cursor position, and selected range and
text if any.

### Diff Flow

A diff opens in a new tabpage with the original above the proposal when Neovim is narrower than 120 columns.
At 120 columns or wider, the panes open side by side.
Keep chatting with Pi while the diff is open; Pi can read your unsaved draft when you ask a question.
If Pi's revision races with your own edit, Pi asks what to do before replacing your work.
Edit the proposal buffer freely, then use `:w` to accept its contents, or close either window to reject.
The companion client writes accepted changes to disk; Neovim does not write the proposed buffer directly.
The plugin closes the tab when the review resolves or its client disconnects.
