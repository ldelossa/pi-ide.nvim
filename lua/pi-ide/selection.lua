local M = {}

local DEBOUNCE_MS = 100
local owned = require("pi-ide.owned_buffers")

local state = { server = nil, enabled = false, timer = nil, latest = nil, augroup = nil }

local function cancel_timer()
	if state.timer and not state.timer:is_closing() then
		state.timer:stop()
		state.timer:close()
	end
	state.timer = nil
end

local function current_selection()
	-- While a walkthrough pane has focus the relevant file is its source.
	local current = vim.api.nvim_get_current_win()
	local win = require("pi-ide.peek").source_window(current)
	win = require("pi-ide.code_review").source_window(win)
	local mode = current == win and vim.api.nvim_get_mode().mode:sub(1, 1) or "n"
	local bufnr = vim.api.nvim_win_get_buf(win)
	local logical = vim.b[bufnr].pi_ide_file_path
	if owned.is_virtual(bufnr) and not logical then return nil end
	local file_path = logical or vim.api.nvim_buf_get_name(bufnr)
	if file_path == "" then return nil end
	local modified
	if vim.bo[bufnr].buftype == "" then modified = vim.bo[bufnr].modified end

	if mode == "v" or mode == "V" or mode == "\22" then
		-- Neovim resolves reversed, linewise, rectangular and exclusive
		-- selections, including the complete last multibyte character.
		local a, b = vim.fn.getpos("v"), vim.fn.getpos(".")
		local opts = { type = mode, exclusive = vim.o.selection == "exclusive" }
		local region = vim.fn.getregionpos(a, b, opts)
		if #region > 0 then
			local first, last = region[1][1], region[#region][2]
			return {
				text = table.concat(vim.fn.getregion(a, b, opts), "\n"),
				filePath = file_path,
				modified = modified,
				selection = {
					start = { line = first[2] - 1, character = math.max(0, first[3] - 1) },
					["end"] = { line = last[2] - 1, character = last[3] },
					isEmpty = false,
				},
			}
		end
	end

	local cursor = vim.api.nvim_win_get_cursor(win)
	local line = cursor[1] - 1
	local char = cursor[2]
	return {
		text = "",
		filePath = file_path,
		modified = modified,
		selection = {
			start = { line = line, character = char },
			["end"] = { line = line, character = char },
			isEmpty = true,
		},
	}
end

local function selection_changed(a, b)
	if not a then return b ~= nil end
	if not b then return true end
	if a.filePath ~= b.filePath or a.text ~= b.text or a.modified ~= b.modified then return true end
	local s1, s2 = a.selection, b.selection
	return s1.isEmpty ~= s2.isEmpty or s1.start.line ~= s2.start.line
		or s1.start.character ~= s2.start.character
		or s1["end"].line ~= s2["end"].line
		or s1["end"].character ~= s2["end"].character
end

function M.update()
	if not state.enabled or not state.server then return end
	local sel = current_selection()
	if not selection_changed(state.latest, sel) then return end
	state.latest = sel
	state.server.broadcast("selection_changed", sel or { cleared = true })
end

function M.setup(server)
	if state.enabled then return end
	state.server = server
	state.enabled = true
	state.augroup = vim.api.nvim_create_augroup("PiIdeSelection", { clear = true })

	local function debounced_update()
		cancel_timer()
		state.timer = vim.defer_fn(M.update, DEBOUNCE_MS)
	end
	vim.api.nvim_create_autocmd(
		{ "CursorMoved", "CursorMovedI", "BufEnter", "ModeChanged", "TextChanged", "TextChangedI", "TextChangedP", "BufWritePost" },
		{ group = state.augroup, callback = debounced_update }
	)
	vim.api.nvim_create_autocmd("OptionSet", { group = state.augroup, pattern = "modified", callback = debounced_update })
end

--- Do not initialize a new client with a previous window's debounced state.
function M.get_current()
	return current_selection()
end

function M.disable()
	if not state.enabled then return end
	cancel_timer()
	if state.augroup then pcall(vim.api.nvim_del_augroup_by_id, state.augroup) end
	state.augroup = nil
	state.enabled = false
	state.latest = nil
	state.server = nil
end

return M
