local M = {}

local diff = require("pi-ide.diff")
local buffer_text = require("pi-ide.text")
local owned = require("pi-ide.owned_buffers")

local ERR_INVALID_PARAMS = -32602
local ERR_METHOD_NOT_FOUND = -32601
local ERR_INTERNAL = -32000

local function input_schema(properties, required)
	return {
		type = "object",
		properties = properties,
		required = required,
		additionalProperties = false,
		["$schema"] = "http://json-schema.org/draft-07/schema#",
	}
end

local function require_params(params, keys)
	for _, key in ipairs(keys) do
		if type(params[key]) ~= "string" then
			error({ code = ERR_INVALID_PARAMS, message = "Expected a string for parameter: " .. key })
		end
	end
end

local function uri_to_bufnr(uri)
	if not uri or uri == "" then return nil end
	local path = vim.uri_to_fname(uri)
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) and not owned.is_virtual(buf) and vim.api.nvim_buf_get_name(buf) == path then
			return buf
		end
	end
	return nil
end

local function bufnr_to_uri(bufnr)
	if owned.is_virtual(bufnr) then return nil end
	local name = vim.api.nvim_buf_get_name(bufnr)
	if name == "" then return nil end
	return vim.uri_from_fname(name)
end

local tools = {}

local diff_properties = {
	old_file_path = { type = "string", description = "Path to existing file" },
	new_file_path = { type = "string", description = "Path for the proposed file" },
	new_file_contents = { type = "string", description = "Contents for the proposed version" },
	tab_name = { type = "string", description = "Stable identifier for this diff" },
}
local diff_required = { "old_file_path", "new_file_path", "new_file_contents", "tab_name" }
local review_properties = vim.tbl_extend("error", diff_properties, {
	old_file_contents = { type = "string", description = "Snapshot for the original pane" },
	allow_replan = { type = "boolean", description = "Caller can park the versioned draft on request" },
	refresh_after_save = { type = "boolean", description = "Client will acknowledge successful disk writes with refreshReview" },
})
local review_required = vim.list_extend(vim.deepcopy(diff_required), { "old_file_contents" })

