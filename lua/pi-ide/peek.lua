-- Glance-style walkthrough. The source window owns the anchor, not the
-- focused float. An instance belongs to exactly one tour and source window.
local M = {}
local current
local api = vim.api
local layout_ns = api.nvim_create_namespace("pi-ide-peek")
local highlight_ns = api.nvim_create_namespace("pi-ide-peek-hl")
local MAX_HEIGHT = 25

local function clear_marks(view)
	if view.buf and api.nvim_buf_is_valid(view.buf) then
		api.nvim_buf_clear_namespace(view.buf, layout_ns, 0, -1)
		api.nvim_buf_clear_namespace(view.buf, highlight_ns, 0, -1)
	end
	view.buf = nil
end

local function reserve(view, row, height)
	local lines = {}
	for i = 1, height do lines[i] = { { "", "NonText" } } end
	view.buf = api.nvim_win_get_buf(view.parent)
	for _, ns in ipairs({ layout_ns, highlight_ns }) do
		api.nvim__ns_set(ns, { wins = { view.parent } })
	end
	api.nvim_buf_set_extmark(view.buf, layout_ns, row, 0, { virt_lines = lines })
	api.nvim_buf_set_extmark(view.buf, highlight_ns, row, 0, { line_hl_group = "CursorLine" })
end

local function anchor(win, limit)
	return api.nvim_win_call(win, function()
		local cursor = api.nvim_win_get_cursor(win)
		-- screenpos() can refer to the previous buffer until redraw. Count
		-- display rows from the cursor through the end of a wrapped line.
		local rest = api.nvim_win_text_height(win, {
			start_row = cursor[1] - 1, end_row = cursor[1] - 1,
			start_vcol = math.max(0, vim.fn.virtcol(".") - 1),
		})
		local extra = math.max(0, rest.all - rest.fill - 1)
		local row = vim.fn.winline() + extra
		if row <= limit then return row end

		-- Scroll real lines, not a literal '<C-e>'. Never spin on a fold,
		-- virtual line or a viewport that cannot make further progress.
		local saved = vim.wo[win].scrolloff
		vim.wo[win].scrolloff = 0
		local ok, err = pcall(function()
			for _ = 1, api.nvim_win_get_height(win) do
				local before = row
				vim.cmd.normal({ args = { vim.keycode("<C-e>") }, bang = true })
				row = vim.fn.winline() + extra
				if row <= limit or row >= before then break end
			end
			if row > limit then
				vim.cmd("normal! zt")
				row = vim.fn.winline() + extra
			end
		end)
		vim.wo[win].scrolloff = saved
		if not ok then error(err) end
		if api.nvim_win_get_cursor(win)[1] ~= cursor[1] then
			api.nvim_win_set_cursor(win, cursor)
			return nil
		end
		if row <= limit then return row end
	end)
end

local function layout(view)
	clear_marks(view)
	local win = view.parent
	local info = vim.fn.getwininfo(win)[1]
	local width, rows = info.width, info.height
	local detached = width < 100
	if detached then width = vim.o.columns end
	if not api.nvim__ns_set or width < 48 or rows < 6 then return nil end
	-- Neovim includes the winbar in the configured float height. Keep the
	-- list stable across stops and leave source context on shorter screens.
	local height = math.min(MAX_HEIGHT, math.floor(rows * 2 / 3))
	local row = anchor(win, rows - height - 1)
	if not row then return nil end
	local list_width = math.max(20, math.floor(width * 0.33 + 0.5))
	local base = { height = height, style = "minimal", border = "none", zindex = 45 }
	if detached then
		base.relative, base.row = "editor", info.winrow - 1 + info.winbar + row
	else
		base.relative, base.win, base.row = "win", win, row
	end
	local note = vim.tbl_extend("force", base, { col = 0, width = width - list_width })
	local list = vim.tbl_extend("force", base, { col = note.width, width = list_width })
	reserve(view, view.tour.stops[view.tour.index].line - 1, height)
	return note, list
end

local function hl(name, fallback)
	local group = "Glance" .. name
	if next(api.nvim_get_hl(0, { name = group, link = false, create = false })) then return group end
	return fallback
