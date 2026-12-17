-- Reviewed marks survive sessions. A mark is keyed by repository, commit and a
-- hash of the hunk's patch, so it only reapplies to the exact same change.
local M = {}
local LIMIT = 5000

local function path()
	local dir = vim.env.PI_IDE_STATE_DIR or (vim.fn.stdpath('state') .. '/pi-ide')
	return dir .. '/reviewed.json', dir
end

local function read()
	local file = io.open(path(), 'r')
	if not file then return {} end
	local ok, data = pcall(vim.json.decode, file:read('*a'))
	file:close()
	return ok and type(data) == 'table' and data or {}
end

local function write(data)
	local target, dir = path()
	vim.fn.mkdir(dir, 'p')
	local tmp = target .. '.' .. vim.uv.os_getpid()
	local file = assert(io.open(tmp, 'w'))
	file:write(vim.json.encode(data))
	file:close()
	assert(os.rename(tmp, target))
end

-- Per-commit hunks key on the commit; All changes hunks key on base..tip.
function M.key(s, h)
	local owner = h.ci == 0 and ('all:' .. s.all.parent .. '..' .. s.all.oid) or s.commits[h.ci].oid
	-- Vimscript sees NUL-containing strings as Blobs; patches never need them here.
	local text = (h.path .. '\n' .. h.patch):gsub('%z', '')
	return owner .. ':' .. vim.fn.sha256(text)
end

function M.load(s)
	local saved = read()[s.git.root]
	if type(saved) ~= 'table' then return end
	for index, h in ipairs(s.stops) do
		if saved[M.key(s, h)] then s.marks[index] = true end
	end
end

function M.save(s, index, marked)
	local h = s.stops[index]
	if not h then return end
	local data = read()
	local saved = type(data[s.git.root]) == 'table' and data[s.git.root] or {}
	local key = M.key(s, h)
	saved[key] = marked and os.time() or nil
	-- Keep the newest marks when the store grows large.
	local keys = vim.tbl_keys(saved)
	if #keys > LIMIT then
		table.sort(keys, function(a, b) return saved[a] > saved[b] end)
		for i = LIMIT + 1, #keys do saved[keys[i]] = nil end
	end
	data[s.git.root] = next(saved) and saved or nil
	pcall(write, data)
end

return M
