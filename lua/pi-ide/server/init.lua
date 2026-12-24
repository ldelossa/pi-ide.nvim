local M = {}

local logger = require("pi-ide.logger")
local tcp_server = require("pi-ide.server.tcp")
local tools = require("pi-ide.tools")

local MCP_PROTOCOL_VERSION = "2024-11-05"
local SERVER_NAME = "pi-ide-neovim"
local SERVER_VERSION = "0.6.0"

M.state = {
	server = nil,
	port = nil,
	ping_timer = nil,
	auth_token = nil,
	handlers = nil,
}

-- Long enough to finish typing a command such as `gd`, and shorter than Pi's
-- three-second limit for review requests.
local BLOCKED_GRACE_MS = 2000

-- Neovim runs scheduled callbacks only once it stops waiting for a key, for
-- example after `r` or at a hit-enter prompt. libuv timers still fire, so use
-- one to answer a stuck request. Drop it too: the client has moved on, and a
-- review must not open when the user finally presses a key.
local function dispatch(client, message)
	local done = false
	local timer = assert(vim.uv.new_timer())
	local function finish()
		done = true
		if not timer:is_closing() then
			timer:stop()
			timer:close()
		end
	end
	vim.schedule(function()
		if done then return end
		finish()
		M._handle_message(client, message)
	end)
	timer:start(BLOCKED_GRACE_MS, BLOCKED_GRACE_MS, function()
		if done or not vim.api.nvim_get_mode().blocking then return end
		local ok, request = pcall(vim.json.decode, message)
		if not ok or type(request) ~= "table" or not request.id or not request.method then
			-- Nobody is waiting for a reply. Leave it to the scheduled callback.
			timer:stop()
			return
		end
		finish()
		M.send_response(client, request.id, nil, {
			code = -32001,
			message = "Neovim is waiting for a key, so this request was not run. Press Esc in Neovim, then try again.",
			data = { reason = "editor_blocked", retryable = true },
		})
	end)
end

local function register_handlers()
	M.state.handlers = {
		["initialize"] = function(client)
			-- The client installs its message handler before sending initialize, so
			-- synchronize editor state here rather than from the raw socket
			-- on_connect callback. Send it before the initialize response so the
			-- client has applied the state when its connect call resolves.
			local current = require("pi-ide.selection").get_current()
			if current then M.send_notification(client, "selection_changed", current) end
			return {
				protocolVersion = MCP_PROTOCOL_VERSION,
				capabilities = { logging = vim.empty_dict(), tools = { listChanged = true } },
				serverInfo = { name = SERVER_NAME, version = SERVER_VERSION },
			}
		end,
		["notifications/initialized"] = function() end,
		["tools/list"] = function() return { tools = tools.get_tool_list() } end,
		["tools/call"] = function(client, params)
			local r = tools.handle_invoke(client, params)
			if r and r._deferred then return r end
			if r.error then return nil, r.error end
			if r.result then return r.result, nil end
			return nil, { code = -32603, message = "Internal error", data = "Tool handler returned unexpected format" }
		end,
	}
end

function M.start(opts)
	if M.state.server then return false, "Server already running" end

	M.state.auth_token = opts.auth_token
	register_handlers()

	local config = {
		host = "127.0.0.1",
		port_range = { min = 10000, max = 65535 },
	}
	local callbacks = {
		on_message = dispatch,
		on_connect = function(client)
			logger.debug("server", "client connected:", client.id)
		end,
		on_disconnect = function(client, code, reason)
			logger.debug("server", "client disconnected:", client.id, "(code:", code, ", reason:", reason or "N/A", ")")
			vim.schedule(function()
				require("pi-ide.diff").close_client(client.id)
				require("pi-ide.navigation").disconnect(client.id)
				require("pi-ide.code_review").disconnect(client.id)
				require("pi-ide.lsp").disconnect(client.id)
			end)
		end,
		on_error = function(error_msg) logger.error("server", "server error:", error_msg) end,
	}

	local server, err = tcp_server.create_server(config, callbacks, M.state.auth_token)
	if not server then return false, err or "Unknown server creation error" end

	M.state.server = server
	M.state.port = server.port
	M.state.ping_timer = tcp_server.start_ping_timer(server, 30000)

	return true, server.port