end

local function style(win, kind)
	local wo = vim.wo[win]
	wo.wrap = kind == "Preview"
	wo.linebreak = wo.wrap
	wo.smoothscroll = wo.wrap
	wo.cursorline = kind == "List"
	wo.winfixwidth, wo.winfixheight = true, true
	wo.foldenable = false
	wo.winhl = table.concat({
		"Normal:" .. hl(kind .. "Normal", "NormalFloat"),
		"CursorLine:" .. hl(kind .. "CursorLine", "CursorLine"),
		"EndOfBuffer:" .. hl(kind .. "EndOfBuffer", "NonText"),
	}, ",")
end

local function section(group, text)
	return "%#" .. hl(group, "WinBar") .. "# " .. text:gsub("%%", "%%%%"):gsub("[%c]", " ")
end

local function location(stop)
	return ("%s:%d"):format(vim.fn.fnamemodify(stop.path, ":t"), stop.line)
end

local function render(view)
	local tour = view.tour
	local stop = tour.stops[tour.index]
	local title = ("Stop %d/%d"):format(tour.index, #tour.stops)
	vim.wo[view.note].winbar = section("WinBarTitle", title) .. section("WinBarFilename", location(stop))
	vim.wo[view.list].winbar = section("WinBarTitle", ("%s (%d)"):format(tour.title, #tour.stops))
	api.nvim_win_set_cursor(view.list, { tour.index, 0 })
	vim.bo[view.note_buf].modifiable = true
	api.nvim_buf_set_lines(view.note_buf, 0, -1, false, vim.split(stop.note, "\n", { plain = true }))
	vim.bo[view.note_buf].modifiable = false
	api.nvim_win_set_cursor(view.note, { 1, 0 })
end

local function close(closing)
	local view = current
	if not view then return end
	current = nil
	if view.group then api.nvim_del_augroup_by_id(view.group) end
	clear_marks(view)
	local focused = api.nvim_get_current_win()
	if (focused == view.list or focused == view.note) and closing ~= view.parent and api.nvim_win_is_valid(view.parent) then
		pcall(api.nvim_set_current_win, view.parent)
	end
	for _, win in pairs({ view.list, view.note }) do
		if win ~= closing and api.nvim_win_is_valid(win) then pcall(api.nvim_win_close, win, true) end
	end
	for _, buf in pairs({ view.list_buf, view.note_buf }) do
		if api.nvim_buf_is_valid(buf) and vim.fn.bufwinid(buf) == -1 then
			pcall(api.nvim_buf_delete, buf, { force = true })
		end
	end
end

function M.close() close() end
function M.is_open() return current ~= nil end

-- The first normal window in the tab may be an unrelated split.
function M.source_window(win)
	if current and (win == current.note or win == current.list) then return current.parent end
	return win
end

function M.focus()
	if current then api.nvim_set_current_win(current.list) end
end

local function jump(view, index)
	-- CursorMoved also fires when the list opens or Pi updates its cursor.
	if current ~= view or index == view.tour.index or not view.tour.stops[index] then return end
	local focused = api.nvim_get_current_win()
	local ok, err = pcall(view.on_jump, index)
	if current == view then
		api.nvim_win_set_cursor(view.list, { view.tour.index, 0 })
		api.nvim_set_current_win(focused)
	end
	if not ok then vim.notify(type(err) == "table" and err.message or tostring(err), vim.log.levels.WARN) end
end

local function mappings(view)
	local function map(buf, keys, callback)
		for _, key in ipairs(keys) do
			vim.keymap.set("n", key, callback, { buffer = buf, nowait = true, silent = true })
		end
	end
	local function scroll(key)
		return function()
			api.nvim_win_call(view.note, function()
				vim.cmd.normal({ args = { "5" .. vim.keycode(key) }, bang = true })
			end)
		end
	end
	local list, note = view.list_buf, view.note_buf
	map(list, { "<C-u>" }, scroll("<C-y>"))
	map(list, { "<C-d>" }, scroll("<C-e>"))
	map(list, { "<leader>l" }, function() api.nvim_set_current_win(view.note) end)
	map(note, { "<leader>l", "<Esc>" }, M.focus)
	map(list, { "<Esc>" }, M.close)
	map(list, { "<CR>", "o" }, function()
		local index = api.nvim_win_get_cursor(view.list)[1]
		if index == view.tour.index then M.close() else jump(view, index) end
	end)
	for _, buf in ipairs({ list, note }) do
		map(buf, { "q", "Q" }, M.close)
		map(buf, { "<Tab>" }, function() jump(view, view.tour.index + 1) end)
		map(buf, { "<S-Tab>" }, function() jump(view, view.tour.index - 1) end)
	end
end

local function resize(view)
	if current ~= view then return end
	if api.nvim_win_get_buf(view.parent) ~= view.buf or api.nvim_win_get_cursor(view.parent)[1] ~= view.tour.stops[view.tour.index].line then
		return M.close()
	end
	local note, list = layout(view)
	if not note then return M.close() end
	api.nvim_win_set_config(view.note, note)
	api.nvim_win_set_config(view.list, list)
end

local function watch(view)
	local group = api.nvim_create_augroup("PiIdePeek", { clear = true })
	view.group = group
	api.nvim_create_autocmd("CursorMoved", {
		group = group, buffer = view.list_buf,
		callback = function() jump(view, api.nvim_win_get_cursor(view.list)[1]) end,
	})
	api.nvim_create_autocmd("WinClosed", {
		group = group, pattern = { tostring(view.parent), tostring(view.note), tostring(view.list) },
		callback = function(event) close(tonumber(event.match)) end,
	})
	api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
		group = group, callback = function()
			-- A jump briefly enters the source before updating the note.
			vim.schedule(function()
				if current ~= view then return end
				local win = api.nvim_get_current_win()
				if (win ~= view.parent and win ~= view.list and win ~= view.note)
					or api.nvim_win_get_buf(view.parent) ~= view.buf
					or api.nvim_win_get_buf(view.list) ~= view.list_buf
					or api.nvim_win_get_buf(view.note) ~= view.note_buf then M.close() end
			end)
		end,
	})
	api.nvim_create_autocmd({ "WinResized", "WinScrolled", "VimResized" }, {
		group = group, callback = function(event)
			if event.event == "WinScrolled" and not vim.v.event[tostring(view.parent)] then return end
			view.revision = view.revision + 1
			local revision = view.revision
			vim.defer_fn(function()
				if current == view and revision == view.revision then
					local ok, err = pcall(resize, view)
					if not ok then
						M.close()
						vim.notify("Pi walkthrough: " .. tostring(err), vim.log.levels.WARN)
					end
				end
			end, 50)
		end,
	})
end

local function scratch()
	local buf = api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	return buf
end

local function show(view)
	local note, list = layout(view)
	if not note then return false end
	if view.list then
		api.nvim_win_set_config(view.note, note)
		api.nvim_win_set_config(view.list, list)
	else
		view.list_buf = scratch()
		view.note_buf = scratch()
		local lines = {}
		for i, stop in ipairs(view.tour.stops) do lines[i] = ("%2d. %s"):format(i, location(stop)) end
		api.nvim_buf_set_lines(view.list_buf, 0, -1, false, lines)
		vim.bo[view.list_buf].modifiable = false
		view.note = api.nvim_open_win(view.note_buf, false, note)
		view.list = api.nvim_open_win(view.list_buf, true, list)
		style(view.note, "Preview")
		style(view.list, "List")
		mappings(view)
		watch(view)
	end
	render(view)
	return true
end

function M.show(win, tour, on_jump)
	if current and (current.parent ~= win or current.tour ~= tour) then M.close() end
	current = current or { parent = win, tour = tour, on_jump = on_jump, revision = 0 }
	current.revision = current.revision + 1
	-- A peek is optional. A UI failure must not prevent the arrival notification.
	local ok, shown = pcall(show, current)
	if not ok or not shown then
		M.close()
		if not ok then vim.notify("Pi walkthrough: " .. tostring(shown), vim.log.levels.WARN) end
		return false
	end
	return true
end

return M
