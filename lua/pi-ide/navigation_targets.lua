-- Keep native LSP data intact. Each key is a JSON Pointer to the range
-- whose start the corresponding reveal_file arguments describe.
local M = {}
local api = vim.api
local find_buffer = require("pi-ide.navigation").find_buffer
local MAX_FILES = 32
local MAX_BYTES = 1024 * 1024
local MAX_LINE = 65536

local locations = {
	definition = true, declaration = true, type_definition = true,
	implementation = true, references = true,
}

local function each(items, path, visit)
	if type(items) ~= "table" then return end
	if not vim.islist(items) then return visit(items, path) end
	for i, item in ipairs(items) do
		if type(item) == "table" then visit(item, path .. "/" .. (i - 1)) end
	end
end

-- Only traverse known navigation shapes. In particular, never interpret
-- edits, completion data or server-defined opaque fields as locations.
local function visit(operation, result, source, add)
	-- Only DocumentSymbol trees inherit the source document implicitly.
	local document = operation == "document_symbols" and source or nil
	local function symbol(item, path)
		if type(item.location) == "table" then
			add(path .. "/location/range", item.location.uri, item.location.range)
		elseif item.selectionRange then
			add(path .. "/selectionRange", item.uri or document, item.selectionRange)
		elseif item.range then
			add(path .. "/range", item.uri or document, item.range)
		end
		if item.children then each(item.children, path .. "/children", symbol) end
	end
	if locations[operation] then
		each(result, "/result", function(item, path)
			if item.targetUri then
				local key = item.targetSelectionRange and "targetSelectionRange" or "targetRange"
				add(path .. "/" .. key, item.targetUri, item[key])
			else
				add(path .. "/range", item.uri, item.range)
			end
		end)
	elseif operation == "document_highlights" or operation == "hover" or operation == "prepare_rename" then
		each(result, "/result", function(item, path)
			if item.range then add(path .. "/range", source, item.range)
			elseif item.start then add(path, source, item) end
		end)
	elseif result.selectionRequired then
		each(result.candidates, "/result/candidates", symbol)
	elseif operation == "incoming_calls" or operation == "outgoing_calls" then
		local key = operation == "incoming_calls" and "from" or "to"
		each(result, "/result", function(item, path)
			if type(item[key]) ~= "table" then return end
			symbol(item[key], path .. "/" .. key)
			-- Both kinds of fromRanges are in the caller, never the callee.
			local caller = source
			if key == "from" then caller = item.from.uri end
			each(item.fromRanges, path .. "/fromRanges", function(range, pointer)
				add(pointer, caller, range)
			end)
		end)
	elseif operation == "document_symbols" or operation == "workspace_symbols"
		or operation == "supertypes" or operation == "subtypes" then
		each(result, "/result", symbol)
	end
end

-- Decoded file URIs and disk contents, unlike the original LSP JSON, can
-- contain arbitrary bytes. Do not send them over the WebSocket as UTF-8.
local function valid_utf8(text)
	if not text:find("[\128-\255]") then return true end
	if text:find("[\245-\255]") or text:find("\244[\144-\191]") or text:find("\237[\160-\191]") then return false end
	return vim.fn.list2str(vim.fn.str2list(text, true), true) == text
end

local function local_path(uri)
	if type(uri) ~= "string" or uri:find("[?#]") or uri:gsub("%%%x%x", ""):find("%%") then return end
	if not (uri:match("^file:///[^/]") or uri:match("^file:/[^/]") or uri:match("^file://localhost/[^/]")) then return end
	local ok, path = pcall(vim.uri and vim.uri.to_fname or vim.uri_to_fname, uri)
	if not ok or path:find("%c") or path:match("^//") or not valid_utf8(path) then return end
	if path:find("/%.%./") or path:find("/%./") then return end
	if vim.fn.fnamemodify(path, ":p") == path then return path end
end

local function column(text, encoding, character)
	if type(character) ~= "number" or character < 0 or character % 1 ~= 0 or character > #text then return end
	local ok, byte = pcall(vim.str_byteindex, text, encoding, character, true)
	if not ok then return end
	-- Neovim rounds a split surrogate up, and accepts arbitrary UTF-8 byte
	-- indices. Neither is an exact navigation target.
	local b = text:byte(byte + 1)
	if b and b >= 128 and b < 192 then return end
	if vim.str_utfindex(text, encoding, byte, true) == character then return byte + 1 end