end

function M.stop()
	if not M.state.server then return false, "Server not running" end
	if M.state.ping_timer then
		M.state.ping_timer:stop()
		M.state.ping_timer:close()
		M.state.ping_timer = nil
	end
	require("pi-ide.navigation").disconnect()
	require("pi-ide.code_review").disconnect()
	require("pi-ide.lsp").disconnect()
	tcp_server.stop_server(M.state.server)
	_G.pi_ide_deferred_responses = {}
	M.state.server = nil
	M.state.port = nil
	M.state.auth_token = nil
	return true
end

function M._handle_message(client, message)
	local ok, parsed = pcall(vim.json.decode, message)
	if not ok then
		M.send_response(client, nil, nil, { code = -32700, message = "Parse error", data = "Invalid JSON" })
		return
	end
	if type(parsed) ~= "table" or parsed.jsonrpc ~= "2.0" then
		M.send_response(client, parsed and parsed.id, nil, {
			code = -32600, message = "Invalid Request", data = "Not a valid JSON-RPC 2.0 message",
		})
		return
	end
	if parsed.method == nil then return end
	if parsed.id then M._handle_request(client, parsed) else M._handle_notification(client, parsed) end
end

function M._handle_request(client, request)
	local method = request.method
	local params = request.params or {}
	local id = request.id

	local handler = M.state.handlers[method]
	if not handler then
		M.send_response(client, id, nil, {
			code = -32601, message = "Method not found", data = "Unknown method: " .. tostring(method),
		})
		return
	end

	local success, result, error_data = pcall(handler, client, params)
	if success then
		if result and result._deferred then
			if result.start then
				local replied = false
				result.start(function(reply)
					if replied then return end
					replied = true
					M.send_response(client, id, reply.result, reply.error)
				end)
				return
			end
			M._setup_deferred_response({
				client = result.client, id = id, coroutine = result.coroutine,
			})
			return
		end
		if error_data then
			M.send_response(client, id, nil, error_data)
		else
			M.send_response(client, id, result, nil)
		end
	else
		M.send_response(client, id, nil, { code = -32603, message = "Internal error", data = tostring(result) })
	end
end

function M._handle_notification(client, notification)
	local handler = M.state.handlers[notification.method]
	if handler then pcall(handler, client, notification.params or {}) end
end

function M._setup_deferred_response(info)
	local co = info.coroutine
	local response_sender = function(result)
		if result and result.content then
			M.send_response(info.client, info.id, result, nil)
		elseif result and result.error then
			M.send_response(info.client, info.id, nil, result.error)
		else
			M.send_response(info.client, info.id, nil, {
				code = -32603, message = "Internal error", data = "Deferred response had unexpected format",
			})
		end
	end
	_G.pi_ide_deferred_responses = _G.pi_ide_deferred_responses or {}
	_G.pi_ide_deferred_responses[tostring(co)] = response_sender
end

function M.send_response(client, id, result, error_data)
	if not M.state.server then return false end
	local response = { jsonrpc = "2.0", id = id }
	if error_data then response.error = error_data else response.result = result end
	tcp_server.send_to_client(M.state.server, client.id, vim.json.encode(response))
	return true
end

---Send a JSON-RPC notification to a single client (no id).
---@param client WebSocketClient The target client
---@param method string Method name
---@param params table|nil Parameters
---@return boolean success
function M.send_notification(client, method, params)
	if not M.state.server then return false end
	local message = { jsonrpc = "2.0", method = method, params = params or vim.empty_dict() }
	tcp_server.send_to_client(M.state.server, client.id, vim.json.encode(message))
	return true
end

function M.broadcast(method, params)
	if not M.state.server then return false end
	local message = { jsonrpc = "2.0", method = method, params = params or vim.empty_dict() }
	tcp_server.broadcast(M.state.server, vim.json.encode(message))
	return true
end

function M.get_status()
	if not M.state.server then return { running = false } end
	return {
		running = true,
		port = M.state.port,
		client_count = tcp_server.get_client_count(M.state.server),
	}
end

return M
