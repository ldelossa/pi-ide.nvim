local M = {}
local find_buffer = require("pi-ide.navigation").find_buffer
local describe = require("pi-ide.readiness").describe
local prefix = require("pi-ide.text").prefix
local targets = require("pi-ide.navigation_targets")

local ERR = -32602
local TIMEOUT_MS = 4500
local MAX_RESULT = 48000
local MAX_SOURCE = 1024 * 1024
local actions = {}
local serial = 0

local function fail(message)
	error({ code = ERR, message = message })
end

-- Accept typed operations, not arbitrary methods/params or client handlers.
local definitions = {
	definition = { "textDocument/definition", "position" },
	declaration = { "textDocument/declaration", "position" },
	type_definition = { "textDocument/typeDefinition", "position" },
	implementation = { "textDocument/implementation", "position" },
	references = { "textDocument/references", "position" },
	hover = { "textDocument/hover", "position" },
	document_highlights = { "textDocument/documentHighlight", "position" },
	document_symbols = { "textDocument/documentSymbol", "document" },
	workspace_symbols = { "workspace/symbol", "workspace" },
	incoming_calls = { "textDocument/prepareCallHierarchy", "position", "callHierarchy/incomingCalls" },
	outgoing_calls = { "textDocument/prepareCallHierarchy", "position", "callHierarchy/outgoingCalls" },
	supertypes = { "textDocument/prepareTypeHierarchy", "position", "typeHierarchy/supertypes" },
	subtypes = { "textDocument/prepareTypeHierarchy", "position", "typeHierarchy/subtypes" },
	completion = { "textDocument/completion", "position" },
	signature_help = { "textDocument/signatureHelp", "position" },
	prepare_rename = { "textDocument/prepareRename", "position" },
	rename = { "textDocument/rename", "position" },
	code_actions = { "textDocument/codeAction", "range" },
	stage_code_action = { "textDocument/codeAction", "document" },
	format = { "textDocument/formatting", "document" },
	range_format = { "textDocument/rangeFormatting", "range" },
}

