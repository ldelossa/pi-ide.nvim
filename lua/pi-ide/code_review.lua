-- Read-only review UI. The selected row and the committed visit are different:
-- only Enter (or a navigation command) can move the checkout.
local M = {}
local api = vim.api
local checkout = require('pi-ide.review_checkout')
local layout = require('pi-ide.review_layout')
local ns = api.nvim_create_namespace('pi-ide-code-review')
local active
local busy = false

local function valid_oid(s)
	return type(s) == 'string' and (#s == 40 or #s == 64) and s:match('^%x+$')
end

local function itinerary(range)
	local previous, stops = range.base, {}
	for ci, commit in ipairs(range.commits) do
		assert(valid_oid(commit.oid) and valid_oid(previous) and commit.parent == previous, 'Invalid review chain')
		assert(type(commit.subject) == 'string' and not commit.subject:find('[%c]') and #commit.hunks > 0, 'Invalid commit')
		previous, commit.first = commit.oid, #stops + 1
		for _, h in ipairs(commit.hunks) do
			assert(h.path ~= '' and not h.path:find('^/') and not h.path:find('[%c]') and not ('/' .. h.path .. '/'):find('/%.%./'), 'Unsafe path')
			assert(h.start >= 1 and h.line >= h.start and type(h.patch) == 'string', 'Invalid hunk')
			h.ci, h.index = ci, #stops + 1
			stops[h.index] = h
		end
	end
	assert(previous == range.head and #stops > 0, 'Invalid review range')
	return stops
end

local function snapshot(s)
	return { id = s.id, revision = s.rev, index = s.index, overview = s.overview, commit = s.ci,
		reviewed = vim.tbl_count(s.marks), ended = active ~= s }
end

local function publish(s)
	s.rev = s.rev + 1
	if s.owner then require('pi-ide.server.init').send_notification(s.owner, 'code_review_changed', snapshot(s)) end
end

local function fill(buf, lines, highlights)
	vim.bo[buf].modifiable = true
	api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for row, hl in pairs(highlights or {}) do
		api.nvim_buf_set_extmark(buf, ns, row - 1, 0, { line_hl_group = hl })
	end
end

local function short(oid) return oid:sub(1, 8) end
local function buffers(s)
	return { s.list, s.summary, s.deleted, s.parent, unpack(s.pickers) }
end
local function mark(s, i)
	if s.marks[i] then return '✓' end
	if i == s.index then return '›' end
	return s.seen[i] and '·' or '○'
end

local function preview(h)
	-- A Git @@ header can refer to the *previous* function, not the changed one.
	local text = h.patch:match('\n%+([^\n]+)') or h.patch:match('\n%-([^\n]+)') or ''
	local compact = vim.trim(text):gsub('%s+', ' ')
	return vim.fn.strcharpart(compact, 0, 80)
end

local function tree(s)
	if #s.columns > 0 then return layout.populate(s, fill, mark, preview) end
	if not s.left or not api.nvim_win_is_valid(s.left) then return end
	local lines, colors, targets = {}, {}, {}
	local function add(text, action, hl)
		lines[#lines + 1] = text
		targets[#lines], colors[#lines] = action, hl
	end
	add(('  REVIEW   %d/%d checked'):format(vim.tbl_count(s.marks), #s.stops), nil, 'Title')
	add('  O overview    Q end', nil, 'Comment')
	add('  L layout    N navigator', nil, 'Comment')
	local selected
	for ci, cm in ipairs(s.commits) do
		add('')
		add((' %s %s%s'):format(s.ci == ci and '▾' or '›', short(cm.oid), s.git.head == cm.oid and '  HEAD' or ''),
			{ 'commit', ci }, s.ci == ci and 'Title' or 'Directory')
		if ci == s.ci then selected = #lines end
		add('   ' .. cm.subject, { 'commit', ci })
		if ci == s.ci then
			local file
			for _, h in ipairs(cm.hunks) do
				if file ~= h.path then
					file = h.path
					add('   ' .. h.status .. ' ' .. file, { 'jump', h.index }, 'Directory')
				end
				local current = h.index == s.index and not s.overview
				add(('     %s L%d  %s'):format(mark(s, h.index), h.line, preview(h)),
					{ 'jump', h.index }, current and 'Visual' or (s.marks[h.index] and 'Comment' or 'Normal'))
				if current then selected = #lines end
			end
		end
	end
	add('')
	add('  Enter open   m reviewed', nil, 'Comment')
	add('  ]h next      [h previous', nil, 'Comment')
	s.targets = targets
	fill(s.list, lines, colors)
	api.nvim_win_set_cursor(s.left, { selected, 0 })
end

local function clear_source(s)
	for _, key in ipairs(s.source_keys or {}) do
		if api.nvim_buf_is_valid(s.buf) then pcall(vim.keymap.del, 'n', key, { buffer = s.buf }) end
	end
	s.source_keys = nil
	if s.buf and api.nvim_buf_is_valid(s.buf) then api.nvim_buf_clear_namespace(s.buf, ns, 0, -1) end
	s.buf, s.note_id, s.note = nil, nil, nil
end

local function overview(s)
	clear_source(s)
	s.overview = true
	local cm = s.commits[s.ci]
	local lines = { '', ('  COMMIT %d / %d'):format(s.ci, #s.commits), '', '  ' .. cm.subject,
		'  ' .. short(cm.parent) .. ' → ' .. short(cm.oid), '', '  FILES AND HUNKS' }
	local colors = { [2] = 'Directory', [4] = 'Title', [5] = 'Comment', [7] = 'Directory' }
	local file
	s.rows = {}
	for _, h in ipairs(cm.hunks) do
		if h.path ~= file then
			file = h.path
			lines[#lines + 1] = '  ' .. h.status .. '  ' .. file
			s.rows[#lines] = h.index
		end
		local adds, dels = 0, 0
		for l in h.patch:gmatch('[^\n]+') do
			if l:sub(1, 1) == '+' then adds = adds + 1 elseif l:sub(1, 1) == '-' then dels = dels + 1 end
		end
		lines[#lines + 1] = ('     %s  L%-5d +%d -%d   %s'):format(mark(s, h.index), h.line, adds, dels, preview(h))
		s.rows[#lines] = h.index
	end
	vim.list_extend(lines, { '', '  Preview only. Enter a hunk to switch this checkout.', '  Return to ' .. s.origin .. ' with Q.' })
	fill(s.summary, lines, colors)
	api.nvim_win_set_buf(s.right, s.summary)
	vim.wo[s.right].number, vim.wo[s.right].relativenumber = false, false
	api.nvim_win_set_cursor(s.right, { 9, 0 })
end

local function note(s, text)
	if s.overview or not s.buf or not api.nvim_buf_is_valid(s.buf) then return false end
	s.note = text
	if s.note_id then api.nvim_buf_del_extmark(s.buf, ns, s.note_id) end
	s.note_id = nil
	if text == '' then layout.pad_note(s, 0); return true end
	local width = math.max(12, api.nvim_win_get_width(s.right) - 12)
	local lines, row = {}, 'π  '
	for word in text:gmatch('%S+') do
		if vim.fn.strdisplaywidth(row .. word) > width then
			lines[#lines + 1] = { { row, 'DiagnosticInfo' } }
			row = '   '
		end
		row = row .. word .. ' '
	end
	lines[#lines + 1] = { { row, 'DiagnosticInfo' } }
	layout.pad_note(s, #lines)
	s.note_id = api.nvim_buf_set_extmark(s.buf, ns, s.anchor, 0, { virt_lines = lines, virt_lines_above = s.anchor > 0, priority = 200 })
	layout.reanchor(s)
	return true
end

local function bind_source(s)
	if s.buf == s.deleted then return end
	s.source_keys = {}
	local function bind(suffix, action, value)
		local key = '<LocalLeader>r' .. suffix
		local occupied = api.nvim_buf_call(s.buf, function() return vim.fn.maparg(key, 'n') ~= '' end)
		if occupied then return end
		vim.keymap.set('n', key, function()
			if active == s and api.nvim_get_current_win() == s.right then M.command(action, value) end
		end, { buffer = s.buf, silent = true, desc = 'Pi review: ' .. action })
		table.insert(s.source_keys, key)
	end
	bind('n', 'nav')
	bind('l', 'layout', 'next')
	for i, name in ipairs(layout.names) do bind(tostring(i), 'layout', name) end
end

-- Removed lines are virtual. The checked-out source keeps its actual byte positions.
local function draw(s, h)
	local path = s.git.root .. '/' .. h.path
	local buf, anchor
	if h.status == 'D' then
		buf, anchor = s.deleted, 0
		local lines = { 'Deleted · ' .. h.path .. '  (' .. short(s.commits[h.ci].parent) .. ')' }
		vim.list_extend(lines, vim.split(h.patch, '\n', { plain = true }))
		fill(buf, layout.paired(s) and { '' } or lines, { [1] = 'Title' })
	else
		assert(vim.uv.fs_realpath(path) == path and vim.fn.filereadable(path) == 1, 'Review file is unavailable')
		buf = vim.fn.bufadd(path)
		vim.fn.bufload(buf)
		local count = api.nvim_buf_line_count(buf)
		anchor = math.min(h.line, count) - 1
		local row, removed = h.start - 1, {}
		local function flush()
			if #removed == 0 then return end
			api.nvim_buf_set_extmark(buf, ns, math.min(row, count - 1), 0, { virt_lines = removed, virt_lines_above = row > 0 and row < count })
			removed = {}
		end
		for line in (layout.paired(s) and '' or h.patch):gmatch('[^\n]+') do
			local prefix = line:sub(1, 1)
			if prefix == '-' then
				removed[#removed + 1] = { { line, 'DiffDelete' } }
			elseif prefix == '+' or prefix == ' ' then
				flush()
				if prefix == '+' and row < count then
					api.nvim_buf_set_extmark(buf, ns, row, 0, { line_hl_group = 'DiffAdd', sign_text = '+', sign_hl_group = 'DiffAdd' })
				end
				row = row + 1
			end
		end
		flush()
	end
	s.buf, s.anchor = buf, anchor
	api.nvim_win_set_buf(s.right, buf)
	vim.wo[s.right].number, vim.wo[s.right].relativenumber = s.number, s.relative
	api.nvim_win_set_cursor(s.right, { anchor + 1, 0 })
	api.nvim_win_call(s.right, function() vim.cmd('normal! zvzz') end)
	bind_source(s)
end

local function attach(s, focus, view, text)
	local ok, err = pcall(layout.attach, s, focus)
	if not ok then
		-- A small terminal or unavailable parent must not end the review.
		layout.detach(s)
		s.layout, s.hidden.focus = 'focus', true
		if not s.overview then
			clear_source(s)
			draw(s, s.stops[s.index])
		end
		vim.notify('Review layout unavailable: ' .. tostring(err), vim.log.levels.WARN)
	end
	tree(s)
	if text then note(s, text) end
	api.nvim_win_call(s.right, function()
		if view then vim.fn.winrestview(view) end
		if s.before then
			-- The old topline may put the cursor outside the smaller split.
			vim.cmd('normal! zz')
			vim.cmd('syncbind')
		end
	end)
	layout.reanchor(s)
end

local function relayout(s, action, value)
	if s.overview then
		if action == 'layout' then
			layout.select(s, value)
			vim.notify('Next hunk layout: ' .. s.layout)
		else
			vim.notify('Open a hunk to toggle navigation.')
		end
		return
	end
	if api.nvim_win_get_buf(s.right) ~= s.buf then
		error('Return to the review source before changing layout.', 0)
	end
	local view = api.nvim_win_call(s.right, vim.fn.winsaveview)
	local text = s.note
	if action == 'layout' then
		layout.select(s, value)
	else
		s.hidden[s.layout] = not s.hidden[s.layout]
	end
	local focus = layout.detach(s)
	if action == 'nav' and not s.hidden[s.layout] then focus = 1 end
	clear_source(s)
	draw(s, s.stops[s.index])
	attach(s, focus, view, text)
end

local function finish(s)
	checkout.restore(s.git)
	active = nil
	if s.group then api.nvim_del_augroup_by_id(s.group) end
	layout.detach(s)
	clear_source(s)
	publish(s)
	if api.nvim_tabpage_is_valid(s.tab) and #api.nvim_list_tabpages() > 1 then
		vim.cmd('silent! ' .. api.nvim_tabpage_get_number(s.tab) .. 'tabclose')
	end
	for _, buf in ipairs(buffers(s)) do
		if api.nvim_buf_is_valid(buf) then pcall(api.nvim_buf_delete, buf, {}) end
	end
end

local function move(s, action, n)
	if action == 'end' then return finish(s) end
	if not s.owner then error('Review disconnected. Use :PiReview end to restore.', 0) end
	if action == 'commit' and not s.commits[n] then error('No such review commit.', 0) end
	if action == 'layout' or action == 'nav' then return relayout(s, action, n) end
	local focus
	if action == 'overview' then
		focus = layout.detach(s)
		overview(s)
	elseif action == 'mark' then
		if s.overview then error('Open a hunk before marking it.', 0) end
		s.marks[s.index] = not s.marks[s.index] or nil
	elseif action == 'commit' and s.overview then
		s.ci = n
		overview(s)
	else
		if action == 'commit' then n = s.last[n] or s.commits[n].first
		elseif action == 'next' then n = s.overview and s.commits[s.ci].first or s.index + 1
		elseif action == 'back' then n = s.index - 1
		elseif action ~= 'jump' then error('Unknown review action', 0) end
		local h = s.stops[n]
		if not h then error('No hunk in that direction.', 0) end
		checkout.enter(s.git, s.commits[h.ci].oid)
		focus = layout.detach(s)
		clear_source(s)
		s.ci, s.index, s.overview = h.ci, n, false
		s.last[h.ci], s.seen[n] = n, true
		local ok, err = pcall(draw, s, h)
		if not ok then overview(s); vim.notify(tostring(err), vim.log.levels.WARN) end
	end
	if focus then attach(s, focus) else tree(s) end
	publish(s)
end

local function invoke(fn)
	if busy then error('Review transition in progress.', 0) end
	busy = true
	local ok, result = pcall(fn)
	busy = false
	if not ok then error(result, 0) end
	return result
end

function M.command(action, n)
	local s = active
	local ok, err = pcall(invoke, function()
		if not s then error('No active code review.', 0) end
		move(s, action, n)
	end)
	if not ok then vim.notify(tostring(err), vim.log.levels.WARN) end
end

local function scratch()
	local buf = api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = 'hide'
	vim.bo[buf].modifiable = false
	return buf
end

local function start(client, p)
	if active or require('pi-ide.navigation').active() then error('End the current tour or review first.', 0) end
	local range = p.range
	local stops = itinerary(range)
	local git = checkout.begin(range.root)
	local s = { owner = client, id = p.id, rev = -1, git = git, commits = range.commits, stops = stops,
		ci = 1, index = 0, last = {}, marks = {}, seen = {}, origin = git.ref ~= '' and git.ref:sub(12) or short(git.original) }
	vim.cmd('tabnew')
	s.tab, s.right = api.nvim_get_current_tabpage(), api.nvim_get_current_win()
	s.number, s.relative = vim.wo.number, vim.wo.relativenumber
	s.summary, s.deleted, s.list = api.nvim_get_current_buf(), scratch(), scratch()
	vim.bo[s.summary].buftype, vim.bo[s.summary].bufhidden, vim.bo[s.summary].buflisted = 'nofile', 'hide', false
	s.layout, s.hidden, s.columns = 'inline', { focus = true }, {}
	s.parent, s.pickers = scratch(), { scratch(), scratch(), scratch() }
	local function map(buf, key, fn) vim.keymap.set('n', key, fn, { buffer = buf, silent = true, nowait = true }) end
	for _, buf in ipairs(buffers(s)) do
		for i, name in ipairs(layout.names) do
			map(buf, tostring(i), function() M.command('layout', name) end)
		end
		map(buf, 'L', function() M.command('layout', 'next') end)
		map(buf, 'N', function() M.command('nav') end)
		map(buf, 'Q', function() M.command('end') end)
		map(buf, 'O', function()
			if s.overview and s.index > 0 then M.command('jump', s.index) else M.command('overview') end
		end)
		map(buf, 'm', function() M.command('mark') end)
		map(buf, ']h', function() M.command('next') end)
		map(buf, '[h', function() M.command('back') end)
	end
	for col, buf in ipairs(s.pickers) do
		local function shift(delta)
			local win = s.columns[col + delta]
			if win and api.nvim_win_is_valid(win) then api.nvim_set_current_win(win) end
		end
		map(buf, 'h', function() shift(-1) end)
		map(buf, 'l', function() shift(1) end)
		map(buf, '<CR>', function()
			local row = s.items[col][vim.fn.line('.')]
			if row then M.command(row.action, row.value) end
		end)
	end
	map(s.list, '<CR>', function()
		local row = s.targets[vim.fn.line('.')]
		if row then M.command(unpack(row)) end
	end)
	map(s.summary, '<CR>', function()
		local row = s.rows[vim.fn.line('.')]
		if row then M.command('jump', row) end
	end)
	active = s
	overview(s)
	attach(s, 1)
	publish(s)
	s.group = api.nvim_create_augroup('PiIdeReviewLayout', { clear = true })
	api.nvim_create_autocmd({ 'WinResized', 'VimResized', 'WinScrolled' }, { group = s.group, callback = function()
		if active == s and not busy and api.nvim_win_is_valid(s.right) then layout.reanchor(s) end
	end })
	api.nvim_create_autocmd('WinClosed', { group = s.group, pattern = tostring(s.right), once = true, callback = function()
		vim.schedule(function() if active == s then M.command('end') end end)
	end })
	return s
end

function M.active() return active ~= nil end
function M.source_window(win)
	if active and (layout.column(active, win) or win == active.before) and api.nvim_win_is_valid(active.right) then return active.right end
	return win
end

function M.rpc(client, p)
	return invoke(function()
		if p.action == 'start' then return snapshot(start(client, p)) end
		local s = active
		if not s and p.action == 'status' then return { ended = true } end
		if not s or s.owner ~= client or s.id ~= p.id then error('No matching code review.', 0) end
		if p.action == 'status' then return snapshot(s) end
		if p.revision ~= s.rev then error('Stale review position. Do not retry automatically.', 0) end
		if p.action == 'note' then return { shown = note(s, p.note) } end
		move(s, p.action, p.index)
		return snapshot(s)
	end)
end

function M.disconnect(client_id)
	local s = active
	if not s or (client_id and (not s.owner or client_id ~= s.owner.id)) then return end
	s.owner = nil
	local ok, err = pcall(invoke, function() finish(s) end)
	if not ok then vim.notify('Review paused: ' .. tostring(err) .. ' Resolve changes and :PiReview end to return to ' .. s.origin, vim.log.levels.WARN) end
end

return M