local function marker(...)
	local content = {}
	for _, text in ipairs({ ... }) do content[#content + 1] = { type = "text", text = text } end
	return { content = content }
end

tools["openDiff"] = {
	schema = {
		description = "Open a diff view comparing existing file content with proposed content. Blocks until user saves (accept) or closes (reject).",
		inputSchema = input_schema(diff_properties, diff_required),
	},
	requires_coroutine = true,
	handler = function(params, client)
		require_params(params, diff_required)
		local co, is_main = coroutine.running()
		if not co or is_main then
			error({ code = ERR_INTERNAL, message = "openDiff must run in coroutine context" })
		end
		local ok, result = pcall(diff.open_blocking, params, client.id)
		if not ok then
			if type(result) == "table" and result.code then error(result) end
			error({ code = ERR_INTERNAL, message = "Error opening diff", data = tostring(result) })
		end
		return result
	end,
}

tools["openReview"] = {
	schema = {
		description = "Open a staged diff and return immediately. The decision is sent separately in review_resolved.",
		inputSchema = input_schema(review_properties, review_required),
	},
	handler = function(params, client)
		require_params(params, review_required)
		local revision = diff.open(params, client.id, function(status, text)
			if status == "REPLAN_REQUEST" then
				require("pi-ide.server.init").send_notification(client, "review_replan", { tab_name = params.tab_name })
				return
			end
			local payload = { tab_name = params.tab_name, status = status }
			if status == "FILE_SAVED" then payload.text = text end
			vim.schedule(function() require("pi-ide.server.init").send_notification(client, "review_resolved", payload) end)
		end, true)
		return marker("DIFF_OPENED", revision)
	end,
}

tools.parkReview = {
	schema = {
		description = "Close the caller's draft only if its version matches Pi's snapshot, without approving or rejecting it.",
		inputSchema = input_schema({ tab_name = diff_properties.tab_name, expected_revision = { type = "string" } },
			{ "tab_name", "expected_revision" }),
	},
	handler = function(params, client)
		require_params(params, { "tab_name", "expected_revision" })
		return marker(diff.park(params.tab_name, client.id, params.expected_revision))
	end,
}

tools.refreshReview = {
	schema = {
		description = "After a successful save, refresh the clean source of this connection's accepted review.",
		inputSchema = input_schema({ tab_name = diff_properties.tab_name }, { "tab_name" }),
	},
	handler = function(params, client)
		require_params(params, { "tab_name" })
		return marker(diff.refresh(params.tab_name, client.id))
	end,
}

tools["getReviewDraft"] = {
	schema = {
		description = "Read the current review draft, including unsaved editor edits, and its revision token.",
		inputSchema = input_schema({ tab_name = diff_properties.tab_name }, { "tab_name" }),
	},
	handler = function(params, client)
		require_params(params, { "tab_name" })
		local revision, text = diff.get_draft(params.tab_name, client.id)
		return marker("DIFF_DRAFT", revision, text)
	end,
}

tools["updateDiff"] = {
	schema = {
		description = "Replace the proposal in place if its revision is still current.",
		inputSchema = input_schema({
			tab_name = diff_properties.tab_name,
			new_file_contents = diff_properties.new_file_contents,
			expected_revision = { type = "string", description = "Opaque revision returned by the editor" },
		}, { "tab_name", "new_file_contents" }),
	},
	handler = function(params, client)
		require_params(params, { "tab_name", "new_file_contents" })
		if params.expected_revision ~= nil then require_params(params, { "expected_revision" }) end
		local status, revision = diff.update(params.tab_name, params.new_file_contents, client.id, params.expected_revision)
		return marker(status, revision)
	end,
}

tools["close_tab"] = {
	schema = {
		description = "Close a diff tab previously opened with openDiff. No-op if the tab is already closed.",
		inputSchema = input_schema({
			tab_name = { type = "string", description = "Identifier of the diff tab to close" },
		}, { "tab_name" }),
	},
	handler = function(params, client)
		require_params(params, { "tab_name" })
		diff.close_tab(params.tab_name, client.id)
		return marker("TAB_CLOSED")
	end,
}

local SEVERITY_NAMES = { "Error", "Warning", "Information", "Hint" }

local function diagnostics_for_buf(bufnr)
	local items = {}
	for _, d in ipairs(vim.diagnostic.get(bufnr)) do
		items[#items + 1] = {
			severity = SEVERITY_NAMES[d.severity] or "Unknown",
			message = d.message,
			source = d.source,
			code = d.code,
			range = {
				start = { line = d.lnum, character = d.col },
				["end"] = { line = d.end_lnum or d.lnum, character = d.end_col or d.col },
			},
		}
	end
	return items
end

tools["getDiagnostics"] = {
	schema = {
		description = "Get LSP diagnostics. If `uri` is given, returns diagnostics for that file only; otherwise returns diagnostics for all loaded buffers.",
		inputSchema = input_schema({
			uri = { type = "string", description = "File URI (file://...) to filter. Omit for workspace-wide diagnostics." },
		}),
	},
	handler = function(params)
		local out = vim.empty_dict()
		if params.uri then
			local bufnr = uri_to_bufnr(params.uri)
			out[params.uri] = bufnr and diagnostics_for_buf(bufnr) or {}
		else
			for _, buf in ipairs(vim.api.nvim_list_bufs()) do
				if vim.api.nvim_buf_is_loaded(buf) then
					local uri = bufnr_to_uri(buf)
					if uri then
						local items = diagnostics_for_buf(buf)
						if #items > 0 then out[uri] = items end
					end
				end
			end
		end
		return { content = { { type = "text", text = vim.json.encode(out) } } }
	end,
}

tools["getOpenEditorTabs"] = {
	schema = {
		description = "List buffers visible in the current tabpage (the editor's open tabs).",
		inputSchema = input_schema(vim.empty_dict()),
	},
	handler = function()
		local seen = {}
		local out = {}
		for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
			local buf = vim.api.nvim_win_get_buf(win)
			if not seen[buf] and vim.bo[buf].buflisted then
				local uri = bufnr_to_uri(buf)
				if uri then
					out[#out + 1] = {
						uri = uri,
						isActive = (win == vim.api.nvim_get_current_win()),
						isDirty = vim.bo[buf].modified,
						languageId = vim.bo[buf].filetype,
					}
					seen[buf] = true
				end
			end
		end
		return { content = { { type = "text", text = vim.json.encode(out) } } }
	end,
}

local navigation = require("pi-ide.navigation")
local path_schema = { type = "string", description = "Absolute file path" }
local positive_integer = { type = "integer", minimum = 1 }
local location = { path = path_schema, line = positive_integer, column = positive_integer }

local review = require("pi-ide.code_review")
tools.codeReview = {
	schema = {
		description = "Control the owning client's pinned, local Git review.",
		inputSchema = input_schema({
			action = { enum = { "start", "status", "jump", "next", "back", "overview", "mark", "note", "progress", "end" } },
			id = { type = "string" }, range = { type = "object" }, note = { type = "string" },
			progress = { type = "string", maxLength = 120 }, overview = { type = "boolean" }, commit = { type = "integer", minimum = 0 },
			revision = { type = "integer", minimum = 0 }, index = positive_integer,
		}, { "action" }),
	},
	handler = function(params, client)
		if params.action ~= "status" then require_params(params, { "id" }) end
		return marker(vim.json.encode(review.rpc(client, params)))
	end,
}

tools.revealFile = {
	schema = { description = "Reveal a file position without changing walkthrough progress.", inputSchema = input_schema(location, { "path", "line" }) },
	handler = function(params)
		navigation.reveal(params)
		return marker("FILE_REVEALED")
	end,
}

local revision = { type = "integer", minimum = 0 }

local function walkthrough_reply(client, result)
	if client.walk_state then return marker(result, vim.json.encode(client.walk_state)) end
	return marker(result)
end

tools.startWalkthrough = {
	schema = {
		description = "Start a user-paced walkthrough with an optional editor note at each stop.",
		inputSchema = input_schema({
			id = { type = "string" }, title = { type = "string" }, show_notes = { type = "boolean" }, expectedRevision = revision,
			stops = { type = "array", minItems = 1, maxItems = 100, items = input_schema(
				vim.tbl_extend("error", location, { note = { type = "string" } }), { "path", "line", "note" }) },
		}, { "id", "title", "show_notes", "stops" }),
	},
	handler = function(params, client)
		if not navigation.matches(client, params, true) then return walkthrough_reply(client, "WALKTHROUGH_STALE") end
		navigation.start(params, client)
		return walkthrough_reply(client, "WALKTHROUGH_STARTED")
	end,
}

tools.navigateWalkthrough = {
	schema = {
		description = "Navigate the calling client's active walkthrough.",
		inputSchema = input_schema({
			action = { type = "string", enum = { "next", "back", "end", "jump", "dismiss", "peek", "status", "progress" } },
			index = positive_integer, id = { type = "string" }, expectedRevision = revision,
			progress = { type = "string", maxLength = 120 },
		}, { "action" }),
	},
	handler = function(params, client)
		if params.action == "status" then return walkthrough_reply(client, "WALKTHROUGH_STATUS") end
		-- Progress is display only: matched by stop identity, not revision.
		if params.action == "progress" then
			return walkthrough_reply(client, navigation.progress(client, params) and "WALKTHROUGH_STATUS" or "WALKTHROUGH_STALE")
		end
		if not navigation.matches(client, params) then return walkthrough_reply(client, "WALKTHROUGH_STALE") end
		if params.action == "jump" then
			navigation.jump(params.index, client)
		elseif params.action == "dismiss" then
			navigation.dismiss(client)
		elseif params.action == "peek" then
			if not navigation.peek(client) then return walkthrough_reply(client, "WALKTHROUGH_NO_ROOM") end
		elseif not navigation.move(params.action, client) then
			return walkthrough_reply(client, "WALKTHROUGH_BOUNDARY")
		end
		return walkthrough_reply(client, "WALKTHROUGH_MOVED")
	end,
}

tools.readEditorBuffer = {
	schema = {
		description = "Read a loaded ordinary file buffer, including unsaved edits. Never loads or saves a file.",
		inputSchema = input_schema({
			path = path_schema, offset = positive_integer, limit = positive_integer,
			continuation = { type = "string", description = "Opaque token for the remainder of a clipped line" },
		}, { "path" }),
	},
	handler = function(params)
		require_params(params, { "path" })
		local buf = navigation.find_buffer(params.path)
		if not buf then error({ code = ERR_INVALID_PARAMS, message = "No loaded ordinary editor buffer for this file" }) end
		local start, limit = params.offset or 1, params.limit or 100
		if type(start) ~= "number" or start < 1 or start % 1 ~= 0 or
			type(limit) ~= "number" or limit < 1 or limit % 1 ~= 0 then
			error({ code = ERR_INVALID_PARAMS, message = "Offset and limit must be positive integers" })
		end
		local total = vim.api.nvim_buf_line_count(buf)
		local revision = table.concat({ buf, vim.api.nvim_buf_get_changedtick(buf), tostring(vim.bo[buf].eol) }, ":")
		local skip = 0
		if params.continuation ~= nil then
			local token = params.continuation
			local rev, row, bytes
			if type(token) == "string" then rev, row, bytes = token:match("^(.+):(%d+):(%d+)$") end
			start, skip = tonumber(row), tonumber(bytes)
			if rev ~= revision or params.offset or start < 1 or start > total or skip < 1 then
				error({ code = ERR_INVALID_PARAMS, message = "Invalid or stale continuation; restart the buffer read without a token" })
			end
		end
		local last = math.min(total, start + math.min(limit, 200) - 1)
		local out, bytes, continuation = {}, 0, nil
		if start <= last then
			for line = start, last do
				local text = vim.api.nvim_buf_get_lines(buf, line - 1, line, false)[1]
				if line == start and skip > 0 then
					local byte = skip < #text and text:byte(skip + 1)
					if not byte or (byte >= 128 and byte < 192) then
						error({ code = ERR_INVALID_PARAMS, message = "Invalid byte position in continuation" })
					end
					text = text:sub(skip + 1)
				end
				if bytes + #text + 1 > 16000 then
					if #out > 0 then break end
					text = buffer_text.prefix(text, 15999)
					continuation = table.concat({ revision, line, skip + #text }, ":")
				end
				bytes = bytes + #text + 1
				out[#out + 1] = text
				if continuation then break end
			end
		end
		local next_offset = start + #out
		-- Complete pages concatenate without losing the newline at the boundary.
		local empty = out[1] == "" and buffer_text.is_empty(buf)
		local newline = #out > 0 and not empty and not continuation and (next_offset <= total or vim.bo[buf].eol)
		return marker(vim.json.encode({
			path = vim.api.nvim_buf_get_name(buf), modified = vim.bo[buf].modified,
			revision = revision, offset = start, totalLines = total, continuation = continuation,
			nextOffset = next_offset <= total and next_offset or nil, clippedLine = continuation ~= nil,
			text = table.concat(out, "\n") .. (newline and "\n" or ""),
		}))
	end,
}

tools.lspRequest = {
	schema = {
		description = "Run a supported semantic operation against a language server already attached to a loaded file. Returns results or proposed text edits; does not apply edits or run commands.",
		inputSchema = input_schema({
			operation = { type = "string", enum = require("pi-ide.lsp").operations() }, path = path_schema, server_id = positive_integer,
			line = positive_integer, column = positive_integer, end_line = positive_integer, end_column = positive_integer,
			include_declaration = { type = "boolean" }, query = { type = "string" }, new_name = { type = "string" },
			item = positive_integer, action_id = { type = "string" },
		}, { "operation", "path" }),
	},
	async = function(input, client, done)
		require("pi-ide.lsp").invoke(input, client.id, function(text, err)
			if err then done({ error = err }) else done({ result = marker(text) }) end
		end)
	end,
}

function M.get_tool_list()
	local out = {}
	for name, tool in pairs(tools) do
		if tool.schema then
			out[#out + 1] = {
				name = name,
				description = tool.schema.description,
				inputSchema = tool.schema.inputSchema,
			}
		end
	end
	return out
end

local function wrap_pcall(ok, result)
	if ok then return { result = result } end
	if type(result) == "table" and result.code then
		return { error = { code = result.code, message = result.message, data = result.data } }
	end
	return { error = { code = ERR_INTERNAL, message = tostring(result) } }
end

function M.handle_invoke(client, params)
	local tool_name = params.name
	local tool = tools[tool_name]
	if not tool then
		return { error = { code = ERR_METHOD_NOT_FOUND, message = "Tool not found: " .. tool_name } }
	end
	if review.active() and (tool_name == "openDiff" or tool_name == "openReview" or tool_name == "startWalkthrough") then
		return { error = { code = ERR_INVALID_PARAMS, message = "End the code review first." } }
	end
	local input = params.arguments or {}

	if tool.async then
		return { _deferred = true, start = function(done)
			local ok, err = pcall(tool.async, input, client, done)
			if not ok then done(wrap_pcall(false, err)) end
		end }
	end
	if tool.requires_coroutine then
		local co = coroutine.create(function() return tool.handler(input, client) end)
		local ok, result = coroutine.resume(co)
		if coroutine.status(co) == "suspended" then
			return { _deferred = true, coroutine = co, client = client }
		end
		return wrap_pcall(ok, result)
	end

	return wrap_pcall(pcall(tool.handler, input, client))
end

return M
