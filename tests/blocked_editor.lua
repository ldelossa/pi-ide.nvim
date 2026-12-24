-- From the repository root:
-- nvim --headless -u NONE --cmd 'set runtimepath^=.' -l tests/blocked_editor.lua
local frame = require("pi-ide.server.frame")
local TOKEN = "blocked-editor-test"

local function check_equal(actual, expected, label)
	assert(actual == expected, ("%s: expected %s, got %s"):format(label, tostring(expected), tostring(actual)))
end

local editor = vim.fn.jobstart({
	vim.v.progpath, "--embed", "--headless", "-u", "NONE", "-i", "NONE",
	"--cmd", "set runtimepath^=" .. vim.fn.fnameescape(vim.fn.getcwd()),
}, { rpc = true })
local function lua(code, ...) return vim.rpcrequest(editor, "nvim_exec_lua", code, { ... }) end
local function press(keys)
	vim.rpcrequest(editor, "nvim_input", keys)
	vim.wait(200, function() return false end)
end
local function blocking() return vim.rpcrequest(editor, "nvim_get_mode").blocking end

local socket = assert(vim.uv.new_tcp())
local buffer, upgraded, replies = "", false, {}

local function connect(port)
	socket:connect("127.0.0.1", port, function(err)
		assert(not err, err)
		socket:read_start(function(_, data)
			buffer = buffer .. (data or "")
			if not upgraded then
				local _, last = buffer:find("\r\n\r\n", 1, true)
				if not last then return end
				upgraded = buffer:match("^HTTP/1.1 101") ~= nil
				buffer = buffer:sub(last + 1)
			end
			while true do
				local parsed, used = frame.parse_frame(buffer)
				if not parsed then return end
				buffer = buffer:sub(used + 1)
				if parsed.opcode == frame.OPCODE.TEXT then
					local message = vim.json.decode(parsed.payload)
					if message.id then replies[message.id] = message end
				end
			end
		end)
		socket:write(table.concat({
			"GET / HTTP/1.1", "Host: 127.0.0.1", "Upgrade: websocket", "Connection: Upgrade",
			"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version: 13",
			"X-Pi-Ide-Authorization: " .. TOKEN, "", "",
		}, "\r\n"))
	end)
	assert(vim.wait(2000, function() return upgraded end), "WebSocket handshake failed")
end

local function send(message)
	message.jsonrpc = "2.0"
	socket:write(frame.create_frame(frame.OPCODE.TEXT, vim.json.encode(message), true, true))
end
local function open_review(id)
	send({ id = id, method = "tools/call", params = { name = "openReview", arguments = {
		tab_name = id, old_file_path = "/tmp/" .. id, new_file_path = "/tmp/" .. id,
		old_file_contents = "old\n", new_file_contents = "new\n",
	} } })
end
local function reply(id, timeout)
	vim.wait(timeout, function() return replies[id] ~= nil end)
	return replies[id]
end
local function tabs() return lua("return #vim.api.nvim_list_tabpages()") end

local function run()
	connect(lua([[
		local server = require("pi-ide.server.init")
		local ok, port = server.start({ auth_token = ... })
		assert(ok, port)
		server.state.handlers["test/note"] = function() vim.g.noted = true end
		return port
	]], TOKEN))

	send({ id = "idle", method = "tools/list" })
	assert(assert(reply("idle", 1000), "no reply while idle").result, "idle request failed")
	print("requests run normally when the editor is idle")

	press("r")
	check_equal(blocking(), true, "editor waits for a key")
	send({ id = "brief", method = "tools/list" })
	check_equal(reply("brief", 500), nil, "reply before the grace period")
	press("<Esc>")
	assert(assert(reply("brief", 1000), "no reply after a short wait").result, "short wait failed the request")
	print("a request survives a half-typed command")

	press("r")
	send({ method = "test/note" })
	open_review("dropped")
	local dropped = assert(reply("dropped", 2900), "no reply within Pi's three-second limit")
	check_equal(blocking(), true, "editor still waits for a key")
	check_equal(dropped.error.code, -32001, "error code")
	check_equal(dropped.error.data.reason, "editor_blocked", "error reason")
	assert(dropped.error.message:find("Press Esc", 1, true), "error does not say what to do")
	print("a stuck request is answered while the editor is blocked")

	press("<Esc>")
	check_equal(blocking(), false, "editor accepts input again")
	check_equal(tabs(), 1, "tabs after the key press")
	check_equal(lua("return vim.g.noted"), true, "notification delivered after the key press")
	print("the dropped review does not open later, and notifications are kept")

	open_review("retried")
	assert(assert(reply("retried", 1000), "no reply to the retry").result, "retry failed")
	check_equal(tabs(), 2, "tabs after the retry")
	print("a retry opens the review once")

	lua([[vim.uv.new_timer():start(100, 0, vim.schedule_wrap(function() vim.uv.sleep(2600) end))]])
	vim.wait(300, function() return false end)
	send({ id = "busy", method = "tools/list" })
	assert(assert(reply("busy", 5000), "no reply from a busy editor").result, "busy editor was reported as blocked")
	print("a busy editor still runs the request")
end

local ok, err = xpcall(run, debug.traceback)
socket:close()
vim.fn.jobstop(editor)
assert(ok, err)
