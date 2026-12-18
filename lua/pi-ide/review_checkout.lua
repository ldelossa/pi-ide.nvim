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

-- level: 'start' scans everything once, including untracked files;
-- 'switch' (before changing commits) checks tracked changes only, which is
-- fast on large repositories, and leaves untracked and ignored files to Git,
-- which refuses to overwrite them (see --no-overwrite-ignore below);
-- 'stay' (moving within the checked-out commit) runs no worktree scan, since
-- nothing is checked out.
local function check(s, level)
	local head, branch = state(s.root)
	if head ~= s.head or branch ~= s.branch then error('HEAD changed outside the review. No switch performed.', 0) end
	if require('pi-ide.diff').pending() then error('Finish pending edit reviews first.', 0) end
	for _, buf in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified and vim.bo[buf].buftype == '' then
			error('Unsaved buffer: ' .. api.nvim_buf_get_name(buf), 0)
		end
	end
	if level == 'stay' then return end
	local untracked = level == 'start' and '--untracked-files=normal' or '--untracked-files=no'
	if git(s.root, 'status', '--porcelain=v1', untracked, '--ignore-submodules=none') ~= '' then
		error('Working tree or index is not clean. Resolve changes before switching.', 0)
	end
end

function M.begin(root)
	local here = vim.uv.fs_realpath(git(vim.fn.getcwd(), 'rev-parse', '--show-toplevel'))
	if here ~= root then error('Pi and Neovim must be in the same Git checkout.', 0) end
	local head, branch = state(root)
	local s = { root = root, head = head, branch = branch, original = head, ref = branch }
	check(s, 'start')
	return s
end

local function switch(s, oid, branch)
	check(s, 'switch')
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
	if s.head == oid then check(s, 'stay') else switch(s, oid, '') end
end

-- Crash recovery: while a review owns the checkout, a small record names the
-- original HEAD/branch and the commits it may switch to. A clean end removes
-- it; a crash leaves it for the next start to offer a safe restore.
local function record_path()
	local dir = vim.env.PI_IDE_STATE_DIR or (vim.fn.stdpath('state') .. '/pi-ide')
	return dir .. '/review-checkout.json', dir
end

local function read_records()
	local path = record_path()
	local file = io.open(path, 'r')
	if not file then return {} end
	local ok, data = pcall(vim.json.decode, file:read('*a'))
	file:close()
	return ok and type(data) == 'table' and data or {}
end

local function write_records(records)
	local path, dir = record_path()
	if next(records) == nil then os.remove(path); return end
	vim.fn.mkdir(dir, 'p')
	local tmp = path .. '.' .. vim.uv.os_getpid()
	local file = assert(io.open(tmp, 'w'))
	file:write(vim.json.encode(records))
	file:close()
	assert(os.rename(tmp, path))
end

function M.track(s, oids)
	local records = read_records()
	records[s.root] = { original = s.original, ref = s.ref, oids = oids, pid = vim.uv.os_getpid(), started = os.time() }
	pcall(write_records, records)
	s.tracked = true
end

local function untrack(root)
	local records = read_records()
	if records[root] then records[root] = nil; pcall(write_records, records) end
end

local function alive(pid)
	return type(pid) == 'number' and pid ~= vim.uv.os_getpid() and vim.uv.kill(pid, 0) == 0
end

-- A record whose owner is gone and whose repository still sits on a review
-- commit. Records for repositories already back on their original checkout
-- are cleared silently.
function M.stale(root)
	local record = read_records()[root]
	if not record or alive(record.pid) then return nil end
	-- This process's own live review is not a crash.
	if record.pid == vim.uv.os_getpid() and require('pi-ide.code_review').active() then return nil end
	local ok, head, branch = pcall(state, root)
	if not ok then return nil end
	if head == record.original and branch == (record.ref or '') then untrack(root); return nil end
	if branch ~= '' or not vim.tbl_contains(record.oids or {}, head) then return nil end
	return record, head
end

function M.notice()
	local ok, root = pcall(git, vim.fn.getcwd(), 'rev-parse', '--show-toplevel')
	if not ok then return end
	root = vim.uv.fs_realpath(root) or root
	local record, head = M.stale(root)
	if not record then return end
	local target = record.ref ~= '' and record.ref:gsub('^refs/heads/', '') or record.original:sub(1, 8)
	vim.notify(('A previous code review left %s at %s. Run :PiReview recover to restore %s.'):format(
		vim.fn.fnamemodify(root, ':~'), head:sub(1, 8), target), vim.log.levels.WARN)
end

-- Restore the original checkout recorded by a crashed review, with the same
-- guards as a normal switch: no unsaved buffers, a clean tree, no discards.
function M.recover()
	local root = vim.uv.fs_realpath(git(vim.fn.getcwd(), 'rev-parse', '--show-toplevel'))
	local record, head = M.stale(root)
	if not record then error('No interrupted code review to recover in this repository.', 0) end
	local current, branch = state(root)
	local s = { root = root, head = current, branch = branch, original = record.original, ref = record.ref or '' }
	switch(s, s.original, s.ref)
	untrack(root)
	vim.notify('Restored ' .. (s.ref ~= '' and s.ref:gsub('^refs/heads/', '') or s.original:sub(1, 8)) .. ' from ' .. head:sub(1, 8) .. '.')
end

function M.restore(s)
	if s.head == s.original and s.branch == s.ref then
		if s.tracked then untrack(s.root) end
		return
	end
	-- A user may already have restored the original checkout by hand.
	local head, branch = state(s.root)
	if head ~= s.original or branch ~= s.ref then switch(s, s.original, s.ref) end
	if s.tracked then untrack(s.root) end
end

return M
