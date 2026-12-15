-- Pi walkthrough peek: a glance-style two-pane overlay.
--
-- The right pane lists every stop in the active walkthrough; the left pane
-- shows the selected stop's note. The overlay floats over the code window and
-- reserves vertical space with a window-local namespace plus a `virt_lines`
-- extmark, pushing the code down instead of covering it.
local M = {}

local LIST_WIDTH_FRACTION = 0.34
local MAX_HEIGHT = 20

local LIST_WINHL = "Normal:GlanceListNormal,CursorLine:GlanceListCursorLine,EndOfBuffer:GlanceListEndOfBuffer"
local NOTE_WINHL = "Normal:GlancePreviewNormal,CursorLine:GlancePreviewCursorLine,EndOfBuffer:GlancePreviewEndOfBuffer"

local state = {
	open = false,
	ns = nil,
	parent = nil,
	bufnr = nil,
	list_win = nil,
	note_win = nil,
	list_buf = nil,
	note_buf = nil,
	tour = nil,
	on_jump = nil,
	augroup = nil,
}

local function fail(message)
	error({ code = -32602, message = message })
end

-- Number of display rows the note occupies when wrapped to `width`.
local function note_height(tour, index, width)
	local stop = tour.stops[index]
	local lines = { ("Stop %d/%d · %s"):format(index, #tour.stops, tour.title) }
	for _, line in ipairs(vim.split(stop.note, "\n", { plain = true })) do
		lines[#lines + 1] = line
	end
	local height = 0
	for _, line in ipairs(lines) do
		height = height + math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / math.max(1, width)))
	end
	return height
end

local function note_text(tour, index)
	local stop = tour.stops[index]
	local out = { ("Stop %d/%d · %s"):format(index, #tour.stops, tour.title) }
	for _, line in ipairs(vim.split(stop.note, "\n", { plain = true })) do
		out[#out + 1] = line
	end
	return out
end

local function list_text(tour)
	local out = {}
	for i, stop in ipairs(tour.stops) do
		local name = vim.fn.fnamemodify(stop.path, ":t")
		out[i] = ("%2d. %s:%d"):format(i, name, stop.line)
	end
	return out
end

local function layout(win, tour, index)
	local stop = tour.stops[index]
	local width = vim.api.nvim_win_get_width(win)
	local parent_h = vim.api.nvim_win_get_height(win)
	local list_width = math.max(24, math.floor(width * LIST_WIDTH_FRACTION))
	local note_width = math.max(1, width - list_width)
	local height = math.max(1, math.min(MAX_HEIGHT, parent_h - 2, note_height(tour, index, note_width)))

	-- Position the peek inline with the stop line, scrolling so there is room
	-- below for it. The cursor is already at the stop line after reveal.
	local screen_row = vim.fn.winline()
	if height + 2 < parent_h then
		local scrolloff = vim.wo[win].scrolloff
		vim.wo[win].scrolloff = 0
		while parent_h - screen_row < height + 2 do
			vim.api.nvim_win_call(win, function() vim.cmd([[normal! <C-e>]]) end)
			screen_row = vim.fn.winline()
		end
		vim.wo[win].scrolloff = scrolloff
	end

	local base = { relative = "win", win = win, height = height, style = "minimal", border = "none", zindex = 45 }
	local note_cfg = vim.tbl_extend("force", base, { row = screen_row - 1, col = 0, width = note_width, focusable = false })
	local list_cfg = vim.tbl_extend("force", base, { row = screen_row - 1, col = note_width, width = list_width })
	return note_cfg, list_cfg, height, stop.line - 1
end

local function clear_reserve()
	if state.ns and state.bufnr and vim.api.nvim_buf_is_valid(state.bufnr) then
		pcall(vim.api.nvim_buf_clear_namespace, state.bufnr, state.ns, 0, -1)
	end
	state.bufnr = nil
end

local function reserve(win, row, height)
	clear_reserve()
	if not vim.api.nvim__ns_set or not vim.api.nvim_win_is_valid(win) or not row or row < 0 or height <= 0 then
		return false
	end
	state.ns = state.ns or vim.api.nvim_create_namespace("pi-ide-peek")
	local bufnr = vim.api.nvim_win_get_buf(win)
	local virt_lines = {}
	for i = 1, height do
		virt_lines[i] = { { "", "NonText" } }
	end
	vim.api.nvim__ns_set(state.ns, { wins = { win } })
	local ok = pcall(vim.api.nvim_buf_set_extmark, bufnr, state.ns, row, 0, {
		virt_lines = virt_lines, virt_lines_above = false,
	})
	if ok then state.bufnr = bufnr end
	return ok
end

local function render_note(index)
	local tour, buf = state.tour, state.note_buf
	if not tour or not tour.stops[index] or not buf or not vim.api.nvim_buf_is_valid(buf) then return end
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, note_text(tour, index))
	vim.bo[buf].modifiable = false
end

local function list_index()
	if not state.list_win or not vim.api.nvim_win_is_valid(state.list_win) then return nil end
	local index = vim.api.nvim_win_get_cursor(state.list_win)[1]
	if index >= 1 and index <= #state.tour.stops then return index end
	return nil
end

local function jump()
	local index = list_index()
	if not index then return end
	local on_jump = state.on_jump
	if on_jump then on_jump(index) end
	if state.list_win and vim.api.nvim_win_is_valid(state.list_win) then
		vim.api.nvim_set_current_win(state.list_win)
	end
end

local function close()
	M.close()
end

local function setup_keymaps()
	local opts = { buffer = state.list_buf, nowait = true, silent = true }
	vim.keymap.set("n", "<CR>", jump, opts)
	vim.keymap.set("n", "o", jump, opts)
	vim.keymap.set("n", "<Esc>", close, opts)
	vim.keymap.set("n", "q", close, opts)
end

local function setup_autocmds()
	state.augroup = vim.api.nvim_create_augroup("PiIdePeek", { clear = true })
	vim.api.nvim_create_autocmd("CursorMoved", {
		group = state.augroup, buffer = state.list_buf,
		callback = function()
			local index = list_index()
			if index then render_note(index) end
		end,
	})
	vim.api.nvim_create_autocmd("WinClosed", {
		group = state.augroup,
		callback = function()
			if not state.open then return end
			local alive = vim.api.nvim_win_is_valid(state.parent)
				and vim.api.nvim_win_is_valid(state.list_win)
				and vim.api.nvim_win_is_valid(state.note_win)
			if not alive then M.close() end
		end,
	})
end

local function open(win, tour, index)
	local note_cfg, list_cfg, height, buffer_line = layout(win, tour, index)

	local list_buf = vim.api.nvim_create_buf(false, true)
	vim.bo[list_buf].bufhidden = "wipe"
	vim.api.nvim_buf_set_lines(list_buf, 0, -1, false, list_text(tour))
	vim.bo[list_buf].modifiable = false

	local note_buf = vim.api.nvim_create_buf(false, true)
	vim.bo[note_buf].bufhidden = "wipe"

	state.list_buf, state.note_buf = list_buf, note_buf
	state.tour = tour

	local ok_note, note_win = pcall(vim.api.nvim_open_win, note_buf, false, note_cfg)
	if not ok_note then
		pcall(vim.api.nvim_buf_delete, list_buf, { force = true })
		pcall(vim.api.nvim_buf_delete, note_buf, { force = true })
		return false
	end
	local ok_list, list_win = pcall(vim.api.nvim_open_win, list_buf, true, list_cfg)
	if not ok_list then
		pcall(vim.api.nvim_win_close, note_win, true)
		pcall(vim.api.nvim_buf_delete, list_buf, { force = true })
		pcall(vim.api.nvim_buf_delete, note_buf, { force = true })
		return false
	end
	state.note_win, state.list_win = note_win, list_win

	vim.wo[list_win].wrap = false
	vim.wo[note_win].wrap = true
	vim.wo[list_win].winhl = LIST_WINHL
	vim.wo[note_win].winhl = NOTE_WINHL
	vim.wo[list_win].cursorline = true

	vim.api.nvim_win_set_cursor(list_win, { index, 0 })
	render_note(index)
	reserve(win, buffer_line, height)

	setup_keymaps()
	setup_autocmds()
	state.open = true
	return true
end

local function update(win, tour, index)
	state.tour = tour
	local note_cfg, list_cfg, height, buffer_line = layout(win, tour, index)
	pcall(vim.api.nvim_win_set_config, state.note_win, note_cfg)
	pcall(vim.api.nvim_win_set_config, state.list_win, list_cfg)
	vim.api.nvim_win_set_cursor(state.list_win, { index, 0 })
	render_note(index)
	reserve(win, buffer_line, height)
end

function M.show(win, tour, index, on_jump)
	local stop = tour.stops[index]
	if not stop then return false end
	local height, width = vim.api.nvim_win_get_height(win), vim.api.nvim_win_get_width(win)
	if height < 6 or width < 20 then return false end

	state.on_jump = on_jump

	if state.open and state.parent == win then
		update(win, tour, index)
		return true
	end

	if state.open then M.close() end
	state.parent = win
	return open(win, tour, index)
end

function M.close()
	if not state.open then
		clear_reserve()
		return
	end
	local current = vim.api.nvim_get_current_win()
	if current == state.list_win or current == state.note_win then
		if vim.api.nvim_win_is_valid(state.parent) then
			vim.api.nvim_set_current_win(state.parent)
		end
	end
	clear_reserve()
	if state.augroup then pcall(vim.api.nvim_del_augroup_by_id, state.augroup) end
	state.augroup = nil
	if state.list_win and vim.api.nvim_win_is_valid(state.list_win) then pcall(vim.api.nvim_win_close, state.list_win, true) end
	if state.note_win and vim.api.nvim_win_is_valid(state.note_win) then pcall(vim.api.nvim_win_close, state.note_win, true) end
	state.list_win, state.note_win = nil, nil
	state.list_buf, state.note_buf = nil, nil
	state.parent = nil
	state.tour = nil
	state.on_jump = nil
	state.open = false
end

function M.is_open()
	return state.open
end

function M.focus()
	if state.list_win and vim.api.nvim_win_is_valid(state.list_win) then
		vim.api.nvim_set_current_win(state.list_win)
	end
end

return M
