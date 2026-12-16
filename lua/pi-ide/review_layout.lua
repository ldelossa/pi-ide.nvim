-- Neovim-local presentation. This module never selects a stop or publishes a visit.
local api = vim.api
local checkout = require('pi-ide.review_checkout')
local M = {}
M.names = { 'inline', 'split', 'peek', 'stacked', 'focus' }
local presets = {
	inline = { navigator = 'tree' },
	split = { navigator = 'drawer', parent = 'left' },
	peek = { navigator = 'peek' },
	stacked = { navigator = 'drawer', parent = 'above' },
	focus = { navigator = 'drawer' },
}
local headings = { 'Commits', 'Files', 'Hunks' }
local padding = api.nvim_create_namespace('pi-ide-review-parent-spacing')
local options = { 'wrap', 'scrollbind', 'cursorbind', 'foldmethod', 'foldenable', 'foldcolumn', 'foldlevel', 'winbar' }

function M.select(s, name)
	if name == 'next' or not name then name = M.names[vim.fn.index(M.names, s.layout) % #M.names + 1] end
	if not presets[name] then error('Expected inline, split, peek, stacked, focus or next', 0) end
	s.layout = name
end

function M.paired(s) return not s.overview and presets[s.layout].parent ~= nil end

local function navigator(s)
	if s.overview then return 'tree' end
	if s.hidden[s.layout] then return nil end
	return presets[s.layout].navigator
end

function M.column(s, win)
	if win == s.left then return 1 end
	for i, w in ipairs(s.columns) do if win == w then return i end end
end

local function valid(w) return w and api.nvim_win_is_valid(w) end
local function close(w, buf)
	-- Never close a window that the user has repurposed.
	if valid(w) and api.nvim_win_get_buf(w) == buf then api.nvim_win_close(w, false) end
end

-- The checked-out source window is permanent, including when the sidebar is hidden.
function M.detach(s)
	local win = api.nvim_get_current_win()
	local focus = M.column(s, win) or (win == s.before and 'before' or win)
	if s.saved and valid(s.right) then
		api.nvim_win_call(s.right, function() vim.cmd('diffoff') end)
		for _, opt in ipairs(options) do vim.wo[s.right][opt] = s.saved[opt] end
	end
	s.saved = nil
	if api.nvim_buf_is_valid(s.parent) then api.nvim_buf_clear_namespace(s.parent, padding, 0, -1) end
	close(s.before, s.parent)
	close(s.left, s.list)
	for i, w in ipairs(s.columns) do close(w, s.pickers[i]) end
	s.left, s.before, s.columns = nil, nil, {}
	return focus
end

local function picker(w, title)
	local o = vim.wo[w]
	o.number, o.relativenumber, o.wrap, o.cursorline = false, false, false, true
	o.signcolumn, o.foldcolumn, o.spell = 'no', '0', false
	o.winbar = title and ('  %#Title#' .. title .. '%*') or ''
end

local function peek_config(s, i)
	local width, height = api.nvim_win_get_width(s.right), api.nvim_win_get_height(s.right)
	local col = math.floor(width * (i - 1) / 3)
	local rows = math.min(7, math.max(2, math.floor(height / 3)))
	local cursor = api.nvim_win_call(s.right, function() return vim.fn.winline() end)
	local top = cursor + 2
	if top + rows + 2 > height then top = math.max(0, cursor - rows - 6) end
	return { relative = 'win', win = s.right, row = top, col = col,
		height = rows, width = math.max(1, math.floor(width * i / 3) - col - 2),
		style = 'minimal', border = 'single', title = ' ' .. headings[i] .. ' ' }
end

function M.reanchor(s)
	if navigator(s) ~= 'peek' then return end
	for i, w in ipairs(s.columns) do
		if valid(w) and api.nvim_win_get_config(w).relative ~= '' then
			api.nvim_win_set_config(w, peek_config(s, i))
		end
	end
end

local function drawer(s)
	local height = math.min(8, math.max(3, math.floor(api.nvim_win_get_height(s.right) / 4)))
	local width = math.floor(api.nvim_win_get_width(s.right) / 3)
	for i, buf in ipairs(s.pickers) do
		local config = i == 1 and { win = s.right, split = 'below', height = height }
			or { win = s.columns[i - 1], split = 'right', width = width * (4 - i) }
		local w = api.nvim_open_win(buf, false, config)
		s.columns[i] = w
		picker(w, headings[i])
		vim.wo[w].winfixheight = true
	end
	for _, w in ipairs(s.columns) do api.nvim_win_set_width(w, width - 1) end
end

local function comparison(s, h)
	local commit = s.commits[h.ci]
	local key = commit.parent .. ':' .. h.path
	if s.parent_key ~= key then
		local lines = h.status == 'A' and { '' } or checkout.parent_lines(s.git.root, commit.parent, h.path)
		vim.bo[s.parent].modifiable = true
		api.nvim_buf_set_lines(s.parent, 0, -1, false, lines)
		vim.bo[s.parent].modifiable = false
		s.parent_key = key
	end
	local direction = presets[s.layout].parent
	s.before = api.nvim_open_win(s.parent, false, { win = s.right, split = direction })
	local before = vim.wo[s.before]
	before.number, before.relativenumber = s.number, false
	before.winbar = '  %#Directory#Parent ' .. commit.parent:sub(1,8) .. '%*  ' .. (h.status == 'A' and 'absent' or 'read only')
	s.saved = {}
	for _, opt in ipairs(options) do s.saved[opt] = vim.wo[s.right][opt] end
	vim.wo[s.right].winbar = '  %#Title#' .. commit.oid:sub(1,8) .. '%*  ' .. (h.status == 'D' and 'deleted' or h.path:gsub('%%', '%%%%'))
	for _, win in ipairs({ s.before, s.right }) do
		api.nvim_win_call(win, function()
			vim.cmd('diffthis')
			vim.wo.foldenable, vim.wo.wrap = false, false
		end)
	end
	local old = tonumber(h.patch:match('^@@ %-(%d+)')) + h.line - h.start
	s.old_line = math.max(1, math.min(old, api.nvim_buf_line_count(s.parent)))
	api.nvim_win_set_cursor(s.before, { s.old_line, 0 })
	api.nvim_win_call(s.before, function() vim.cmd('normal! zz') end)
end

-- Native diff filler accounts for changed text but not the note's virtual rows.
-- Reserve the same space immediately after the last unchanged parent line.
function M.pad_note(s, height)
	if not valid(s.before) then return end
	api.nvim_buf_clear_namespace(s.parent, padding, 0, -1)
	if height == 0 then return end
	local blanks = {}
	for _ = 1, height do blanks[#blanks + 1] = { { ' ' } } end
	api.nvim_buf_set_extmark(s.parent, padding, math.max(0, s.old_line - 2), 0, { virt_lines = blanks })
end

function M.attach(s, focus)
	local nav = navigator(s)
	if nav == 'tree' then
		local width = math.max(18, math.min(40, math.floor(api.nvim_win_get_width(s.right) / 3)))
		s.left = api.nvim_open_win(s.list, false, { split = 'left', win = s.right, width = width })
		picker(s.left, 'Commit review')
	elseif nav == 'peek' and api.nvim_win_get_width(s.right) >= 48 and api.nvim_win_get_height(s.right) >= 12 then
		for i, buf in ipairs(s.pickers) do
			s.columns[i] = api.nvim_open_win(buf, false, peek_config(s, i))
			picker(s.columns[i])
		end
	elseif nav then
		drawer(s)
	end
	if M.paired(s) then comparison(s, s.stops[s.index]) end
	local target = focus == 'before' and (s.before or s.right) or focus
	if type(focus) == 'number' and focus <= 3 then target = s.left or s.columns[focus] or s.right end
	if valid(target) and api.nvim_get_current_tabpage() == s.tab then api.nvim_set_current_win(target) end
end

-- One set of column buffers serves both a docked picker and an anchored peek.
function M.populate(s, fill, mark, preview)
	local cur = s.stops[s.index]
	local items = { {}, {}, {} }
	local function add(col, label, action, value, selected)
		local entries = items[col]
		entries[#entries + 1] = { label = label, action = action, value = value, selected = selected }
	end
	for i, cm in ipairs(s.commits) do add(1, cm.oid:sub(1,7) .. ' ' .. cm.subject, 'commit', i, i == s.ci) end
	local file
	for _, h in ipairs(s.commits[s.ci].hunks) do
		if file ~= h.path then
			file = h.path
			add(2, h.status .. ' ' .. file, 'jump', file == cur.path and s.index or h.index, file == cur.path)
		end
		if file == cur.path then
			add(3, ('%s L%d %s'):format(mark(s, h.index), h.line, preview(h)), 'jump', h.index, h.index == s.index)
		end
	end
	s.items = items
	for col, win in ipairs(s.columns) do
		local lines, selected = {}, 1
		for i, entry in ipairs(items[col]) do
			lines[i] = (entry.selected and col ~= 3 and '› ' or '  ') .. entry.label
			if entry.selected then selected = i end
		end
		fill(s.pickers[col], lines, { [selected] = 'Directory' })
		if valid(win) then api.nvim_win_set_cursor(win, { selected, 0 }) end
	end
end

return M