end

local function resolve_line(requests, text, encoding)
	if not text or #text > MAX_LINE or text:find("%z") or not valid_utf8(text) then return end
	for _, request in ipairs(requests) do
		request.target.column = column(text, encoding, request.character)
	end
end

-- Read only a bounded prefix of an unopened regular file, once per reply.
-- Never bufadd/bufload a target or use a partial line for conversion.
local function from_disk(file, encoding, remaining)
	if remaining <= 0 then return 0 end
	local stat = vim.uv.fs_stat(file.path)
	if not stat or stat.type ~= "file" or stat.size == 0 then return 0 end
	local fd = vim.uv.fs_open(file.path, "r", 0)
	if not fd then return 0 end
	-- Stop once the last requested line is complete so a hit near the top
	-- of a large file doesn't consume the entire cross-file read budget.
	local chunks, count, lines = {}, 0, 0
	local limit = math.min(remaining, stat.size)
	while count < limit and lines < file.last do
		local chunk = vim.uv.fs_read(fd, math.min(65536, limit - count), count)
		if not chunk or #chunk == 0 then break end
		count = count + #chunk
		if chunk:find("%z") then vim.uv.fs_close(fd); return count end
		chunks[#chunks + 1] = chunk
		lines = lines + vim.fn.count(chunk, "\n")
	end
	vim.uv.fs_close(fd)
	local bytes = table.concat(chunks)
	local start = bytes:sub(1, 3) == "\239\187\191" and 4 or 1
	for line = 1, file.last do
		if start > #bytes then break end
		local nl = bytes:find("\n", start, true)
		if not nl and #bytes < stat.size then break end
		local finish = (nl or (#bytes + 1)) - 1
		if nl and bytes:byte(finish) == 13 then finish = finish - 1 end
		if file.lines[line] and finish - start < MAX_LINE then
			resolve_line(file.lines[line], bytes:sub(start, finish), encoding)
		end
		if not nl then break end
		start = nl + 1
	end
	return #bytes
end

function M.attach(out, operation, source, budget)
	if type(out.result) ~= "table" or budget < 64 then return end
	local targets, by_path, files, paths = {}, {}, {}, {}
	-- Reserve the envelope keys and flag. Budget each map entry with a
	-- maximum-width column so adding targets never evicts native results.
	budget = budget - 64
	visit(operation, out.result, source, function(pointer, uri, range)
		if out.navigationTargetsTruncated or type(range) ~= "table" or type(range.start) ~= "table" then return end
		local start = range.start
		if type(start.line) ~= "number" or start.line < 0 or start.line % 1 ~= 0 or start.line >= 2147483647 then return end
		if type(uri) ~= "string" then return end
		if paths[uri] == nil then paths[uri] = local_path(uri) or false end
		local path = paths[uri]
		if not path then return end
		local line = start.line + 1
		local target = { path = path, line = line, column = MAX_LINE + 1 }
		budget = budget - #vim.json.encode({ [pointer] = target })
		if budget < 0 then out.navigationTargetsTruncated = true; return end
		target.column = nil
		targets[pointer] = target
		local file = by_path[path]
		if not file then
			if #files >= MAX_FILES then return end
			file = { path = path, lines = {}, last = line }
			by_path[path] = file
			files[#files + 1] = file
		end
		file.last = math.max(file.last, line)
		file.lines[line] = file.lines[line] or {}
		table.insert(file.lines[line], { target = target, character = start.character })
	end)
	local remaining = MAX_BYTES
	for _, file in ipairs(files) do
		local buf = find_buffer(file.path)
		if buf then
			for line, requests in pairs(file.lines) do
				local text = api.nvim_buf_get_lines(buf, line - 1, line, false)[1]
				resolve_line(requests, text, out.positionEncoding)
			end
		else
			remaining = remaining - from_disk(file, out.positionEncoding, remaining)
		end
	end
	if next(targets) then out.navigationTargets = targets end
end

return M
