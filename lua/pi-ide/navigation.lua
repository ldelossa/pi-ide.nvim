local M = {}
local active

function M.active() return active ~= nil end
-- Stops in the active tour (for :PiWalk jump completion).
function M.total() return active and #active.stops or nil end
-- What stop N is, for the command-line hint.
function M.label(n)
	local stop = active and n and active.stops[n]
	if not stop then return nil end
	local note = stop.note:gsub('%s+', ' ')
	if #note > 60 then note = note:sub(1, 59) .. '…' end
	return ('%s:%d · %s'):format(vim.fn.fnamemodify(stop.path, ':t'), stop.line, note)
end
local peek = require("pi-ide.peek")
local selection = require("pi-ide.selection")
local owned = require("pi-ide.owned_buffers")

local function fail(message)
	error({ code = -32602, message = message })
end

local function positive(value)
	return type(value) == "number" and value >= 1 and value % 1 == 0
end

function M.find_buffer(path)
	local real = vim.uv.fs_realpath(path)
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" and not owned.is_virtual(buf) then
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

local function replaceable(buf)
	if owned.is_virtual(buf) then return false end
	-- Interactive and navigation views that a reveal must never repurpose.
	-- Start pages, dashboards, scratch buffers and normal file buffers (including
	-- unnamed ones) are all safe to replace, so this list is deliberately short.
	local PROTECTED_BUFTYPES = { terminal = true, quickfix = true, help = true, prompt = true }
	return not PROTECTED_BUFTYPES[vim.bo[buf].buftype]
end

local function window(target)
	local current = peek.source_window(vim.api.nvim_get_current_win())
	local function suitable(win)
		local config = vim.api.nvim_win_get_config(win)
		local buf = vim.api.nvim_win_get_buf(win)
		if config.relative ~= "" or config.external or vim.wo[win].diff or not replaceable(buf) then return false end
		if buf == target then return true end
		local hidden = vim.bo[buf].bufhidden
		local can_hide = hidden == "hide" or (hidden == "" and vim.o.hidden)
		return not vim.wo[win].winfixbuf and (not vim.bo[buf].modified or can_hide)
	end
	if suitable(current) then return current end
	for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
		if suitable(win) then return win end
	end
	-- Only interactive or navigation views are open. Open a fresh window and
	-- reveal there instead of clobbering a terminal, quickfix, help or prompt.
	local ok, err = pcall(vim.cmd, "split")
	if not ok then fail("No normal editor window is available" .. (err and (": " .. tostring(err)) or "")) end
	return vim.api.nvim_get_current_win()
end

local function reveal(stop)
	validate(stop)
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
	-- Validate the target before creating a fallback split.
	local win = window(buf)
	vim.api.nvim_win_set_buf(win, buf)
	vim.api.nvim_set_current_win(win)
	vim.api.nvim_win_set_cursor(win, { stop.line, col })
	vim.api.nvim_win_call(win, function() vim.cmd("normal! zv") end)
	return win
end

function M.reveal(stop)
	local win = reveal(stop)
	peek.close()
	selection.update()
	return win
end

-- A revision belongs to the owning connection, not the stop. It survives
-- replacement and end, so delayed operations cannot target a later tour.
local function publish(tour, origin, change)
	local client = tour.client
	local stop = tour.stops[tour.index]
	local state = { id = tour.id }
	if change == "end" then
		state.ended = true
	else
		state.title, state.index, state.total = tour.title, tour.index, #tour.stops
		state.path, state.line, state.column = stop.path, stop.line, stop.column
		state.note, state.noteShown, state.origin = stop.note, tour.note_shown, origin
	end
	if tour.sync then
		client.walk_revision = (client.walk_revision or 0) + 1
		state.revision, state.change = client.walk_revision, change
		state.peekVisible = change ~= "end" and peek.is_open()
		client.walk_state = state
	elseif change == "visibility" then
		return -- older Pi clients treat every notification as a visit
	end
	require("pi-ide.server.init").send_notification(client, "walkthrough_changed", state)
end

local function hidden(tour)
	if active == tour and tour.visible then
		tour.visible = false
		publish(tour, tour.dismiss_origin or "editor", "visibility")
	end
end

function M.dismiss(client)
	if client and (not active or client.id ~= active.client.id) then fail("No active walkthrough for this session") end
	if active then active.dismiss_origin = client and "pi" or "editor" end
	peek.close()
	if active then active.dismiss_origin = nil end
end

-- :PiWalk peek: hide the peek when it is open, show it otherwise.
function M.toggle_peek()
	if not active then fail("No active walkthrough for this session") end
	if peek.is_open() then M.dismiss() else M.peek() end
end

function M.matches(client, params, starting)
	if not starting and active and active.client.id ~= client.id then fail("No active walkthrough for this session") end
	if params.expectedRevision == nil then
		return not client.walk_revision
	end
	return params.expectedRevision == (client.walk_revision or 0)
		and (starting or (active ~= nil and params.id == active.id))
end

local jump

