-- Private virtual buffers have explicit owners; a URI prefix is not ownership.
local M = {}
local api = vim.api
local scopes, owned, sequence = {}, {}, 0
local Scope = {}
Scope.__index = Scope
local kinds = { review = true, walkthrough = true, edit = true, status = true }

local function component(value)
	value = tostring(value)
	assert(value ~= '' and not value:find('%z'), 'Invalid virtual buffer component')
	if value == '.' then return '%2E' end
	if value == '..' then return '%2E%2E' end
	-- vim.uri_encode preserves slashes, but IDs/individual path segments must not.
	return (value:gsub('([^A-Za-z0-9_~%.%-])', function(c) return ('%%%02X'):format(c:byte()) end))
end

local function uri(scope, role, options)
	local parts = { scope.prefix, component(role) }
	if options.revision then parts[#parts + 1] = component(options.revision) end
	if options.path then
		local path = vim.fn.has('win32') == 1 and options.path:gsub('\\', '/') or options.path
		for part in path:gmatch('[^/]+') do parts[#parts + 1] = component(part) end
	end
	return table.concat(parts, '/')
end

local function forget(buf)
	local entry = owned[buf]
	if not entry then return end
	owned[buf] = nil
	if entry.scope.buffers[entry.role] == buf then entry.scope.buffers[entry.role] = nil end
	if api.nvim_buf_is_valid(buf) then
		for _, key in ipairs({ 'pi_ide_owned', 'pi_ide_owner', 'pi_ide_kind', 'pi_ide_role', 'pi_ide_label', 'pi_ide_source_path' }) do vim.b[buf][key] = nil end
		if entry.options.logical_path and vim.b[buf].pi_ide_file_path == entry.options.logical_path then vim.b[buf].pi_ide_file_path = nil end
	end
	if entry.scope.auto_close and next(entry.scope.buffers) == nil then entry.scope:close() end
end

local function configure(scope, role, buf, options)
	local name = uri(scope, role, options)
	for _, other in ipairs(api.nvim_list_bufs()) do
		assert(other == buf or api.nvim_buf_get_name(other) ~= name, 'Virtual buffer name is already in use')
	end
	local entry = { scope = scope, role = role, uri = name, options = options }
	owned[buf], scope.buffers[role] = entry, buf
	vim.b[buf].pi_ide_owned, vim.b[buf].pi_ide_owner = true, scope.prefix
	vim.b[buf].pi_ide_kind, vim.b[buf].pi_ide_role = scope.kind, role
	vim.b[buf].pi_ide_label = options.label or role
	vim.b[buf].pi_ide_source_path = options.path
	if options.logical_path then vim.b[buf].pi_ide_file_path = options.logical_path end
	vim.bo[buf].buflisted, vim.bo[buf].buftype = false, options.buftype or 'nofile'
	vim.bo[buf].bufhidden = options.bufhidden or 'hide'
	vim.bo[buf].swapfile, vim.bo[buf].undofile = false, false
	vim.bo[buf].modifiable, vim.bo[buf].readonly = options.modifiable == true, options.readonly == true
	if api.nvim_buf_get_name(buf) ~= name then
		local old = api.nvim_buf_get_name(buf)
		api.nvim_buf_set_name(buf, name)
		-- Renaming keeps the old name alive as an unloaded alternate-file buffer.
		-- Buffer names are unique, so before the rename only `buf` had the old name;
		-- an unloaded, unowned buffer with it now came from the rename. Wipe it
		-- before it collides when the role is renamed back on a revisit.
		if old ~= '' then
			for _, other in ipairs(api.nvim_list_bufs()) do
				if other ~= buf and not owned[other] and not api.nvim_buf_is_loaded(other)
					and api.nvim_buf_get_name(other) == old then
					pcall(api.nvim_buf_delete, other, { force = true })
				end
			end
		end
	end
	local ft = options.filetype
	if ft ~= nil and not options.defer_filetype and vim.bo[buf].filetype ~= ft then pcall(function() vim.bo[buf].filetype = ft end) end
	return buf
end

function M.new(kind, id, options)
	assert(kinds[kind], 'Invalid virtual buffer kind')
	if id == nil then
		repeat sequence = sequence + 1; id = 'view-' .. sequence until not scopes['pi-ide://' .. kind .. '/' .. component(id)]
	end
	local prefix = 'pi-ide://' .. kind .. '/' .. component(id)
	assert(not scopes[prefix], 'Virtual buffer scope is already in use')
	local scope = setmetatable({ kind = kind, id = tostring(id), prefix = prefix, buffers = {}, auto_close = options and options.auto_close, closed = false }, Scope)
	scopes[prefix] = scope
	return scope
end

function Scope:get(role)
	local buf = self.buffers[role]
	return buf and api.nvim_buf_is_valid(buf) and api.nvim_buf_is_loaded(buf) and buf or nil
end

function Scope:ensure(role, options)
	assert(not self.closed, 'Virtual buffer scope is closed')
	assert(type(role) == 'string' and role ~= '', 'Invalid virtual buffer role')
	local buf = self:get(role)
	local fresh = buf == nil
	if not buf then
		self:release(role)
		assert(not self.closed, 'Virtual buffer scope is closed')
		buf = api.nvim_create_buf(false, true)
	end
	local previous = owned[buf] and owned[buf].options or {}
	local merged = vim.tbl_extend('force', previous, options or {})
	local ok, result = pcall(configure, self, role, buf, merged)
	if not ok then
		if fresh then forget(buf); if api.nvim_buf_is_valid(buf) then api.nvim_buf_delete(buf, { force = true }) end end
		error(result)
	end
	return result, fresh
end

function Scope:adopt(role, buf, options)
	assert(not self.closed and not self.buffers[role], 'Virtual buffer role is already in use')
	assert(api.nvim_buf_is_valid(buf) and not owned[buf] and api.nvim_buf_get_name(buf) == ''
		and not vim.bo[buf].modified and api.nvim_buf_line_count(buf) == 1
		and api.nvim_buf_get_lines(buf, 0, 1, false)[1] == '', 'Only a newly created empty buffer may be adopted')
	return configure(self, role, buf, options or {})
end

function Scope:all()
	local result = {}
	for _, buf in pairs(self.buffers) do if api.nvim_buf_is_valid(buf) then result[#result + 1] = buf end end
	table.sort(result)
	return result
end

function Scope:release(role)
	local buf = self.buffers[role]
	if not buf then return end
	local entry = owned[buf]
	if entry and entry.scope == self then
		local private = api.nvim_buf_is_valid(buf) and api.nvim_buf_get_name(buf) == entry.uri
			and vim.bo[buf].buftype == (entry.options.buftype or 'nofile')
		-- An explicitly repurposed/renamed buffer belongs to the user now.
		forget(buf)
		if private and api.nvim_buf_is_valid(buf) then api.nvim_buf_delete(buf, { force = true }) end
	else self.buffers[role] = nil end
end

function Scope:close()
	if self.closed then return end
	self.closed = true
	for _, role in ipairs(vim.tbl_keys(self.buffers)) do self:release(role) end
	if scopes[self.prefix] == self then scopes[self.prefix] = nil end
end

function M.is_owned(buf) return owned[buf] ~= nil and api.nvim_buf_is_valid(buf) end
function M.is_virtual(buf)
	return M.is_owned(buf) or api.nvim_buf_get_name(buf):sub(1, 9) == 'pi-ide://'
end

function M.info(buf)
	local entry = owned[buf]
	if not entry or not api.nvim_buf_is_valid(buf) then return end
	return { kind = entry.scope.kind, id = entry.scope.id, role = entry.role, uri = entry.uri,
		label = entry.options.label or entry.role, path = entry.options.path }
end

-- Run FileType hooks in the actual view, not whichever source window happened
-- to be current when a hidden virtual buffer was allocated.
function M.syntax(win, path, filetype)
	local buf = api.nvim_win_get_buf(win)
	assert(M.is_owned(buf), 'Expected an owned virtual buffer')
	local ft = filetype or (path and vim.filetype.match({ filename = path })) or ''
	api.nvim_win_call(win, function() if vim.bo[buf].filetype ~= ft then vim.bo[buf].filetype = ft end end)
end

function M.set_lines(buf, lines)
	assert(M.is_owned(buf) and owned[buf].options.modifiable ~= true, 'Expected an owned read-only UI buffer')
	local readonly = vim.bo[buf].readonly
	vim.bo[buf].modifiable, vim.bo[buf].readonly = true, false
	local ok, err = pcall(api.nvim_buf_set_lines, buf, 0, -1, false, lines)
	if api.nvim_buf_is_valid(buf) then
		vim.bo[buf].modifiable, vim.bo[buf].readonly, vim.bo[buf].modified = false, readonly, false
	end
	if not ok then error(err) end
end

api.nvim_create_autocmd('BufWipeout', { group = api.nvim_create_augroup('PiIdeOwnedBuffers', { clear = true }), callback = function(event) forget(event.buf) end })

return M
