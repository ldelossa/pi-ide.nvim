-- A local review owns a specific checkout, never a moving ref or a stash.
local M = {}
local api = vim.api

local function git(root, ...)
	local args = { 'git', '--no-replace-objects', '--no-lazy-fetch', '-c', 'core.hooksPath=/dev/null' }
	vim.list_extend(args, { ... })
	local result = vim.system(args, { cwd = root, text = true, timeout = 8000 }):wait()
	if result.code ~= 0 then error(vim.trim(result.stderr or '') ~= '' and vim.trim(result.stderr) or 'Git failed', 0) end
	return vim.trim(result.stdout)
end

local function state(root)
	local head = git(root, 'rev-parse', '--verify', 'HEAD')
	local branch = git(root, 'rev-parse', '--symbolic-full-name', 'HEAD')
	return head, branch == 'HEAD' and '' or branch
end

local function check(s)
	local head, branch = state(s.root)
	if head ~= s.head or branch ~= s.branch then error('HEAD changed outside the review. No switch performed.', 0) end
	if require('pi-ide.diff').pending() then error('Finish pending edit reviews first.', 0) end
	for _, buf in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified and vim.bo[buf].buftype == '' then
			error('Unsaved buffer: ' .. api.nvim_buf_get_name(buf), 0)
		end
	end
	if git(s.root, 'status', '--porcelain=v1', '--untracked-files=normal', '--ignore-submodules=none') ~= '' then
		error('Working tree or index is not clean. Resolve changes before switching.', 0)
	end
end

function M.begin(root)
	local here = vim.uv.fs_realpath(git(vim.fn.getcwd(), 'rev-parse', '--show-toplevel'))
	if here ~= root then error('Pi and Neovim must be in the same Git checkout.', 0) end
	local head, branch = state(root)
	local s = { root = root, head = head, branch = branch, original = head, ref = branch }
	check(s)
	return s
end

local function switch(s, oid, branch)
	check(s)
	local args = { 'switch', '--no-guess', '--no-overwrite-ignore', '--no-recurse-submodules' }
	if branch == '' then
		vim.list_extend(args, { '--detach', oid })
	else
		if git(s.root, 'rev-parse', '--verify', branch) ~= oid then error('Original branch moved. Restore manually.', 0) end
		vim.list_extend(args, { '--', branch:sub(#'refs/heads/' + 1) })
	end
	git(s.root, unpack(args))
	s.head, s.branch = state(s.root)
	if s.head ~= oid or s.branch ~= branch then error('Unexpected checkout after Git switch.', 0) end
	-- Ask Neovim to refresh changed buffers in all tabs, without discarding edits.
	local autoread = vim.o.autoread
	vim.o.autoread = true
	local ok, err = pcall(vim.cmd, 'silent checktime')
	vim.o.autoread = autoread
	if not ok then error(err, 0) end
end

-- git() trims command output, which would lose indentation and blank lines in a blob.
function M.parent_lines(root, parent, path)
	local spec = parent .. ':' .. path
	local size = tonumber(git(root, 'cat-file', '-s', spec))
	if not size or size > 2 * 1024 * 1024 then error('Parent too large for split review (2 MiB limit).', 0) end
	local result = vim.system({ 'git', '--no-replace-objects', '--no-lazy-fetch', 'cat-file', 'blob', spec },
		{ cwd = root, timeout = 8000 }):wait()
	if result.code ~= 0 or #result.stdout ~= size then error('Cannot load parent snapshot.', 0) end
	local lines = vim.split(result.stdout:gsub('\r\n', '\n'), '\n', { plain = true })
	if #lines > 1 and lines[#lines] == '' then table.remove(lines) end
	return lines
end

function M.enter(s, oid)
	if s.head == oid then check(s) else switch(s, oid, '') end
end

function M.restore(s)
	if s.head == s.original and s.branch == s.ref then return end
	-- A user may already have restored the original checkout by hand.
	local head, branch = state(s.root)
	if head ~= s.original or branch ~= s.ref then switch(s, s.original, s.ref) end
end

return M
