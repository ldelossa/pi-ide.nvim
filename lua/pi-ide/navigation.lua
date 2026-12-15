local M = {}
local active, popup

local function fail(message)
	error({ code = -32602, message = message })
end

local function positive(value)
	return type(value) == "number" and value >= 1 and value % 1 == 0
end

function M.find_buffer(path)
	local real = vim.uv.fs_realpath(path)
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" then
			local name = vim.api.nvim_buf_get_name(buf)
			if name == path or (real and vim.uv.fs_realpath(name) == real) then return buf end
		end
	end
end

local function validate(stop)
	if type(stop) ~= "table" or type(stop.path) ~= "string" or stop.path == "" or stop.path:find("%z")
		or not positive(stop.line) or (stop.column ~= nil and not positive(stop.column)) then
		fail("Expected an absolute file path and 1-based line and optional byte column")
	end
	if vim.fn.fnamemodify(stop.path, ":p") ~= stop.path then fail("Expected an absolute, normalized path") end
end

local function window()
	local current = vim.api.nvim_get_current_win()
	local function suitable(win)
		local config = vim.api.nvim_win_get_config(win)
		return config.relative == "" and not config.external and not vim.wo[win].diff
			and vim.bo[vim.api.nvim_win_get_buf(win)].buftype == ""
	end
	if suitable(current) then return current end
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		if suitable(win) then return win end
	end
	fail("No normal editor window is available")
end

function M.reveal(stop)
	validate(stop)
	local win = window()
	local buf = M.find_buffer(stop.path)
	if not buf then
		if vim.fn.filereadable(stop.path) ~= 1 then fail("No readable file: " .. stop.path) end
		buf = vim.fn.bufadd(stop.path)
		vim.fn.bufload(buf)
	end
	local line = vim.api.nvim_buf_get_lines(buf, stop.line - 1, stop.line, false)[1]
	if line == nil then fail("Line is outside the buffer: " .. stop.path .. ":" .. stop.line) end
	local col = math.min((stop.column or 1) - 1, #line)
	while col > 0 and col < #line do
		local byte = line:byte(col + 1)
		if byte < 128 or byte >= 192 then break end
		col = col - 1
	end
	vim.api.nvim_win_set_buf(win, buf)
	vim.api.nvim_set_current_win(win)
	vim.api.nvim_win_set_cursor(win, { stop.line, col })
	vim.api.nvim_win_call(win, function() vim.cmd("normal! zv") end)
	return win
end

function M.dismiss()
	if popup and vim.api.nvim_win_is_valid(popup) then pcall(vim.api.nvim_win_close, popup, true) end
	popup = nil
end

local function show_note(win, stop, index, total)
	local width = math.min(64, vim.api.nvim_win_get_width(win) - 4)
	if width < 20 or vim.api.nvim_win_get_height(win) < 5 then return false end
	local lines = { ("Stop %d/%d · :PiWalkNext / :PiWalkPrev"):format(index, total) }
	local height = math.max(1, math.ceil(vim.fn.strdisplaywidth(lines[1]) / width))
	for _, line in ipairs(vim.split(stop.note, "\n", { plain = true })) do
		lines[#lines + 1] = line
		height = height + math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / width))
	end
	if height > math.min(10, vim.api.nvim_win_get_height(win) - 3) then return false end
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	local ok, result = pcall(vim.api.nvim_open_win, buf, false, {
		relative = "win", win = win, bufpos = { stop.line - 1, 0 }, row = 1, col = 1,
		width = width, height = height, focusable = false, style = "minimal", border = "rounded",
	})
	if not ok then
		pcall(vim.api.nvim_buf_delete, buf, { force = true })
		return false
	end
	popup = result
	vim.wo[popup].wrap = true
	return true
end

local function notify(tour, state)
	require("pi-ide.server.init").send_notification(tour.client, "walkthrough_changed", state)
end

local function enter(tour, index)
	local stop = tour.stops[index]
	local win = M.reveal(stop)
	M.dismiss()
	active = tour
	tour.index = index
	local shown = false
	if tour.show_notes then
		local ok, result = pcall(show_note, win, stop, index, #tour.stops)
		shown = ok and result == true
	end
	notify(tour, {
		id = tour.id, title = tour.title, index = index, total = #tour.stops,
		path = stop.path, line = stop.line, column = stop.column, note = stop.note, noteShown = shown,
	})
end

function M.start(params, client)
	if active and active.client.id ~= client.id then fail("Another Pi session owns the active walkthrough") end
	if type(params.id) ~= "string" or params.id == "" or type(params.title) ~= "string" or params.title == ""
		or #params.title > 180 or type(params.stops) ~= "table" or not vim.islist(params.stops)
		or #params.stops < 1 or #params.stops > 20 or type(params.show_notes) ~= "boolean" then
		fail("Invalid walkthrough: expected a title and 1–20 stops")
	end
	for _, stop in ipairs(params.stops) do
		validate(stop)
		if type(stop.note) ~= "string" or stop.note == "" or #stop.note > 1000 or stop.note:find("%z") then
			fail("Each walkthrough stop needs a short note")
		end
	end
	enter({ id = params.id, title = params.title, stops = params.stops, show_notes = params.show_notes, client = client }, 1)
end

function M.move(action, client)
	local tour = active
	if not tour or (client and client.id ~= tour.client.id) then fail("No active walkthrough for this session") end
	if action == "end" then
		active = nil
		M.dismiss()
		notify(tour, { id = tour.id, ended = true })
		return true
	end
	if action ~= "next" and action ~= "back" then fail("Expected next, back, or end") end
	local index = tour.index + (action == "next" and 1 or -1)
	if index < 1 or index > #tour.stops then return false end
	enter(tour, index)
	return true
end

function M.disconnect(client_id)
	if not active or (client_id and active.client.id ~= client_id) then return end
	active = nil
	M.dismiss()
end

return M
