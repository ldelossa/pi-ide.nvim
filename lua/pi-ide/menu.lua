-- Plugin-owned row selectors. Cursor styling is global in Neovim, so the
-- override belongs only to the focused normal-mode selector, never to a tour.
local M = {}
local api = vim.api
local views = {}
local saved_cursor, override
local setting_cursor, command_input = false, false
local group = api.nvim_create_augroup('PiIdeMenu', { clear = true })

local function valid(win, view)
	return api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == view.buf
end

local function set_cursor(value)
	setting_cursor = true
	vim.o.guicursor = value
	setting_cursor = false
end

local function restore_cursor()
	local previous, installed = saved_cursor, override
	saved_cursor, override = nil, nil
	-- Do not overwrite an independent option change we have not observed.
	if previous ~= nil and vim.o.guicursor == installed then set_cursor(previous) end
end

local function cursor_highlight()
	-- Neovim's TUI explicitly hides the native terminal cursor for blend=100.
	-- GUI UIs receive the same transparent cursor attribute.
	-- A blend-only group is discarded as empty by Neovim. nocombine keeps
	-- the attribute defined without introducing a hard-coded theme color.
	api.nvim_set_hl(0, 'PiIdeMenuCursor', { blend = 100, nocombine = true })
end

local function refresh()
	local win = api.nvim_get_current_win()
	local view = views[win]
	if view and valid(win, view) and not command_input and api.nvim_get_mode().mode == 'n' then
		if saved_cursor == nil then saved_cursor = vim.o.guicursor end
		override = (saved_cursor == '' and '' or saved_cursor .. ',') .. 'a:PiIdeMenuCursor'
		if vim.o.guicursor ~= override then set_cursor(override) end
	else
		restore_cursor()
	end
end

local function clamp(win, view)
	if not valid(win, view) then return end
	local pos = api.nvim_win_get_cursor(win)
	local row, count = pos[1], api.nvim_buf_line_count(view.buf)
	if view.selectable and not view.selectable(row) then
		local direction = view.row and row < view.row and -1 or 1
		local found
		for _, step in ipairs({ direction, -direction }) do
			local next_row = row + step
			while next_row >= 1 and next_row <= count do
				if view.selectable(next_row) then found = next_row; break end
				next_row = next_row + step
			end
			if found then break end
		end
		row = found or row
	end
	view.row = row
	if pos[1] ~= row or pos[2] ~= 0 then api.nvim_win_set_cursor(win, { row, 0 }) end
end

local function mappings(buf)
	if vim.b[buf].pi_ide_menu then return end
	vim.b[buf].pi_ide_menu = true
	local blocked = {
		'h', 'l', '<Left>', '<Right>', '0', '^', '$', '|', 'w', 'W', 'b', 'B', 'e', 'ge', 'gE',
		'g0', 'g$', 'g_', 'f', 'F', 't', 'T', ';',
		'i', 'I', 'a', 'A', 'o', 'O', 'R', 'r', 's', 'S', 'c', 'C', 'd', 'D', 'x', 'X',
		'v', 'V', '<C-v>', '<MiddleMouse>', '<RightMouse>', '<RightDrag>', '<RightRelease>',
		'<ScrollWheelLeft>', '<ScrollWheelRight>',
	}
	local function map(key, action)
		local existing = api.nvim_buf_call(buf, function() return vim.fn.maparg(key, 'n', false, true) end)
		-- Keep controller actions, including h/l pane switching and o to open.
		if existing.buffer ~= 1 then vim.keymap.set('n', key, action, { buffer = buf, silent = true, nowait = true }) end
	end
	for _, key in ipairs(blocked) do map(key, '<Nop>') end
	-- Clicks on a selector select its row. A click anywhere else (the source,
	-- a hint, another split) gets Neovim's normal mouse handling, since this
	-- buffer-local mapping also runs when the target is another window.
	local function mouse_row(key)
		local mouse = vim.fn.getmousepos()
		local view = views[mouse.winid]
		if view and valid(mouse.winid, view) and mouse.line > 0 then
			api.nvim_set_current_win(mouse.winid)
			api.nvim_win_set_cursor(mouse.winid, { math.min(mouse.line, api.nvim_buf_line_count(view.buf)), 0 })
			clamp(mouse.winid, view)
		else
			api.nvim_feedkeys(api.nvim_replace_termcodes(key, true, false, true), 'ni', false)
		end
	end
	for _, key in ipairs({ '<LeftMouse>', '<LeftDrag>', '<LeftRelease>', '<S-LeftMouse>', '<2-LeftMouse>', '<3-LeftMouse>', '<4-LeftMouse>' }) do
		map(key, function() mouse_row(key) end)
	end
