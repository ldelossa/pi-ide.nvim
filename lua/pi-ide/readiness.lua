-- Observe attached clients only. Never drain client.progress (shared with the
-- status line), replace handlers, or treat the end of one task as global readiness.
local M = {}
local status = setmetatable({}, { __mode = "k" })

-- Optional handler for clients advertising experimental.serverStatusNotification.
-- Users with an existing handler can call this from it instead of replacing it.
function M.server_status(err, params, ctx)
	if err or type(params) ~= "table" or type(params.quiescent) ~= "boolean" then return end
	local client = vim.lsp.get_client_by_id(ctx.client_id)
	if client then
		status[client] = { quiescent = params.quiescent, health = params.health }
	end
end

local function indexing_task(client)
	-- Neovim tracks active work-done tokens by title. Not all versions or
	-- custom progress handlers provide this map. Only recognize indexing work.
	local pending = client.progress and client.progress.pending
	if type(pending) ~= "table" then return end
	for _, title in pairs(pending) do
		if type(title) == "string" then
			local name = title:lower()
			if name:find("%f[%a]indexing%f[%A]") or name:find("%f[%a]index%f[%A]")
				or name:find("loading workspace", 1, true) or name:find("building crategraph", 1, true) then
				return vim.fn.strcharpart(title, 0, 120)
			end
		end
	end
end

function M.describe(client)
	local server = { id = client.id, name = client.name, readiness = "unknown" }
	if not client.initialized then
		server.readiness = "initializing"
		return server
	end
	local signal = status[client]
	server.progress = indexing_task(client)
	if server.progress or (signal and not signal.quiescent) then
		server.readiness = "indexing"
	elseif signal and signal.health == "ok" then
		server.readiness = "ready"
	end
	return server
end

return M
