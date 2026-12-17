-- Read-only review UI. The selected row and the committed visit are different:
-- only Enter (or a navigation command) can move the checkout.
local M = {}
local api = vim.api
local checkout = require('pi-ide.review_checkout')
local layout = require('pi-ide.review_layout')
local notes = require('pi-ide.review_note')
local style = require('pi-ide.review_style')
local menu = require('pi-ide.menu')
local owned = require('pi-ide.owned_buffers')
local surface = require('pi-ide.peek_surface')
local details = require('pi-ide.review_details')
local ns = api.nvim_create_namespace('pi-ide-code-review')
local active
local busy = false

local function valid_oid(s)
	return type(s) == 'string' and (#s == 40 or #s == 64) and s:match('^%x+$')
end

local function hunk_valid(h)
	assert(h.path ~= '' and not h.path:find('^/') and not h.path:find('[%c]') and not ('/' .. h.path .. '/'):find('/%.%./'), 'Unsafe path')
	assert(h.start >= 1 and h.line >= h.start and type(h.patch) == 'string', 'Invalid hunk')
end

local function itinerary(range)
	local previous, stops = range.base, {}
	for ci, commit in ipairs(range.commits) do
		assert(valid_oid(commit.oid) and valid_oid(previous) and commit.parent == previous, 'Invalid review chain')
		assert(type(commit.subject) == 'string' and not commit.subject:find('[%c]') and #commit.hunks > 0, 'Invalid commit')
		previous, commit.first = commit.oid, #stops + 1
		for _, h in ipairs(commit.hunks) do
			hunk_valid(h)
			h.ci, h.index = ci, #stops + 1
			stops[h.index] = h
		end
	end
	assert(previous == range.head and #stops > 0, 'Invalid review range')
	-- All changes: one pseudo-commit from the base to the tip. Its stops follow
	-- the per-commit stops so existing hunk numbers stay stable.
	local all = range.all
	if all ~= nil and all ~= vim.NIL then
		assert(type(all) == 'table' and all.oid == range.head and all.parent == range.base and #all.hunks > 0, 'Invalid combined review')
		all.first, all.subject = #stops + 1, 'All changes'
		for _, h in ipairs(all.hunks) do
			hunk_valid(h)
			if h.commits ~= nil and h.commits ~= vim.NIL then
				for _, n in ipairs(h.commits) do assert(type(n) == 'number' and n % 1 == 0 and range.commits[n], 'Invalid provenance') end
			else h.commits = nil end
			h.ci, h.index = 0, #stops + 1
			stops[h.index] = h
		end
	else range.all = nil end
	return stops
end

local function snapshot(s)
	return { id = s.id, revision = s.rev, index = s.index, overview = s.overview, commit = s.ci,
		reviewed = s.reviewed and s.reviewed() or 0, ended = active ~= s }
end

local function publish(s)
	s.rev = s.rev + 1
	if s.owner then require('pi-ide.server.init').send_notification(s.owner, 'code_review_changed', snapshot(s)) end
end

local function fill(buf, lines, highlights)
	owned.set_lines(buf, lines)
	api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for row, hl in pairs(highlights or {}) do
		if type(hl) == 'string' then hl = { hl = hl } end
		if hl.hl then api.nvim_buf_set_extmark(buf, ns, row - 1, 0, { line_hl_group = hl.hl }) end
		for _, mark in ipairs(hl.marks or {}) do
			if mark[1] < #(lines[row] or '') then
				api.nvim_buf_set_extmark(buf, ns, row - 1, mark[1], { end_col = math.min(mark[2], #lines[row]), hl_group = mark[3] })
			end
		end
	end
end

local function short(oid) return oid:sub(1, 8) end
local function mark(s, i)
	if i == s.index and not s.overview then return '●' end
	if s.marks[i] then return '✓' end
	return s.seen[i] and '·' or '○'
end

local function preview(h)
	-- A Git @@ header can refer to the *previous* function, not the changed one.
	local text = h.patch:match('\n%+([^\n]+)') or h.patch:match('\n%-([^\n]+)') or ''
	local compact = vim.trim(text):gsub('%s+', ' ')
	return vim.fn.strcharpart(compact, 0, 80)
end

local function scope(s, ci) if ci == 0 then return s.all end return s.commits[ci] end

-- Hunk position and reviewed count within the current scope: the per-commit
-- itinerary, or All changes with its own numbering and marks.
local function position(s)
	local cm = scope(s, s.ci)
	if s.ci == 0 then return s.index - cm.first + 1, #cm.hunks end
	return s.index, s.commit_stops
end
local function scope_stops(s)
	if s.ci == 0 then return s.all.first, s.all.first + #s.all.hunks - 1 end
	return 1, s.commit_stops
end
local function reviewed(s)
	local first, last, count = scope_stops(s)
	count = 0
	for i in pairs(s.marks) do if i >= first and i <= last then count = count + 1 end end
	return count, last - first + 1
end
local function provenance(h) return h.commits and table.concat(h.commits, ',') or nil end

local function tree(s)
	if #s.columns > 0 then return layout.populate(s, fill, mark, preview) end
	if not s.left or not api.nvim_win_is_valid(s.left) or not s.list or not api.nvim_buf_is_valid(s.list)
		or api.nvim_win_get_buf(s.left) ~= s.list then return end
	local width = api.nvim_win_get_width(s.left)
	local lines, colors, targets = {}, {}, {}
	local function add(text, action, hl)
		lines[#lines + 1] = style.fit(text, width)
		targets[#lines], colors[#lines] = action, hl
	end
	local function entry(guide, icon, label, hunks, path, action, kind, current, extra)
		local text, color = style.row(width, icon, label, style.stats(hunks, path), 0, s.digits,
			vim.tbl_extend('force', { kind = kind, current = current, line_digits = s.line_digits, guide = guide }, extra or {}))
		add(text, action, color)
	end
	local function meta(guide, text)
		local value = style.fit(guide .. text, width)
		lines[#lines + 1] = value
		colors[#lines] = { marks = {
			{ 0, math.min(#guide, #value), 'PiIdeReviewGuide' }, { math.min(#guide, #value), #value, 'PiIdeReviewMeta' } } }
	end
	local selected
	-- Files and hunks of the open scope, connected to it by tree guides.
	local function children(cm, label)
		local files, order = {}, {}
		for _, h in ipairs(cm.hunks) do
			if not files[h.path] then files[h.path] = {}; order[#order + 1] = h.path end
			table.insert(files[h.path], h)
		end
		meta('  │  ', short(cm.oid) .. ' · ' .. label)
		for fi, path in ipairs(order) do
			local last_file = fi == #order
			local first = files[path][1]
			entry(last_file and '  └─ ' or '  ├─ ', first.status, path, cm.hunks, path, { 'jump', first.index }, 'file',
				not s.overview and s.stops[s.index].path == path)
			for hi, h in ipairs(files[path]) do
				local guide = (last_file and '     ' or '  │  ') .. (hi == #files[path] and '└─ ' or '├─ ')
				local current = h.index == s.index and not s.overview
				entry(guide, mark(s, h.index), ('L%d %s'):format(h.line, preview(h)), { h }, nil, { 'jump', h.index }, 'hunk', current,
					{ icon_group = current and 'PiIdeReviewHeaderTitle' or 'PiIdeReviewMeta', suffix = provenance(h) })
				if current then selected = #lines end
			end
		end
	end
	local done, total = reviewed(s)
	style.header(s.left, 'Review', ('%d/%d reviewed'):format(done, total))
	add(' ' .. style.range(s) .. (' · %d commit%s'):format(#s.commits, #s.commits == 1 and '' or 's'), nil, 'PiIdeReviewMeta')
	if s.all then
		local open = s.ci == 0
		entry('', open and '▾ ◆' or '▸ ◆', 'All changes', s.all.hunks, nil, { 'commit', 0 }, 'commit', open,
			{ gap = 2, icon_group = open and 'PiIdeReviewHeaderTitle' or 'PiIdeReviewMeta' })
		if open then selected = #lines; children(s.all, 'branch tip') end
	end
	local number = #tostring(#s.commits)
	-- Dense tree: numbered commits, guides from the open commit to its files
	-- and hunks, and hunk state glyphs only on hunk rows.
	for ci, cm in ipairs(s.commits) do
		local open = ci == s.ci
		local icon = (open and '▾ ' or '▸ ') .. string.rep(' ', number - #tostring(ci)) .. ci
		entry('', icon, cm.subject, cm.hunks, nil, { 'commit', ci }, 'commit', open,
			{ gap = 2, icon_group = open and 'PiIdeReviewHeaderTitle' or 'PiIdeReviewMeta' })
		if open then
			selected = #lines
			children(cm, s.git.head == cm.oid and 'checked out' or 'preview')
		end
	end
	style.footer(s.left, lines, colors, 'Enter Open  d Details  m Reviewed')
	s.targets = targets
	fill(s.list, lines, colors)
	menu.attach(s.left, { selectable = function(row) return s.targets[row] ~= nil end })
	api.nvim_win_set_cursor(s.left, { selected or 1, 0 })
end

local function clear_source(s)
	details.close()
	notes.reset()
	for _, key in ipairs(s.source_keys or {}) do
		if api.nvim_buf_is_valid(s.buf) then pcall(vim.keymap.del, 'n', key, { buffer = s.buf }) end
	end
	s.source_keys = nil
	if s.buf and api.nvim_buf_is_valid(s.buf) then api.nvim_buf_clear_namespace(s.buf, ns, 0, -1) end
	s.buf, s.note = nil, nil
end

local function overview(s, refresh)
	local view
	if refresh then
		if not s.summary or not api.nvim_buf_is_valid(s.summary) or api.nvim_win_get_buf(s.right)~=s.summary then return end
		view=api.nvim_win_call(s.right,vim.fn.winsaveview)
	else clear_source(s) end
	s.summary = s.ensure('overview')
	s.overview = true
	local cm = scope(s, s.ci)
	local span = s.ci == 0 and ' ' .. short(cm.parent) .. ' → ' .. short(cm.oid) .. (' · %d commits'):format(#s.commits)
		or ' ' .. short(cm.parent) .. ' → ' .. short(cm.oid)
	local lines = { cm.subject, span, '', ' Files and hunks' }
	local colors = { [1] = 'PiIdeReviewCurrentCommit', [2] = 'PiIdeReviewMeta', [4] = 'PiIdeReviewMeta' }
	local file, first
	s.rows = {}
	for _, h in ipairs(cm.hunks) do
		local width = api.nvim_win_get_width(s.right)
		if h.path ~= file then
			file = h.path
			local value, color = style.row(width, h.status, file, style.stats(cm.hunks,file), 1, s.digits, {kind='file'})
			lines[#lines+1],colors[#lines+1]=value,color
			s.rows[#lines]=h.index
			first=first or #lines
		end
		local value,color=style.row(width,mark(s,h.index),('L%d %s'):format(h.line,preview(h)),style.stats({h}),2,s.digits,
			{kind='hunk',line_digits=s.line_digits,suffix=provenance(h)})
		lines[#lines+1],colors[#lines+1]=value,color
		s.rows[#lines]=h.index
	end
	vim.list_extend(lines, {'', ' Preview only · Enter opens a hunk', ' Q restores ' .. s.origin})
	fill(s.summary,lines,colors)
	api.nvim_win_set_buf(s.right,s.summary)
	vim.wo[s.right].number,vim.wo[s.right].relativenumber=false,false
	vim.wo[s.right].winhl='Normal:PiIdeReviewNormal,EndOfBuffer:PiIdeReviewNormal,WinBar:PiIdeReviewHeader'
	style.header(s.right,s.ci == 0 and 'All changes' or ('Commit %d/%d'):format(s.ci,#s.commits),short(cm.oid))
	api.nvim_win_set_cursor(s.right,{view and math.min(view.lnum,#lines) or first,0})
	menu.attach(s.right,{selectable=function(row) return s.rows[row]~=nil end})
	if view then api.nvim_win_call(s.right,function() vim.fn.winrestview(view) end) end
end

local function note(s, text, reveal)
	if s.overview or not s.buf or not api.nvim_buf_is_valid(s.buf) then return false end
	assert(type(text) == 'string' and #text <= 32768 and not text:find('%z'), 'Invalid review explanation')
	s.note = text
	if text == '' or s.note_hidden then notes.close(); return false end
	local at, total = position(s)
	local title = (s.ci == 0 and 'All changes · Hunk %d/%d' or 'Hunk %d/%d'):format(at, total)
	local location = ('%s:%d'):format(vim.fn.fnamemodify(s.stops[s.index].path, ':t'), s.anchor + 1)
	return notes.show(s.right, s.note_line, text, title, function(height)
		layout.pad_note(s, height)
	end, function() s.note_hidden = true end, location, s.buffers, reveal, s.note_after)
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
	bind('e', 'note')
	for i, name in ipairs(layout.names) do bind(tostring(i), 'layout', name) end
end

-- Removed lines are virtual. The checked-out source keeps its actual byte positions.
local function draw(s, h)
	local path = s.git.root .. '/' .. h.path
	local buf, anchor
	if h.status == 'D' then
		s.deleted = s.ensure('deleted', { path = h.path, revision = scope(s, h.ci).parent, readonly = true })
		buf, anchor = s.deleted, 0
		local lines = { 'Deleted · ' .. h.path .. '  (' .. short(scope(s, h.ci).parent) .. ')' }
		vim.list_extend(lines, vim.split(h.patch, '\n', { plain = true }))
		fill(buf, layout.paired(s) and { '' } or lines, { [1] = 'Title' })
		s.note_line=layout.paired(s) and 1 or math.min(3,api.nvim_buf_line_count(buf));s.note_after=false
		notes.prepare(buf,s.right,s.note_line,s.buffers,false)
	else
		assert(vim.uv.fs_realpath(path) == path and vim.fn.filereadable(path) == 1, 'Review file is unavailable')
		buf = vim.fn.bufadd(path)
		vim.fn.bufload(buf)
		local count = api.nvim_buf_line_count(buf)
		anchor = math.min(h.line, count) - 1
		s.note_line,s.note_after=anchor+1,h.line>count
		notes.prepare(buf,s.right,s.note_line,s.buffers,s.note_after)
		local row, removed, added = h.start - 1, {}, 0
		local function sign(at, text, group, hl, priority)
			local opts = { sign_text = text, sign_hl_group = group, priority = priority or 200 }
			if not layout.paired(s) then opts.line_hl_group = hl end
			api.nvim_buf_set_extmark(buf, ns, math.max(0, math.min(at, count - 1)), 0, opts)
		end
		local function flush()
			for i = 1, added do
				local changed = i <= #removed
				sign(row + i - 1, '┃', changed and 'PiIdeReviewChanged' or 'PiIdeReviewAdded', changed and 'DiffChange' or 'DiffAdd')
			end
			if #removed > 0 and not layout.paired(s) then
				api.nvim_buf_set_extmark(buf, ns, math.min(row, count - 1), 0,
					{ virt_lines = removed, virt_lines_above = row < count })
			end
			if #removed > added then
				if added > 0 then sign(row + added - 1, '~', 'PiIdeReviewChanged', 'DiffChange', 210)
				else sign(row - 1, row == 0 and '▔' or '▁', 'PiIdeReviewDeleted', nil, 210) end
			end
			row, removed, added = row + added, {}, 0
		end
		for line in h.patch:gmatch('[^\n]+') do
			local prefix = line:sub(1, 1)
			if prefix == '-' then removed[#removed + 1] = { { line, 'DiffDelete' } }
			elseif prefix == '+' then added = added + 1
			elseif prefix == ' ' then flush(); row = row + 1 end
		end
		flush()
	end
	s.buf, s.anchor = buf, anchor
	api.nvim_win_set_buf(s.right, buf)
	if buf == s.deleted then owned.syntax(s.right, h.path, 'diff') end
	vim.wo[s.right].number, vim.wo[s.right].relativenumber = s.number, s.relative
	vim.wo[s.right].winhl, vim.wo[s.right].signcolumn = s.winhl, 'yes:1'
	local title = (h.status=='D' and 'Deleted · ' or '') .. vim.fn.fnamemodify(h.path, ':t')
	local where = h.ci == 0 and short(s.all.oid) .. ' · all changes'
		or short(s.commits[h.ci].oid) .. (' · %d/%d'):format(h.ci,#s.commits)
	style.header(s.right,title,where)
	api.nvim_win_set_cursor(s.right, { anchor + 1, 0 })
	api.nvim_win_call(s.right, function() vim.cmd('normal! zvzz') end)
	bind_source(s)
end

local function attach(s, focus, view, text)
	local ok, err = pcall(layout.attach, s, focus)
	if not ok then
		-- A small terminal or unavailable parent must not end the review.
		layout.detach(s)
		s.layout, s.hidden.inline = 'inline', true
		if not s.overview then
			clear_source(s)
			draw(s, s.stops[s.index])
		end
		vim.notify('Review layout unavailable: ' .. tostring(err), vim.log.levels.WARN)
	end
	if s.overview then overview(s,true) end
	tree(s)
	api.nvim_win_call(s.right, function()
		if view then vim.fn.winrestview(view) end
		if s.before then
			-- The old topline may put the cursor outside the smaller split.
			vim.cmd('normal! zz')
			vim.cmd('syncbind')
		end
	end)
	if not s.overview then
		surface.before_anchor(s.right,s.note_line,3,true,s.note_after)
	end
	if text then note(s, text, true) end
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
	local text, note_view = s.note, notes.save()
	local in_note = notes.is_window(api.nvim_get_current_win())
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
	notes.restore(note_view)
	if in_note then notes.focus() end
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
	s.buffers:close()
end

local function move(s, action, n)
	if action == 'end' then return finish(s) end
	if not s.owner then error('Review disconnected. Use :PiReview end to restore.', 0) end
	if action == 'commit' and not scope(s, n) then error('No such review commit.', 0) end
	if action == 'layout' or action == 'nav' then return relayout(s, action, n) end
	if action == 'note' then
		if s.overview then error('Open a hunk before showing its explanation.', 0) end
		if not s.note then s.note_hidden=not s.note_hidden;notes.close()
		elseif s.note_hidden or not notes.is_open() or notes.offscreen() then
			s.note_hidden=false;if note(s,s.note,true) then notes.focus() end
		else s.note_hidden=true;notes.close() end
		return
	end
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
		if action == 'commit' then n = s.last[n] or scope(s, n).first
		elseif action == 'next' then n = s.overview and scope(s, s.ci).first or s.index + 1
		elseif action == 'back' then n = s.index - 1
		elseif action ~= 'jump' then error('Unknown review action', 0) end
		local h = s.stops[n]
		-- next/back stay within All changes or within the per-commit itinerary.
		if h and action ~= 'jump' and action ~= 'commit' and (h.ci == 0) ~= (s.ci == 0) then h = nil end
		if not h then error('No hunk in that direction.', 0) end
		checkout.enter(s.git, scope(s, h.ci).oid)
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

local labels = { overview = 'Review overview', tree = 'Review changes', commits = 'Commits', files = 'Files', hunks = 'Hunks', parent = 'Parent snapshot', deleted = 'Deleted file' }

local function bind_view(s, buf, role)
	local function map(key, fn)
		vim.keymap.set('n', key, function() if active == s then fn() end end, { buffer = buf, silent = true, nowait = true })
	end
	for i, name in ipairs(layout.names) do map(tostring(i), function() M.command('layout', name) end) end
	map('L', function() M.command('layout', 'next') end)
	map('N', function() M.command('nav') end)
	map('E', function() M.command('note') end)
	map('<C-u>', function() notes.scroll('<C-y>') end)
	map('<C-d>', function() notes.scroll('<C-e>') end)
	map('Q', function() M.command('end') end)
	map('O', function()
		if s.overview and s.index > 0 then M.command('jump', s.index) else M.command('overview') end
	end)
	map('m', function() M.command('mark') end)
	map(']h', function() M.command('next') end)
	map('[h', function() M.command('back') end)
	local col = ({ commits = 1, files = 2, hunks = 3 })[role]
	if col then
		local function shift(delta)
			local win = s.columns[col + delta]
			if win and api.nvim_win_is_valid(win) then api.nvim_set_current_win(win) end
		end
		map('h', function() shift(-1) end)
		map('l', function() shift(1) end)
		map('<CR>', function()
			local row = s.items and s.items[col] and s.items[col][vim.fn.line('.')]
			if row and row.action then M.command(row.action, row.value) end
		end)
		if role == 'commits' then
			map('d', function()
				local row = s.items and s.items[1] and s.items[1][vim.fn.line('.')]
				if row and row.action == 'commit' then details.toggle(s, api.nvim_get_current_win(), row.value, s.right) end
			end)
		end
	elseif role == 'tree' then
		map('<CR>', function() local row = s.targets and s.targets[vim.fn.line('.')]; if row then M.command(unpack(row)) end end)
		map('d', function()
			local row = s.targets and s.targets[vim.fn.line('.')]
			if row and row[1] == 'commit' then details.toggle(s, api.nvim_get_current_win(), row[2], s.right) end
		end)
	elseif role == 'overview' then
		map('<CR>', function() local row = s.rows and s.rows[vim.fn.line('.')]; if row then M.command('jump', row) end end)
	end
end

local function start(client, p)
	if active or require('pi-ide.navigation').active() then error('End the current tour or review first.', 0) end
	local range = p.range
	local stops = itinerary(range)
	local git = checkout.begin(range.root)
	local s = { owner = client, id = p.id, rev = -1, git = git, commits = range.commits, all = range.all, stops = stops,
		commit_stops = range.all and range.all.first - 1 or #stops,
		ci = 1, index = 0, last = {}, marks = {}, seen = {}, origin = git.ref ~= '' and git.ref:sub(12) or short(git.original),
		layout = 'inline', hidden = {}, columns = {}, pickers = {} }
	s.buffers = owned.new('review', s.id)
	s.scope = function(ci) return scope(s, ci) end
	s.reviewed = function() return (reviewed(s)) end
	s.position = function() return position(s) end
	s.ensure = function(role, options)
		local opts = vim.tbl_extend('force', { label = labels[role] or role }, options or {})
		local buf, fresh = s.buffers:ensure(role, opts)
		if fresh then bind_view(s, buf, role) end
		return buf, fresh
	end
	local ok, err = pcall(function()
		vim.cmd('tabnew')
		s.tab, s.right = api.nvim_get_current_tabpage(), api.nvim_get_current_win()
		s.initial_buf = api.nvim_get_current_buf()
		s.number, s.relative, s.winhl = vim.wo.number, vim.wo.relativenumber, vim.wo.winhl
		local totals = style.stats(stops)
		s.digits = math.max(1, #tostring(totals.added), #tostring(totals.deleted))
		local line = 1; for _,h in ipairs(stops) do line=math.max(line,h.line) end
		s.line_digits=math.max(2,#tostring(line))
		s.summary = s.buffers:adopt('overview', s.initial_buf, { label = labels.overview })
		bind_view(s, s.summary, 'overview')
		active = s
		overview(s)
		attach(s, 1)
		publish(s)
		s.group = api.nvim_create_augroup('PiIdeReviewLayout', { clear = true })
		local pending=false
		local function refresh()
			if active~=s or busy or pending or not api.nvim_win_is_valid(s.right) then return end
			pending=true
			vim.schedule(function()
				if active~=s or busy or not api.nvim_win_is_valid(s.right) then pending=false;return end
				if s.overview then overview(s,true) end
				tree(s)
				if s.note and not s.note_hidden then note(s,s.note,false) end
				layout.follow_note(s)
				pending=false
			end)
		end
		api.nvim_create_autocmd({'WinResized','VimResized','WinScrolled'},{group=s.group,callback=function(event)
			if event.event=='WinScrolled' and not vim.v.event[tostring(s.right)] then return end
			refresh()
		end})
		api.nvim_create_autocmd('OptionSet',{group=s.group,pattern={'number','relativenumber','numberwidth','signcolumn','foldcolumn','statuscolumn','wrap'},callback=function()
			if api.nvim_get_current_win()==s.right then refresh() end
		end})
		api.nvim_create_autocmd('WinClosed', { group = s.group, pattern = tostring(s.right), once = true, callback = function()
			vim.schedule(function() if active == s then M.command('end') end end)
		end })
	end)
	if not ok then
		if active == s then active = nil end
		if s.group then pcall(api.nvim_del_augroup_by_id, s.group) end
		pcall(layout.detach, s)
		if s.tab and api.nvim_tabpage_is_valid(s.tab) and #api.nvim_list_tabpages() > 1 then
			pcall(vim.cmd, 'silent! ' .. api.nvim_tabpage_get_number(s.tab) .. 'tabclose')
		end
		s.buffers:close()
		local initial = s.initial_buf
		if initial and api.nvim_buf_is_valid(initial) and api.nvim_buf_get_name(initial)=='' and not vim.bo[initial].modified
			and api.nvim_buf_line_count(initial)==1 and api.nvim_buf_get_lines(initial,0,1,false)[1]=='' then
			pcall(api.nvim_buf_delete, initial, { force = true })
		end
		pcall(publish, s)
		error(err)
	end
	return s
end

function M.active() return active ~= nil end
function M.source_window(win)
	if active and (layout.column(active, win) or win == active.before or notes.is_window(win)) and api.nvim_win_is_valid(active.right) then return active.right end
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
		if p.action == 'note' then return { shown = note(s, p.note, false) } end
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