end

function M.is_menu(win)
	return views[win] ~= nil and valid(win, views[win])
end

function M.detach(win)
	local view = views[win]
	if not view then return end
	views[win] = nil
	if api.nvim_win_is_valid(win) then
		for name, value in pairs(view.original) do vim.wo[win][name] = value end
	end
	refresh()
end

function M.attach(win, options)
	options = options or {}
	local buf = api.nvim_win_get_buf(win)
	local view = views[win]
	if view and view.buf ~= buf then M.detach(win); view = nil end
	if not view then
		view = { buf = buf, original = {} }
		for _, name in ipairs({ 'cursorline', 'cursorlineopt', 'cursorcolumn', 'virtualedit', 'wrap', 'number', 'relativenumber', 'signcolumn', 'foldcolumn', 'statuscolumn', 'spell', 'foldenable' }) do
			view.original[name] = api.nvim_get_option_value(name, { win = win, scope = 'local' })
		end
		views[win] = view
	end
	if options.selectable then view.selectable = options.selectable end
	vim.wo[win].cursorline, vim.wo[win].cursorlineopt = true, 'line'
	vim.wo[win].cursorcolumn, vim.wo[win].virtualedit = false, ''
	vim.wo[win].wrap, vim.wo[win].number, vim.wo[win].relativenumber = false, false, false
	vim.wo[win].signcolumn, vim.wo[win].foldcolumn, vim.wo[win].statuscolumn, vim.wo[win].spell, vim.wo[win].foldenable = 'no', '0', '', false, false
	mappings(buf)
	clamp(win, view)
	refresh()
end

function M.clear()
	local windows = vim.tbl_keys(views)
	for _, win in ipairs(windows) do M.detach(win) end
	restore_cursor()
end

cursor_highlight()
api.nvim_create_autocmd({ 'WinEnter', 'BufEnter', 'ModeChanged' }, { group = group, callback = refresh })
api.nvim_create_autocmd('WinLeave', { group = group, callback = restore_cursor })
api.nvim_create_autocmd('CmdlineEnter', { group = group, callback = function()
	command_input = true
	restore_cursor()
end })
api.nvim_create_autocmd('CmdlineLeave', { group = group, callback = function()
	command_input = false
	vim.schedule(refresh)
end })
api.nvim_create_autocmd('CursorMoved', { group = group, callback = function()
	local win = api.nvim_get_current_win()
	if views[win] then clamp(win, views[win]) end
end })
api.nvim_create_autocmd('BufWinLeave', { group = group, callback = function(event)
	for _, win in ipairs(vim.tbl_keys(views)) do
		if views[win].buf == event.buf then M.detach(win) end
	end
end })
api.nvim_create_autocmd('WinClosed', { group = group, callback = function(event)
	views[tonumber(event.match)] = nil
	refresh()
	vim.schedule(refresh)
end })
api.nvim_create_autocmd('OptionSet', { group = group, pattern = 'guicursor', callback = function()
	if not setting_cursor and saved_cursor ~= nil then
		local parts = vim.split(vim.o.guicursor, ',', { plain = true, trimempty = true })
		saved_cursor = table.concat(vim.tbl_filter(function(part) return part ~= 'a:PiIdeMenuCursor' end, parts), ',')
		refresh()
	end
end })
api.nvim_create_autocmd('ColorScheme', { group = group, callback = function() cursor_highlight(); refresh() end })
api.nvim_create_autocmd('VimLeavePre', { group = group, callback = M.clear })

return M
