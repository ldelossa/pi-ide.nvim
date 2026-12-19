-- The same bindings drive the buffer maps and the shortcut strip.
local M = {}
local api = vim.api
local ns = api.nvim_create_namespace("pi-ide-peek-syntax")
local defaults = {
	down = "j", up = "k", scroll_down = "<C-d>", scroll_up = "<C-u>",
	switch = "<leader>l", next = "<Tab>", prev = "<S-Tab>", dismiss = "q", finish = "Q",
	-- Expand or collapse the latest explanation card in Pi (like its Ctrl+O):
	-- more in the peek, source_more anywhere during a tour.
	more = "<C-o>", source_more = "<M-o>",
	-- Regenerate the current stop's explanation (retry after a failure).
	explain = "R",
}

function M.keys()
	local config = require("pi-ide").config.peek or {}
	local keys = vim.deepcopy(defaults)
	for name, key in pairs(config.keys or {}) do
		if keys[name] and (key == false or (type(key) == "string" and key ~= "")) then keys[name] = key end
	end
	return keys
end

local function label(key)
	if not key then return end
	local leader = vim.g.mapleader or "\\"
	if leader == " " then leader = "Space " end
	return key:gsub("<[Ll][Ee][Aa][Dd][Ee][Rr]>", function() return leader end)
		:gsub("<([Cc])%-([^>]+)>", "C-%2"):gsub("<([^>]+)>", "%1")
end

function M.footer(view, list_side, width)
	local k = view.keys
	local note = api.nvim_get_current_win() == view.note
	local out, used = {}, 2
	local function hint(key, text)
		if not key then return end
		local size = vim.fn.strdisplaywidth(key .. " " .. text) + 2
		if used + size > width then return end
		used = used + size
		out[#out+1] = { " " .. key, "Special" }
		out[#out+1] = { " " .. text .. " ", "FloatFooter" }
	end
	local function pair(a, b)
		if a and b then return label(a) .. "/" .. label(b) end
		return label(a or b)
	end
	if list_side then
		hint(label(k.dismiss), "Hide")
		hint(label(k.finish), "End")
		hint("Esc", note and "List" or "Source")
	else
		hint(note and pair(k.prev, k.next) or pair(k.down, k.up), "Move")
		hint(label(k.switch), note and "List" or "Note")
		hint(note and "j/k" or pair(k.scroll_up, k.scroll_down), "Scroll")
		hint(label(k.more), "More in Pi")
		hint(label(k.explain), "Explain")
		hint("C-w k", "Source")
	end
	return #out > 0 and out or " "
end

function M.highlight(buf, lines)
	api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for row, line in ipairs(lines) do
		local function mark(pattern, group)
			local from = 1
			while true do
				local first, last = line:find(pattern, from)
				if not first then break end
				api.nvim_buf_set_extmark(buf, ns, row - 1, first - 1, {
					end_col = last, hl_group = group, priority = 110,
				})
				from = last + 1
			end
		end
		mark("`[^`]+`", "String")
		mark("[%a_][%w_]*%(%s*%)", "Function")
		mark("[%a_][%w_]*%-%>[%a_][%w_]*", "Identifier")
		mark("%f[%w_]struct%s+[%a_][%w_]*", "Type")
		mark("%f[%w_][A-Z][A-Z0-9]*_[A-Z0-9_]+%f[^%w_]", "Constant")
	end
end

return M