local function enter(tour, index, origin)
	local stop = tour.stops[index]
	local focused = vim.api.nvim_get_current_win()
	local in_peek = peek.source_window(focused) ~= focused
	local ok, win = pcall(reveal, stop)
	if not ok then
		local reason = type(win) == "table" and win.message or tostring(win)
		fail(("Stop %d: %s. Choose another stop explicitly with :PiWalk jump N."):format(index, reason))
	end
	active = tour
	-- A new stop starts without Pi's progress text.
	tour.index, tour.visible, tour.progress = index, false, nil
	local shown = false
	if tour.show_notes then
		shown = peek.show(win, tour, jump, hidden)
		if shown and in_peek and vim.api.nvim_win_is_valid(focused) then vim.api.nvim_set_current_win(focused) end
	else
		peek.close()
	end
	-- Publish the final source before Pi starts its next model request.
	selection.update()
	tour.note_shown, tour.visible = shown, shown
	publish(tour, origin, "visit")
end

jump = function(index, client)
	local tour = active
	if not tour or (client and client.id ~= tour.client.id) then fail("No active walkthrough for this session") end
	if not positive(index) or index < 1 or index > #tour.stops then fail("Stop index is out of range") end
	enter(tour, index, client and "pi" or "editor")
	return true
end

M.jump = jump

-- Ask Pi to expand or collapse its latest explanation card.
function M.more()
	local tour = active
	if not tour then fail("No active walkthrough for this session") end
	require("pi-ide.server.init").send_notification(tour.client, "code_review_explanation", { id = tour.id })
end

-- During a tour, keys.source_more (Alt-o) works from any window, unless the
-- user already maps that key globally.
local source_more
local function source_key(on)
	if on and not source_more then
		local key = require("pi-ide.peek_style").keys().source_more
		if key and vim.fn.maparg(key, "n") == "" then
			vim.keymap.set("n", key, function() pcall(M.more) end, { desc = "Pi walkthrough: more in Pi" })
			source_more = key
		end
	elseif not on and source_more then
		pcall(vim.keymap.del, "n", source_more)
		source_more = nil
	end
end

function M.explain()
	local tour = active
	if not tour then fail("No active walkthrough for this session") end
	require("pi-ide.server.init").send_notification(tour.client, "walkthrough_explain", {
		id = tour.id, index = tour.index, revision = tour.client.walk_revision,
	})
end

function M.peek(client)
	local tour = active
	if not tour or (client and client.id ~= tour.client.id) then fail("No active walkthrough for this session") end
	if not tour.show_notes then fail("This walkthrough has no editor notes") end
	local win = reveal(tour.stops[tour.index])
	local was_visible = tour.visible
	tour.visible = false
	local shown = peek.show(win, tour, jump, hidden)
	tour.visible = shown
	if shown then peek.focus() end
	selection.update()
	if was_visible ~= shown then publish(tour, client and "pi" or "editor", "visibility") end
	if not shown then return false end
	return true
end

function M.start(params, client)
	if active and active.client.id ~= client.id then fail("Another Pi session owns the active walkthrough") end
	if type(params.id) ~= "string" or params.id == "" or type(params.title) ~= "string" or params.title == ""
		or #params.title > 180 or type(params.stops) ~= "table" or not vim.islist(params.stops)
		or #params.stops < 1 or #params.stops > 100 or type(params.show_notes) ~= "boolean" then
		fail("Invalid walkthrough: expected a title and 1–100 stops")
	end
	for _, stop in ipairs(params.stops) do
		validate(stop)
		if type(stop.note) ~= "string" or stop.note == "" or #stop.note > 1000 or stop.note:find("%z") then
			fail("Each walkthrough stop needs a short note")
		end
	end
	enter({ id = params.id, title = params.title, stops = params.stops, show_notes = params.show_notes,
		client = client, sync = params.expectedRevision ~= nil }, 1, "pi")
	source_key(true)
end

function M.move(action, client)
	local tour = active
	if not tour or (client and client.id ~= tour.client.id) then fail("No active walkthrough for this session") end
	if action == "end" then
		active = nil
		source_key(false)
		M.dismiss()
		publish(tour, client and "pi" or "editor", "end")
		return true
	end
	if action ~= "next" and action ~= "back" then fail("Expected next, back, or end") end
	local index = tour.index + (action == "next" and 1 or -1)
	if index < 1 or index > #tour.stops then return false end
	enter(tour, index, client and "pi" or "editor")
	return true
end

-- Pi's progress for the current stop (what it is preparing, or a failure),
-- shown in the peek note header. Accepted only for the open stop.
function M.progress(client, params)
	local tour = active
	if not tour or not client or tour.client.id ~= client.id or tour.id ~= params.id or tour.index ~= params.index then return false end
	local text = params.progress
	assert(type(text) == 'string' and #text <= 120 and not text:find('[%c]'), 'Invalid walkthrough progress')
	tour.progress = text ~= '' and text or nil
	peek.refresh_header()
	return true
end

function M.disconnect(client_id)
	if not active or (client_id and active.client.id ~= client_id) then return end
	active = nil
	source_key(false)
	M.dismiss()
end

return M
