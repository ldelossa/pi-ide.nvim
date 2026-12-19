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
local guard = require('pi-ide.review_guard')
local review_marks = require('pi-ide.review_marks')
local keys = require('pi-ide.review_keys')
local ns = api.nvim_create_namespace('pi-ide-code-review')
local active
local busy = false
-- Defined with the pane key bindings below.
local show_help, pane_actions

local function valid_oid(s)
	return type(s) == 'string' and (#s == 40 or #s == 64) and s:match('^%x+$')
end

local function safe_path(path)
	return type(path) == 'string' and path ~= '' and not path:find('^/') and not path:find('[%c]') and not ('/' .. path .. '/'):find('/%.%./')
end

local function hunk_valid(h)
	assert(safe_path(h.path), 'Unsafe path')
	-- A renamed file's parent side lives at its old path.
	if h.oldPath == vim.NIL then h.oldPath = nil end
	assert(h.oldPath == nil or safe_path(h.oldPath), 'Unsafe path')
	assert(h.start >= 1 and h.line >= h.start and type(h.patch) == 'string', 'Invalid hunk')
end

-- Binary, symlink, submodule and mode-only changes: listed, never navigable.
local function skipped_valid(list)
	if list == nil or list == vim.NIL then return {} end
	assert(type(list) == 'table', 'Invalid skipped files')
	for _, item in ipairs(list) do
		assert(type(item.path) == 'string' and item.path ~= '' and not item.path:find('[%c]')
			and type(item.reason) == 'string' and #item.reason <= 40 and not item.reason:find('[%c]'), 'Invalid skipped file')
	end
	return list
end

local function itinerary(range)
	local previous, stops = range.base, {}
	for ci, commit in ipairs(range.commits) do
		assert(valid_oid(commit.oid) and valid_oid(previous) and commit.parent == previous, 'Invalid review chain')
		commit.skipped = skipped_valid(commit.skipped)
		assert(type(commit.subject) == 'string' and not commit.subject:find('[%c]') and (#commit.hunks > 0 or #commit.skipped > 0), 'Invalid commit')
		-- A commit with only unsupported files has an overview but no hunks to open.
		previous, commit.first = commit.oid, #commit.hunks > 0 and #stops + 1 or nil
		for _, h in ipairs(commit.hunks) do
			hunk_valid(h)
			h.ci, h.index = ci, #stops + 1
			stops[h.index] = h
		end
	end
	assert(previous == range.head and #stops > 0, 'No reviewable text changes in this range')
	-- All changes: one pseudo-commit from the base to the tip. Its stops follow
	-- the per-commit stops so existing hunk numbers stay stable.
	local all = range.all
	if all ~= nil and all ~= vim.NIL then
		assert(type(all) == 'table' and all.oid == range.head and all.parent == range.base and #all.hunks > 0, 'Invalid combined review')
		all.skipped = skipped_valid(all.skipped)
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
	-- hinted tells Pi whether the editor still holds the open hunk's hint.
	local update = vim.tbl_extend('force', snapshot(s), { hinted = s.note ~= nil })
	if s.owner then require('pi-ide.server.init').send_notification(s.owner, 'code_review_changed', update) end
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

-- The source/overview pane header. Pi's progress text (what is being
-- prepared, or what failed) sits before the revision metadata; it never
-- reserves rows, so code does not move.
local function source_header(s, title, meta)
	if title then s.header = { title, meta } end
	if not s.header or not api.nvim_win_is_valid(s.right) then return end
	local right = s.header[2]
	if s.waiting then right = s.waiting .. '  ' .. right end
	style.header(s.right, s.header[1], right)
end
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

-- Reviewed progress for one commit (or All changes): '✓' when complete,
-- 'reviewed/total' once started, nothing before.
local function progress(s, cm)
	local done = 0
	for _, h in ipairs(cm.hunks) do if s.marks[h.index] then done = done + 1 end end
	if done == 0 or #cm.hunks == 0 then return nil end
	return done == #cm.hunks and '✓' or ('%d/%d'):format(done, #cm.hunks)
end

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
	-- The hash and checkout state live in the d details; the tree marks the
	-- checked-out commit with * instead of a metadata row.
	local function children(cm)
		local files, order = {}, {}
		for _, h in ipairs(cm.hunks) do
			if not files[h.path] then files[h.path] = {}; order[#order + 1] = h.path end
			table.insert(files[h.path], h)
		end
		local skipped = cm.skipped or {}
		for fi, path in ipairs(order) do
			local last_file = fi == #order and #skipped == 0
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
		-- Unsupported files: visible so nothing is silently missing, but not choices.
		for si, item in ipairs(skipped) do
			meta(si == #skipped and '  └─ ' or '  ├─ ', '⊘ ' .. item.path .. ' · ' .. item.reason)
		end
	end
	local done, total = reviewed(s)
	style.header(s.left, 'Review', ('%d/%d reviewed'):format(done, total))
	add(' ' .. style.range(s) .. (' · %d commit%s'):format(#s.commits, #s.commits == 1 and '' or 's'), nil, 'PiIdeReviewMeta')
	if s.all then
		local open = s.ci == 0
		entry('', open and '▾ ◆' or '▸ ◆', 'All changes', s.all.hunks, nil, { 'commit', 0 }, 'commit', open,
			{ gap = 2, icon_group = open and 'PiIdeReviewHeaderTitle' or 'PiIdeReviewMeta', suffix = progress(s, s.all) })
		if open then selected = #lines; children(s.all) end
	end
	local number = #tostring(#s.commits)
	-- Dense tree: numbered commits, guides from the open commit to its files
	-- and hunks, and hunk state glyphs only on hunk rows.
	for ci, cm in ipairs(s.commits) do
		local open = ci == s.ci
		local icon = (open and '▾' or '▸') .. (s.git.head == cm.oid and '*' or ' ') .. string.rep(' ', number - #tostring(ci)) .. ci
		entry('', icon, cm.subject, cm.hunks, nil, { 'commit', ci }, 'commit', open,
			{ gap = 2, icon_group = open and 'PiIdeReviewHeaderTitle' or 'PiIdeReviewMeta', suffix = progress(s, cm) })
		if open then
			selected = #lines
			children(cm)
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
	s.buf, s.note, s.waiting = nil, nil, nil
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
			local label = h.oldPath and (h.oldPath .. ' → ' .. file) or file
			local value, color = style.row(width, h.status, label, style.stats(cm.hunks,file), 1, s.digits, {kind='file'})
			lines[#lines+1],colors[#lines+1]=value,color
			s.rows[#lines]=h.index
			first=first or #lines
		end
		local value,color=style.row(width,mark(s,h.index),('L%d %s'):format(h.line,preview(h)),style.stats({h}),2,s.digits,
			{kind='hunk',line_digits=s.line_digits,suffix=provenance(h)})
		lines[#lines+1],colors[#lines+1]=value,color
		s.rows[#lines]=h.index
	end
	for _, item in ipairs(cm.skipped or {}) do
		lines[#lines+1] = style.fit(' ⊘  ' .. item.path .. ' · ' .. item.reason .. ', not reviewable', api.nvim_win_get_width(s.right))
		colors[#lines] = 'PiIdeReviewMeta'
	end
	-- A merge is reviewed against its first parent; the commits it brought in
	-- are listed for context, not stepped through.
	if cm.merge and type(cm.merged) == 'table' then
		local width = api.nvim_win_get_width(s.right)
		vim.list_extend(lines, { '', (' Merges %d commit%s'):format(cm.mergedCount or #cm.merged, (cm.mergedCount or #cm.merged) == 1 and '' or 's') })
		colors[#lines] = 'PiIdeReviewMeta'
		for i, m in ipairs(cm.merged) do
			if i > 20 then break end
			lines[#lines+1] = style.fit('   ' .. short(m.oid) .. '  ' .. m.subject, width)
			colors[#lines] = { marks = { { 3, 11, 'PiIdeReviewMeta' } } }
		end
		local more = (cm.mergedCount or #cm.merged) - math.min(20, #cm.merged)
		if more > 0 then lines[#lines+1] = ('   … %d more'):format(more); colors[#lines] = 'PiIdeReviewMeta' end
	end
	vim.list_extend(lines, {'', #cm.hunks > 0 and ' Preview only · Enter opens a hunk' or ' No reviewable text changes in this commit', ' Q restores ' .. s.origin})
	fill(s.summary,lines,colors)
	api.nvim_win_set_buf(s.right,s.summary)
	vim.wo[s.right].number,vim.wo[s.right].relativenumber=false,false
	vim.wo[s.right].winhl='Normal:PiIdeReviewNormal,EndOfBuffer:PiIdeReviewNormal,WinBar:PiIdeReviewHeader'
	source_header(s,s.ci == 0 and 'All changes' or ('Commit %d/%d'):format(s.ci,#s.commits),short(cm.oid))
	api.nvim_win_set_cursor(s.right,{view and math.min(view.lnum,#lines) or first or 1,0})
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
	local _, source = keys.get()
	local actions = {
		nav = function() M.command('nav') end, layout_next = function() M.command('layout', 'next') end,
		note = function() M.command('note') end,
		scroll_down = function() notes.scroll('<C-e>') end, scroll_up = function() notes.scroll('<C-y>') end,
		explanation = function() M.command('explanation') end, explain = function() M.command('explain') end,
		layout_inline = function() M.command('layout', 'inline') end, layout_stacked = function() M.command('layout', 'stacked') end,
		layout_split = function() M.command('layout', 'split') end, help = function() M.command('help') end,
	}
	for name, list in pairs(source) do
		for _, key in ipairs(list) do
			-- The user's own buffer mappings always win in a real source file.
			local occupied = api.nvim_buf_call(s.buf, function() return vim.fn.maparg(key, 'n') ~= '' end)
			if not occupied and actions[name] then
				vim.keymap.set('n', key, function()
					if active == s and api.nvim_get_current_win() == s.right then actions[name]() end
				end, { buffer = s.buf, silent = true, desc = 'Pi review: ' .. name })
				table.insert(s.source_keys, key)
			end
		end
	end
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
	source_header(s,title,where)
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
	notes.set_hints(nil)
	if s.group then api.nvim_del_augroup_by_id(s.group) end
	guard.close(s)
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
			-- Showing never takes focus; the hint is read and scrolled from outside.
			s.note_hidden=false;note(s,s.note,true)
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
		review_marks.save(s, s.index, s.marks[s.index])
	elseif action == 'commit' then
		-- Choosing a commit always opens its overview (also from a hunk, and for
		-- a commit with only unsupported files); hunks are one Enter or ]h away.
		if not s.overview then focus = layout.detach(s) end
		s.ci = n
		overview(s)
	else
		if action == 'next_unreviewed' or action == 'back_unreviewed' then
			-- The nearest unmarked hunk in this scope (commits or All changes), no wrap.
			local first, last = scope_stops(s)
			local step = action == 'next_unreviewed' and 1 or -1
			local from = s.overview and (step == 1 and first - 1 or last + 1) or s.index
			n = nil
			for i = from + step, step == 1 and last or first, step do
				if not s.marks[i] then n = i; break end
			end
			if not n then error('No unreviewed hunk in that direction.', 0) end
		elseif action == 'next' then
			if s.overview then
				-- From an overview, the next hunk is this commit's first, or the next commit that has one.
				n = scope(s, s.ci).first
				for ci = s.ci + 1, s.ci == 0 and 0 or #s.commits do n = n or s.commits[ci].first end
			else n = s.index + 1 end
		elseif action == 'back' then n = s.index - 1
		elseif action ~= 'jump' then error('Unknown review action', 0) end
		local h = s.stops[n]
		-- next/back stay within All changes or within the per-commit itinerary.
		if h and action ~= 'jump' and action ~= 'commit' and (h.ci == 0) ~= (s.ci == 0) then h = nil end
		if not h then error('No hunk in that direction.', 0) end
		-- Reopening the current hunk changes nothing: no redraw, which would drop
		-- its hint, and no new position. It only brings the hunk and hint back.
		if not s.overview and n == s.index then
			s.note_hidden = false
			if s.note then note(s, s.note, true) end
			return
		end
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
	if action == 'explain' then
		-- Pi regenerates the current hint or explanation (and resumes after a model change).
		local s = active
		if not s or not s.owner then vim.notify('No code review is open.', vim.log.levels.INFO) return end
		require('pi-ide.server.init').send_notification(s.owner, 'code_review_explain', { id = s.id })
		return
	end
	if action == 'explanation' then
		-- Pi expands or collapses its latest explanation card.
		local s = active
		if not s or not s.owner then vim.notify('No code review is open.', vim.log.levels.INFO) return end
		require('pi-ide.server.init').send_notification(s.owner, 'code_review_explanation', { id = s.id })
		return
	end
	if action == 'help' then
		local s = active
		if not s then return end
		local info = require('pi-ide.owned_buffers').info(api.nvim_get_current_buf())
		local role = info and info.role or 'source'
		local ok, err = pcall(show_help, s, role == 'overview' and 'overview' or pane_actions[role] and role or 'source')
		if not ok then vim.notify(tostring(err), vim.log.levels.WARN) end
		return
	end
	if action == 'recover' then
		local ok, err = pcall(checkout.recover)
		if not ok then vim.notify(tostring(err), vim.log.levels.WARN) end
		return
	end
	local s = active
	local ok, err = pcall(invoke, function()
		if not s then error('No active code review.', 0) end
		move(s, action, n)
	end)
	if not ok then vim.notify(tostring(err), vim.log.levels.WARN) end
end

local labels = { overview = 'Review overview', tree = 'Review changes', commits = 'Commits', files = 'Files', hunks = 'Hunks', parent = 'Parent snapshot', deleted = 'Deleted file' }

-- Keys that make sense in each review pane; the help popup lists the same set.
pane_actions = {
	common = { 'next', 'back', 'next_unreviewed', 'back_unreviewed', 'mark', 'overview', 'note', 'nav',
		'layout_next', 'layout_inline', 'layout_stacked', 'layout_split', 'scroll_down', 'scroll_up', 'help', 'explanation', 'explain', 'quit' },
	tree = { 'open', 'details' }, commits = { 'open', 'details', 'pane_right' },
	files = { 'open', 'details', 'pane_left', 'pane_right' }, hunks = { 'open', 'details', 'pane_left' }, overview = { 'open' },
}

local function pane_keys(role)
	local list = vim.list_extend(vim.deepcopy(pane_actions[role] or {}), pane_actions.common)
	local order = {}
	for i, action in ipairs(keys.actions) do order[action[1]] = i end
	table.sort(list, function(a, b) return order[a] < order[b] end)
	return list
end

-- Help rows for a pane: { 'keys', 'description' } in definition order.
local function help_entries(role)
	local view, source = keys.get()
	local described = {}
	for _, action in ipairs(keys.actions) do described[action[1]] = action[3] end
	local entries = {}
	if role == 'source' then
		for _, action in ipairs(keys.source_actions) do
			if #source[action[1]] > 0 then entries[#entries + 1] = { table.concat(source[action[1]], ' '), action[3] } end
		end
		return entries
	end
	for _, name in ipairs(pane_keys(role)) do
		if #view[name] > 0 then entries[#entries + 1] = { table.concat(view[name], ' '), described[name] } end
	end
	return entries
end

function show_help(s, role)
	local view, source = keys.get()
	local again = (role == 'source' and source.help or view.help)[1]
	details.help(s, api.nvim_get_current_win(), s.right, help_entries(role), again)
end

local function bind_view(s, buf, role)
	local view = keys.get()
	local col = ({ commits = 1, files = 2, hunks = 3 })[role]
	local function shift(delta)
		local win = s.columns[col + delta]
		if win and api.nvim_win_is_valid(win) then api.nvim_set_current_win(win) end
	end
	local function details_for(row) if row then details.toggle(s, api.nvim_get_current_win(), row, s.right, view.details[1]) end end
	local handlers = {
		next = function() M.command('next') end,
		back = function() M.command('back') end,
		next_unreviewed = function() M.command('next_unreviewed') end,
		back_unreviewed = function() M.command('back_unreviewed') end,
		mark = function() M.command('mark') end,
		overview = function() if s.overview and s.index > 0 then M.command('jump', s.index) else M.command('overview') end end,
		note = function() M.command('note') end,
		nav = function() M.command('nav') end,
		layout_next = function() M.command('layout', 'next') end,
		layout_inline = function() M.command('layout', 'inline') end,
		layout_stacked = function() M.command('layout', 'stacked') end,
		layout_split = function() M.command('layout', 'split') end,
		scroll_down = function() notes.scroll('<C-e>') end,
		scroll_up = function() notes.scroll('<C-y>') end,
		help = function() show_help(s, role) end,
		explanation = function() M.command('explanation') end,
		explain = function() M.command('explain') end,
		quit = function() M.command('end') end,
		pane_left = function() shift(-1) end,
		pane_right = function() shift(1) end,
		open = function()
			if col then
				local row = s.items and s.items[col] and s.items[col][vim.fn.line('.')]
				if row and row.action then M.command(row.action, row.value) end
			elseif role == 'tree' then
				local row = s.targets and s.targets[vim.fn.line('.')]
				if row then M.command(unpack(row)) end
			elseif role == 'overview' then
				local row = s.rows and s.rows[vim.fn.line('.')]
				if row then M.command('jump', row) end
			end
		end,
		-- d on a commit, file or hunk row shows the commit that row belongs to.
		details = function()
			local action, value
			if col then
				local row = s.items and s.items[col] and s.items[col][vim.fn.line('.')]
				if row then action, value = row.action, row.value end
			else
				local row = s.targets and s.targets[vim.fn.line('.')]
				if row then action, value = row[1], row[2] end
			end
			if action == 'jump' then value = s.stops[value] and s.stops[value].ci; action = value and 'commit' end
			details_for(action == 'commit' and value)
		end,
	}
	for _, name in ipairs(pane_keys(role)) do
		for _, key in ipairs(view[name]) do
			vim.keymap.set('n', key, function() if active == s then handlers[name]() end end,
				{ buffer = buf, silent = true, nowait = true, desc = 'Pi review: ' .. name })
		end
	end
end

local function start(client, p)
	if active or require('pi-ide.navigation').active() then error('End the current tour or review first.', 0) end
	local range = p.range
	local stops = itinerary(range)
	local git = checkout.begin(range.root)
	local oids = {}
	for _, commit in ipairs(range.commits) do oids[#oids + 1] = commit.oid end
	checkout.track(git, oids)
	local s = { owner = client, id = p.id, rev = -1, git = git, commits = range.commits, all = range.all, stops = stops,
		commit_stops = range.all and range.all.first - 1 or #stops,
		ci = 1, index = 0, last = {}, marks = {}, seen = {}, origin = git.ref ~= '' and git.ref:sub(12) or short(git.original),
		layout = 'inline', hidden = {}, columns = {}, pickers = {} }
	s.buffers = owned.new('review', s.id)
	s.scope = function(ci) return scope(s, ci) end
	s.reviewed = function() return (reviewed(s)) end
	s.position = function() return position(s) end
	s.progress = function(cm) return progress(s, cm) end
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
		-- Restore marks from earlier reviews of the exact same hunks.
		pcall(review_marks.load, s)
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
		-- The hint's footer lists the keys that work from the focused window.
		notes.set_hints(function(win)
			local view, source = keys.get()
			local function label(key) return (key:gsub('^<(.*)>$', '%1')) end
			local function pair(down, up)
				if not down or not up then return down and label(down) or up and label(up) end
				local a, b = label(down), label(up)
				return a:sub(1, -2) == b:sub(1, -2) and (a .. '/' .. b:sub(-1)) or (a .. '/' .. b)
			end
			local info = owned.info(api.nvim_win_get_buf(win))
			local set = info and pane_actions[info.role] and view or source
			local hints = {}
			if set.note[1] then hints[#hints + 1] = { label(set.note[1]), 'Hide' } end
			local scroll = pair(set.scroll_down[1], set.scroll_up[1])
			if scroll then hints[#hints + 1] = { scroll, 'Scroll' } end
			if set.explanation[1] then hints[#hints + 1] = { label(set.explanation[1]), 'More in Pi' } end
			return hints
		end)
		guard.install(s, {
			busy = function() return busy or active ~= s end,
			expected = function(win)
				if win == s.right then return s.overview and s.summary or s.buf end
				if win == s.before then return s.parent end
			end,
			restored = function()
				if s.note and not s.note_hidden then note(s, s.note, false) end
				layout.follow_note(s)
			end,
		})
	end)
	if not ok then
		if active == s then active = nil end
		pcall(checkout.restore, s.git)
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
-- Completion data for :PiReview commit/jump.
function M._session() return active end
-- Test hook: the active review's reviewed marks by stop index.
function M._marks() return active and active.marks or {} end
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
		-- A hint belongs to a hunk, not to one revision: with an index it is
		-- accepted while that hunk is still open, so an unrelated revision bump
		-- cannot drop it. Without one (older Pi), the revision must match.
		if p.action == 'note' then
			local current = p.index == nil and p.revision == s.rev or p.index ~= nil and p.index == s.index
			if s.overview or not current then error('Stale review position. Do not retry automatically.', 0) end
			return { shown = note(s, p.note, false) }
		end
		-- Progress belongs to the open hunk or overview, like a hint.
		if p.action == 'progress' then
			local text = p.progress
			assert(type(text) == 'string' and #text <= 120 and not text:find('[%c]'), 'Invalid review progress')
			local current = p.overview == true and s.overview and p.commit == s.ci
				or p.overview == false and not s.overview and p.index == s.index
			if not current then error('Stale review position. Do not retry automatically.', 0) end
			s.waiting = text ~= '' and text or nil
			source_header(s)
			return { shown = true }
		end
		if p.revision ~= s.rev then error('Stale review position. Do not retry automatically.', 0) end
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