function M.operations()
	local names = vim.tbl_keys(definitions)
	names[#names + 1] = "servers"
	table.sort(names)
	return names
end

local function positive(n)
	return type(n) == "number" and n >= 1 and n % 1 == 0
end

local function position(buf, line, column, encoding)
	if not positive(line) or not positive(column) then fail("Expected 1-based line and UTF-8 byte column") end
	local text = vim.api.nvim_buf_get_lines(buf, line - 1, line, false)[1]
	if not text or column > #text + 1 then fail("Position is outside the current buffer") end
	local b = text:byte(column)
	if b and b >= 128 and b < 192 then fail("Position is inside a UTF-8 character") end
	return { line = line - 1, character = vim.str_utfindex(text, encoding, column - 1, true) }
end

local function make_range(buf, input, encoding)
	local start = position(buf, input.line, input.column, encoding)
	local finish = position(buf, input.end_line or input.line, input.end_column or input.column, encoding)
	if finish.line < start.line or (finish.line == start.line and finish.character < start.character) then
		fail("Range end precedes its start")
	end
	return { start = start, ["end"] = finish }
end

local function server_list(buf)
	-- Include clients between buffer attachment and the initialize reply.
	local servers = vim.lsp.get_clients({ bufnr = buf, _uninitialized = true })
	table.sort(servers, function(a, b) return a.id < b.id end)
	return servers
end

local function choose_server(servers, method, buf, id)
	local matches, labels, starting = {}, {}, {}
	for _, client in ipairs(servers) do
		if not client.initialized then
			if client.id == id then return client end
			starting[#starting + 1] = client
		elseif client:supports_method(method, buf) then
			if client.id == id then return client end
			matches[#matches + 1] = client
			labels[#labels + 1] = client.name .. " (" .. client.id .. ")"
		end
	end
	if id ~= nil then fail("Server " .. tostring(id) .. " is not attached or does not support " .. method) end
	if #matches == 1 then return matches[1] end
	if #matches == 0 then
		if #starting == 1 then return starting[1] end
		if #starting > 1 then fail("Multiple servers initializing; use lsp_servers and specify server_id") end
		fail("No attached language server supports " .. method)
	end
	fail("Multiple servers support " .. method .. "; specify server_id: " .. table.concat(labels, ", "))
end

local function source_snapshot(path, buf)
	if vim.bo[buf].modified then fail("The source buffer has unsaved changes; save it yourself before staging an LSP edit") end
	local stat = vim.uv.fs_stat(path)
	if not stat or stat.type ~= "file" or stat.size > MAX_SOURCE then fail("LSP review needs a regular saved file of at most 1 MiB") end
	local fd = vim.uv.fs_open(path, "r", 438)
	if not fd then fail("Could not read the saved source for LSP review") end
	local text = vim.uv.fs_read(fd, MAX_SOURCE + 1, 0)
	vim.uv.fs_close(fd)
	if not text or #text > MAX_SOURCE or text:find("%z") then fail("LSP review needs UTF-8 source text of at most 1 MiB") end
	local encoding = vim.bo[buf].fileencoding
	if (encoding ~= "" and encoding ~= "utf-8") or vim.bo[buf].fileformat == "mac" then
		fail("LSP review supports UTF-8 source with LF or CRLF line endings")
	end
	local newline = vim.bo[buf].fileformat == "dos" and "\r\n" or "\n"
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	local visible = table.concat(lines, newline)
	if vim.bo[buf].eol and not (#lines == 1 and lines[1] == "" and text == "") then visible = visible .. newline end
	if vim.bo[buf].bomb then visible = "\239\187\191" .. visible end
	if visible ~= text then fail("Buffer and disk differ; reload or save the source before staging an LSP edit") end
	return vim.fn.sha256(text)
end

local function version(buf)
	return vim.lsp.util.buf_versions and vim.lsp.util.buf_versions[buf]
end

local function reviewable(value, method, path, buf, snapshot)
	if value == nil or value == vim.NIL then return { status = "no_edit" } end
	if type(value) ~= "table" then fail("Language server returned an invalid edit") end
	local files = {}
	if method == "format" or method == "range_format" then
		files[1] = { uri = vim.uri_from_fname(path), edits = value }
	else
		-- Resource operations are never interpreted as text edits.
		if value.documentChanges then
			if value.changes and next(value.changes) then fail("Workspace edit contains both changes and documentChanges") end
			if type(value.documentChanges) ~= "table" then fail("Invalid documentChanges") end
			for _, change in ipairs(value.documentChanges) do
				if type(change) ~= "table" or change.kind or type(change.textDocument) ~= "table" then
					return { status = "inspect_only", reason = "File create/delete/move operations are not supported", edit = value }
				end
				files[#files + 1] = { uri = change.textDocument.uri, version = change.textDocument.version, edits = change.edits }
			end
		elseif value.changes then
			if type(value.changes) ~= "table" then fail("Invalid workspace edit changes") end
			for uri, edits in pairs(value.changes) do files[#files + 1] = { uri = uri, edits = edits } end
		end
	end
	if #files == 0 then return { status = "no_edit" } end
	if #files > 1 then
		return { status = "inspect_only", reason = "Multi-file edits require batch review and will not be applied", edit = value }
	end
	local file = files[1]
	if type(file.uri) ~= "string" or not vim.startswith(file.uri, "file://") or
		vim.uv.fs_realpath(vim.uri_to_fname(file.uri)) ~= vim.uv.fs_realpath(path) then
		return { status = "inspect_only", reason = "Edits outside the requested source file are not staged", edit = value }
	end
	if file.version ~= nil and file.version ~= vim.NIL and file.version ~= version(buf) then fail("The language-server edit is for a stale document version") end
	if type(file.edits) ~= "table" or not vim.islist(file.edits) then fail("Invalid language-server text edits") end
	if #file.edits == 0 then return { status = "no_edit" } end
	if snapshot ~= source_snapshot(path, buf) then fail("The saved source changed during the language-server request") end
	return { status = "stage", path = path, sha256 = snapshot, edits = file.edits, changeAnnotations = value.changeAnnotations }
end

local function diagnostics(client, buf, range, encoding)
	local out = {}
	for _, namespace in ipairs({ vim.lsp.diagnostic.get_namespace(client.id, false), vim.lsp.diagnostic.get_namespace(client.id, true) }) do
		for _, d in ipairs(vim.diagnostic.get(buf, { namespace = namespace })) do
			if #out >= 100 then break end
			if d.lnum <= range["end"].line and (d.end_lnum or d.lnum) >= range.start.line then
				local raw = d.user_data and d.user_data.lsp
				if raw and raw.range and raw.message then
					out[#out + 1] = raw
				else
					local ok, lsp_range = pcall(make_range, buf, {
						line = d.lnum + 1, column = d.col + 1,
						end_line = (d.end_lnum or d.lnum) + 1, end_column = (d.end_col or d.col) + 1,
					}, encoding)
					if ok then out[#out + 1] = { range = lsp_range, message = d.message, severity = d.severity, source = d.source, code = d.code } end
				end
			end
		end
	end
	return out
end

function M.disconnect(owner)
	if owner then actions[owner] = nil else actions = {} end
end

local function remember(owner, buf, client, tick, value)
	local out, key = {}, {}
	-- Keep one result set per connection; ids are intentionally short-lived.
	actions[owner] = key
	local count = #value
	for i = 1, math.min(count, 60) do
		local action = value[i]
		if type(action) == "table" and type(action.title) == "string" then
			local item = { title = prefix(action.title, 300), kind = action.kind, isPreferred = action.isPreferred }
			if action.disabled then item.unavailable = "Disabled by the language server"
			elseif action.command then item.unavailable = "Server commands are not executed"
			elseif not action.edit and not client:supports_method("codeAction/resolve", buf) then item.unavailable = "No reviewable edit"
			else
				serial = serial + 1
				item.id = tostring(serial)
				key[item.id] = { action = action, buf = buf, server_id = client.id, tick = tick, expires = vim.uv.now() + 120000 }
			end
			out[#out + 1] = item
		end
	end
	return { actions = out, truncated = count > 60 }
end

local function shape(result, encoding, server, incomplete, operation, source_uri)
	local out = { server = server, positionEncoding = encoding, result = result }
	if incomplete then out.retryable = true end
	local function encode()
		local raw = vim.json.encode(out)
		if #raw > MAX_RESULT then return nil end
		-- Normalize only the final, bounded result. Keep edits and the raw
		-- response independent of optional target lookup failures.
		if not operation then return raw end
		local ok = pcall(targets.attach, out, operation, source_uri, MAX_RESULT - #raw)
		if not ok or not (out.navigationTargets or out.navigationTargetsTruncated) then return raw end
		local enriched = vim.json.encode(out)
		return #enriched <= MAX_RESULT and enriched or raw
	end
	local text = encode()
	if text then return text end
	local list = type(result) == "table" and (vim.islist(result) and result or result.items)
	if type(list) == "table" and vim.islist(list) and #list > 0 then
		local size = #list
		for _, fraction in ipairs({ 2, 4, 8, 16, 32, 64, size }) do
			local partial = vim.list_slice(list, 1, math.max(1, math.floor(size / fraction)))
			out.truncated, out.result = true, partial
			if list ~= result then
				out.result = vim.tbl_extend("force", result, { items = partial })
			end
			text = encode()
			if text then return text end
		end
	end
	-- Never truncate a stageable edit. A partial edit must not be applied.
	fail("Language-server response is too large; narrow the query or format a smaller range")
end

function M.invoke(input, owner, done)
	if type(input.path) ~= "string" or input.path == "" or input.path:find("%z") or vim.fn.fnamemodify(input.path, ":p") ~= input.path then
		fail("Expected an absolute normalized source path")
	end
	local buf = find_buffer(input.path)
	if not buf then fail("Open the source file in the editor first so an LSP client can attach") end
	local servers = server_list(buf)
	if input.operation == "servers" then
		local result = {}
		for _, server in ipairs(servers) do
			local methods = {}
			if server.initialized then
				for op, def in pairs(definitions) do
					if server:supports_method(def[1], buf) then methods[#methods + 1] = op end
				end
			end
			table.sort(methods)
			local entry = describe(server)
			entry.operations = methods
			result[#result + 1] = entry
		end
		done(vim.json.encode({ result = result }))
		return
	end
	local operation = input.operation
	local def = definitions[operation]
	if not def then fail("Unsupported LSP operation") end
	local selected
	if operation == "stage_code_action" then
		local key = actions[owner] or {}
		selected = key[input.action_id]
		if not selected or selected.buf ~= buf or selected.tick ~= vim.api.nvim_buf_get_changedtick(buf) or selected.expires < vim.uv.now() then
			fail("Code action is stale or unavailable; list code actions again")
		end
		if input.server_id and input.server_id ~= selected.server_id then fail("Code action belongs to a different server") end
	end
	local client = choose_server(servers, def[1], buf, selected and selected.server_id or input.server_id)
	local initial = describe(client)
	local editing = operation == "rename" or operation == "format" or operation == "range_format" or selected ~= nil
	local function busy_reply(server, message)
		return vim.json.encode({ server = server, result = vim.NIL, retryable = true, message = message })
	end
	if not client.initialized or (initial.readiness == "indexing" and (editing or operation == "code_actions")) then
		done(busy_reply(initial, "Server busy; request not sent. Nothing staged."))
		return
	end
	local encoding = client.offset_encoding or "utf-16"
	local tick = vim.api.nvim_buf_get_changedtick(buf)
	local snapshot = editing and source_snapshot(input.path, buf)
	local source_uri = vim.uri_from_bufnr(buf)
	local params = { textDocument = { uri = source_uri } }
	if def[2] == "position" then params.position = position(buf, input.line, input.column, encoding) end
	if def[2] == "range" then params.range = make_range(buf, input, encoding) end
	if def[2] == "workspace" then
		if type(input.query) ~= "string" or #input.query > 300 then fail("Supply a workspace symbol query of at most 300 bytes") end
		params = { query = input.query }
	end
	if operation == "references" then params.context = { includeDeclaration = input.include_declaration ~= false } end
	if operation == "rename" then
		if type(input.new_name) ~= "string" or input.new_name == "" or #input.new_name > 300 or input.new_name:find("%c") then fail("Supply a valid new name") end
		params.newName = input.new_name
	end
	if operation == "format" or operation == "range_format" then
		params.options = { tabSize = vim.bo[buf].shiftwidth > 0 and vim.bo[buf].shiftwidth or vim.bo[buf].tabstop, insertSpaces = vim.bo[buf].expandtab }
	end
	if operation == "code_actions" then params.context = { diagnostics = diagnostics(client, buf, params.range, encoding) } end

	local finished, timer, pending = false, nil, nil
	local function finish(ok, value)
		if finished then return end
		finished = true
		if timer and not timer:is_closing() then timer:stop(); timer:close() end
		if not ok and pending then pcall(client.cancel_request, client, pending) end
		if ok then done(value) else
			done(nil, type(value) == "table" and value or { code = ERR, message = tostring(value) })
		end
	end
	local function safely(fn, ...)
		local ok, error_data = pcall(fn, ...)
		if not ok then finish(false, error_data) end
	end
	local function ensure_current()
		if not vim.api.nvim_buf_is_loaded(buf) or vim.api.nvim_buf_get_changedtick(buf) ~= tick then
			fail("The buffer changed during the language-server request; retry against the current version")
		end
	end
	local function send(method, arguments, on_result)
		local queued, id = client:request(method, arguments, vim.schedule_wrap(function(err, value)
			if finished then return end
			pending = nil
			safely(function()
				ensure_current()
				local current = describe(client)
				local busy = initial.readiness == "indexing" or current.readiness == "indexing"
				if err then
					local message = tostring(err.message or err)
					if busy and message:find("No references found at position", 1, true) then
						finish(true, busy_reply(current, message))
					else
						finish(false, "Language server: " .. message)
					end
					return
				end
				if busy and (editing or operation == "code_actions") then
					finish(true, busy_reply(current, "Indexing during request; discarded potentially incomplete edits."))
					return
				end
				on_result(value)
			end)
		end), buf)
		if not queued then fail("Language server did not accept " .. method) end
		pending = id
	end
	local function deliver(value)
		local current = describe(client)
		finish(true, shape(value == nil and vim.NIL or value, encoding, current,
			initial.readiness == "indexing" or current.readiness == "indexing", not editing and operation or nil, source_uri))
	end
	local function deliver_edit(edit)
		deliver(reviewable(edit, operation, input.path, buf, snapshot))
	end
	timer = vim.defer_fn(function()
		finish(false, { code = -32001, message = "Language-server request timed out",
			data = { reason = "timeout", retryable = true, server = describe(client) } })
	end, TIMEOUT_MS)
	safely(function()
		if selected then
			local function propose(action)
				if type(action) ~= "table" or action.command or action.disabled then fail("This code action cannot be applied as a reviewable text edit") end
				deliver_edit(action.edit)
			end
			if selected.action.edit then propose(selected.action) else send("codeAction/resolve", selected.action, propose) end
		elseif def[3] then
			send(def[1], params, function(items)
				if type(items) ~= "table" or #items == 0 then deliver({}); return end
				if #items > 1 and not input.item then
					local candidates = {}
					for i = 1, math.min(#items, 40) do
						local node = items[i]
						candidates[i] = { item = i, name = node.name, detail = node.detail, uri = node.uri, selectionRange = node.selectionRange }
					end
					deliver({ candidates = candidates, selectionRequired = true }); return
				end
				local item = items[input.item or 1]
				if not item then fail("Hierarchy item index is out of range") end
				if operation == "outgoing_calls" then source_uri = item.uri end
				send(def[3], { item = item }, deliver)
			end)
		elseif operation == "code_actions" then
			send(def[1], params, function(value) deliver(remember(owner, buf, client, tick, type(value) == "table" and value or {})) end)
		else
			send(def[1], params, editing and deliver_edit or deliver)
		end
	end)
end

return M
