-- Commit details popup for review selectors: author, dates and the message.
-- Preview with `d`, focus with a second `d`; moving the selector cursor, or
-- q/Esc/Ctrl-[ inside, dismisses it. Never changes the review position.
local M = {}
local api = vim.api
local hint_style = require('pi-ide.review_hint_style')
local ns = api.nvim_create_namespace('pi-ide-review-details')
local current

local function valid(win) return win and api.nvim_win_is_valid(win) end

-- The configured copy key (review.keys.copy), or nil when disabled.
local function keys_copy()
	local view = require('pi-ide.review_keys').get()
	return view.copy and view.copy[1]
end

-- Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant).
local function days(y, m, d)
	y = m <= 2 and y - 1 or y
	local era = math.floor(y / 400)
	local yoe = y - era * 400
	local doy = math.floor((153 * (m + (m > 2 and -3 or 9)) + 2) / 5) + d - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	return era * 146097 + doe - 719468
end

local function relative(seconds)
	if seconds < 0 then return 'in the future' end
	local steps = { { 60, 'second' }, { 3600, 'minute', 60 }, { 86400, 'hour', 3600 }, { 86400 * 30, 'day', 86400 },
		{ 86400 * 365, 'month', 86400 * 30 } }
	if seconds < 60 then return 'just now' end
	for i = 2, #steps do
		if seconds < steps[i][1] then
			local n = math.floor(seconds / steps[i][3])
			return ('%d %s%s ago'):format(n, steps[i][2], n == 1 and '' or 's')
		end
	end
	local n = math.floor(seconds / (86400 * 365))
	return ('%d year%s ago'):format(n, n == 1 and '' or 's')
end

-- 2026-12-16T14:03:05-05:00 -> "2026-12-16 14:03 -0500", epoch seconds.
function M.date(iso)
	if type(iso) ~= 'string' then return nil end
	local y, mo, d, h, mi, se, zone = iso:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$')
	if not y then return nil end
	local offset, label = 0, '+0000'
	local sign, oh, om = zone:match('^([+-])(%d%d):(%d%d)$')
	if sign then
		offset = (tonumber(oh) * 3600 + tonumber(om) * 60) * (sign == '-' and -1 or 1)
		label = sign .. oh .. om
	elseif zone ~= 'Z' then return nil end
	local epoch = days(tonumber(y), tonumber(mo), tonumber(d)) * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(se) - offset
	return ('%s-%s-%s %s:%s %s'):format(y, mo, d, h, mi, label), epoch, ('%s-%s-%s'):format(y, mo, d)
end

-- Short labels for well-known Git trailers; other keys show as written.
local trailer_labels = {
	['co-authored-by'] = 'Co-author', ['signed-off-by'] = 'Signed-off', ['reviewed-by'] = 'Reviewed',
	['acked-by'] = 'Acked', ['tested-by'] = 'Tested', ['reported-by'] = 'Reported',
	['suggested-by'] = 'Suggested', ['helped-by'] = 'Helped', ['cc'] = 'Cc',
}

M.WIDTH = 80

local function display(text) return vim.fn.strdisplaywidth(text) end

-- Greedy word wrap by display width. A word longer than the width (a URL,
-- a long identifier) keeps its own line instead of being split.
local function wrap(words, width, first, rest, out)
	local line = first
	local fresh = true
	for _, word in ipairs(words) do
		if fresh then line, fresh = line .. word, false
		elseif display(line) + 1 + display(word) <= width then line = line .. ' ' .. word
		else out[#out + 1] = line; line = rest .. word end
	end
	if not fresh then out[#out + 1] = line end
end

-- Git messages are usually hard-wrapped at 72 columns; rejoin paragraphs and
-- wrap them to the popup. Blank lines, indented code, quotes and list items
-- keep their structure. Returns lines plus the 1-based indexes of code lines.
function M.reflow(text_lines, width)
	local out, code = {}, {}
	local words, first, rest = nil, '', ''
	local function flush()
		if words then wrap(words, width, first, rest, out) end
		words, first, rest = nil, '', ''
	end
	for _, raw in ipairs(text_lines) do
		local line = raw:gsub('%s+$', '')
		local marker = line:match('^(%s*[-*+]%s+)') or line:match('^(%s*%d+[.)]%s+)')
		if line == '' then
			flush(); out[#out + 1] = ''
		elseif line:match('^\t') or line:match('^    ') then
			flush(); out[#out + 1] = line; code[#out] = true
		elseif line:match('^%s*>') then
			flush(); out[#out + 1] = line
		elseif marker then
			flush()
			words, first, rest = vim.split(vim.trim(line:sub(#marker + 1)), '%s+', { trimempty = true }), marker, string.rep(' ', display(marker))
		else
			words = words or {}
			vim.list_extend(words, vim.split(vim.trim(line), '%s+', { trimempty = true }))
		end
	end
	flush()
	while out[#out] == '' do table.remove(out) end
	return out, code
end

-- Lines and highlight marks for one commit or the All changes summary,
-- wrapped for `width` text columns. Returns lines, marks, header title and
-- the header's right-hand location.
function M.content(s, ci, now, width)
	now = now or os.time()
	width = width or M.WIDTH - 2
	local lines, marks, fields = {}, {}, {}
	-- field(label, value, muted...): muted substrings of value are dimmed.
	local function field(label, value, ...) fields[#fields + 1] = { label, value, { ... } } end
	local function flush()
		local column = 0
		for _, f in ipairs(fields) do column = math.max(column, display(f[1])) end
		for _, f in ipairs(fields) do
			local head = f[1] .. string.rep(' ', column - display(f[1]) + 2)
			lines[#lines + 1] = head .. f[2]
			marks[#marks + 1] = { #lines, 0, #head, 'PiIdeReviewHintSubtle' }
			for _, part in ipairs(f[3]) do
				local group = 'PiIdeReviewHintSubtle'
				if type(part) == 'table' then part, group = part[1], part[2] end
				local at = part ~= '' and (head .. f[2]):find(part, #head + 1, true)
				if at then marks[#marks + 1] = { #lines, at - 1, at - 1 + #part, group } end
			end
		end
		fields = {}
	end
	local function rule()
		lines[#lines + 1] = string.rep('─', width)
		marks[#marks + 1] = { #lines, 0, #lines[#lines], 'PiIdeReviewHintRule' }
	end
	local function when(iso)
		local text, epoch = M.date(iso)
		if not text then return nil end
		return relative(now - epoch), text
	end
	-- "Name  email" with the email dimmed; trailer values keep their text.
	local function person(name, email)
		if not name or name == '' then return nil end
		if email and email ~= '' then return name .. '  ' .. email, email end
		return name
	end
	if ci == 0 then
		local all, authors, seen, first, last = s.all, {}, {}, nil, nil
		for _, c in ipairs(s.commits) do
			local who = c.author
			if who and who ~= '' and not seen[who] then seen[who] = true; authors[#authors + 1] = who end
			local _, epoch, day = M.date(c.authorDate)
			if epoch then
				if not first or epoch < first[1] then first = { epoch, day } end
				if not last or epoch > last[1] then last = { epoch, day } end
			end
		end
		field('Commits', tostring(#s.commits))
		if #authors > 0 then field(#authors == 1 and 'Author' or 'Authors', table.concat(authors, ', ')) end
		if first then
			local span = first[2] == last[2] and first[2] or (first[2] .. ' – ' .. last[2])
			local ago = relative(now - last[1])
			field('Dates', ago .. ' · ' .. span, ' · ' .. span)
		end
		flush()
		rule()
		local number = #tostring(#s.commits)
		for i, c in ipairs(s.commits) do
			local head = ('%' .. number .. 'd  '):format(i)
			local hash = '  ' .. c.oid:sub(1, 8)
			local subject = c.subject
			local room = width - display(head) - display(hash)
			if display(subject) > room then subject = vim.fn.strcharpart(subject, 0, math.max(1, room - 1)) .. '…' end
			lines[#lines + 1] = head .. subject .. string.rep(' ', math.max(0, room - display(subject))) .. hash
			marks[#marks + 1] = { #lines, 0, #head, 'PiIdeReviewHintSubtle' }
			marks[#marks + 1] = { #lines, #lines[#lines] - #hash, #lines[#lines], 'PiIdeReviewHintSubtle' }
		end
		return lines, marks, 'All changes', all.parent:sub(1, 8) .. '..' .. all.oid:sub(1, 8)
	end
	local c = s.commits[ci]
	local author, author_email = person(c.author, c.authorEmail)
	if author then field('Author', author, author_email or '') end
	local ago, stamp = when(c.authorDate)
	if ago then field('Authored', ago .. ' · ' .. stamp, ' · ' .. stamp) end
	-- Committed only when it differs; "same person" when only the date does.
	local same = (c.committer or '') == (c.author or '') and (c.committerEmail or '') == (c.authorEmail or '')
	local cago, cstamp = when(c.committerDate)
	if not same then
		local who, email = person(c.committer, c.committerEmail)
		if who then
			local value = who .. (cago and (' · ' .. cago) or '')
			field('Committed', value, email or '', cago and (' · ' .. cago) or '')
		end
	elseif cstamp and cstamp ~= stamp then
		field('Committed', cago .. ' · ' .. cstamp .. ', same person', ' · ' .. cstamp .. ', same person')
	end
	-- Every trailer is kept; a trailing <email> is shown dimmed.
	if type(c.trailers) == 'table' then
		for _, t in ipairs(c.trailers) do
			if type(t) == 'table' and type(t.key) == 'string' and type(t.value) == 'string' then
				local email = t.value:match('(<[^<>]+>)%s*$')
				field(trailer_labels[t.key:lower()] or t.key, t.value, email or '')
			end
		end
	end
	if c.merge then
		local count = c.mergedCount or (type(c.merged) == 'table' and #c.merged) or 0
		field('Merge', ('first-parent diff · brings in %d commit%s'):format(count, count == 1 and '' or 's'), ' · brings in')
	end
	local checked = s.git and s.git.head == c.oid
	field('State', checked and 'checked out' or 'preview, not checked out',
		checked and { 'checked out', 'PiIdeReviewHintAdded' } or 'preview, not checked out')
	flush()
	rule()
	local text = type(c.description) == 'string' and c.description ~= '' and c.description
		or (c.message ~= nil and c.message ~= '' and c.message or c.subject)
	local message = vim.split(text:gsub('\r', ''), '\n', { plain = true })
	-- The subject is the header; the body starts after its blank line.
	local body = vim.list_slice(message, 2)
	while body[1] and vim.trim(body[1]) == '' do table.remove(body, 1) end
	if #body == 0 then
		lines[#lines + 1] = 'No description.'
		marks[#marks + 1] = { #lines, 0, #lines[#lines], 'PiIdeReviewHintSubtle' }
	end
	local flowed, code = M.reflow(body, width)
	for i, line in ipairs(flowed) do
		lines[#lines + 1] = line
		if code[i] then marks[#marks + 1] = { #lines, 0, #line, 'PiIdeReviewHintCode' } end
	end
	-- The commits a merge brought in, after the message.
	if c.merge and type(c.merged) == 'table' and #c.merged > 0 then
		rule()
		for i, m in ipairs(c.merged) do
			if i > 20 then break end
			local hash = m.oid:sub(1, 8) .. '  '
			local subject = m.subject
			if display(hash .. subject) > width then subject = vim.fn.strcharpart(subject, 0, math.max(1, width - display(hash) - 1)) .. '…' end
			lines[#lines + 1] = hash .. subject
			marks[#marks + 1] = { #lines, 0, #hash, 'PiIdeReviewHintSubtle' }
		end
		local more = (c.mergedCount or #c.merged) - math.min(20, #c.merged)
		if more > 0 then
			lines[#lines + 1] = ('… %d more'):format(more)
			marks[#marks + 1] = { #lines, 0, #lines[#lines], 'PiIdeReviewHintSubtle' }
		end
	end
	return lines, marks, c.subject, ('%s · %d/%d'):format(c.oid:sub(1, 8), ci, #s.commits)
end

function M.is_open() return current ~= nil and valid(current.win) end
function M.is_window(win) return current ~= nil and current.win == win end
function M.key() return current and current.key end

function M.close(restore)
	local c = current
	current = nil
	if not c then return end
	if c.group then pcall(api.nvim_del_augroup_by_id, c.group) end
	if valid(c.win) then pcall(api.nvim_win_close, c.win, true) end
	if restore and valid(c.owner) then
		api.nvim_set_current_win(c.owner)
		pcall(api.nvim_win_set_cursor, c.owner, c.cursor)
	end
end

function M.focus()
	if not M.is_open() then return false end
	api.nvim_set_current_win(current.win)
	current.focused = true
	return true
end

local function pages(win, height)
	local total = api.nvim_win_text_height(win, {}).all
	if total <= height then return nil end
	local top = vim.fn.line('w0', win)
	local above = top > 1 and api.nvim_win_text_height(win, { end_row = top - 2 }).all or 0
	local count = math.ceil(total / height)
	return ('%d/%d'):format(math.min(count, math.floor(above / height) + 1), count)
end

local function footer(c)
	local hints = c.focused and { { 'q', 'Close' }, { 'Esc', 'Back' } } or { { c.again, 'Focus' }, { 'q', 'Close' } }
	if c.copy then table.insert(hints, 1, { c.copy_key, c.copy_label }) end
	return hint_style.footer(c.config.width, hints, pages(c.win, c.height))
end

local function redraw_footer(c)
	if not c or not valid(c.win) then return end
	c.config.footer = footer(c)
	api.nvim_win_set_config(c.win, c.config)
	hint_style.pad(c.win)
end

-- Show a popup beside `owner` at its cursor row. `source` is the review
-- source window, whose palette the shared hint colors are derived against.
-- `key` identifies the content (a commit number, or 'help'); pressing `again`
-- on the same content focuses the popup. `build(text_width)` returns lines,
-- marks, title and location. opts.copy: text that `c` copies (a hash).
function M.show(s, owner, key, build, source, again, opts)
	opts = opts or {}
	M.close()
	local pos = api.nvim_win_get_position(owner)
	local room = vim.o.columns - (pos[2] + api.nvim_win_get_width(owner) + 1)
	local col = pos[2] + api.nvim_win_get_width(owner) + 1
	local available = math.min(M.WIDTH, room - 1)
	if room - 1 < 24 then
		-- No room beside a wide window (e.g. the source): overlay its right side.
		available = math.min(M.WIDTH, vim.o.columns - 2)
	end
	if available < 24 then return false end
	-- One padding cell on the left (foldcolumn) and one on the right.
	local lines, marks, title, location = build(available - 2)
	local width = 0
	for _, line in ipairs(lines) do width = math.max(width, display(line)) end
	width = math.min(available, math.max(width, display(title .. '  ' .. (location or ''))) + 2)
	if room - 1 < 24 then col = math.max(0, vim.o.columns - width - 1) end
	local buf = s.buffers:ensure('details', { label = 'Commit details' })
	require('pi-ide.owned_buffers').set_lines(buf, lines)
	api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for _, m in ipairs(marks) do
		if m[3] > m[2] then api.nvim_buf_set_extmark(buf, ns, m[1] - 1, m[2], { end_col = m[3], hl_group = m[4] }) end
	end
	local cursor = api.nvim_win_get_cursor(owner)
	local maximum = math.max(4, math.floor(vim.o.lines / 2))
	again = again or 'd'
	local config = { relative = 'editor', row = 0, col = col,
		width = width, height = 2, style = 'minimal', zindex = 70, focusable = true,
		border = hint_style.border(), footer = hint_style.footer(width, { { 'q', 'Close' } }), footer_pos = 'left' }
	local win = api.nvim_open_win(buf, false, config)
	require('pi-ide.peek_surface').fix(win)
	vim.wo[win].wrap, vim.wo[win].linebreak, vim.wo[win].cursorline = true, true, false
	hint_style.apply(win, source, title, location, true)
	-- Header (winbar) and footer (border) rows add two rows around the text.
	local text = api.nvim_win_text_height(win, { max_height = maximum }).all
	local height = math.min(text, maximum - 2)
	-- Editor-relative: the header row sits on the owner row's screen line.
	local line = vim.fn.screenpos(owner, cursor[1], 1).row - 1
	local total = height + 2
	local row = math.max(0, math.min(line, vim.o.lines - vim.o.cmdheight - 1 - total))
	config.row, config.height = row, height + 1
	api.nvim_win_set_config(win, config)
	hint_style.pad(win)
	local group = api.nvim_create_augroup('PiIdeReviewDetails', { clear = true })
	local copy_key = opts.copy and keys_copy()
	current = { win = win, buf = buf, owner = owner, cursor = cursor, key = key, group = group, config = config,
		again = again, height = height + 1, copy = copy_key and opts.copy, copy_key = copy_key, copy_label = opts.copy_label or 'Copy hash' }
	redraw_footer(current)
	api.nvim_create_autocmd('CursorMoved', { group = group, buffer = api.nvim_win_get_buf(owner), callback = function()
		local c = current
		if c and not c.focused and api.nvim_get_current_win() == c.owner
			and not vim.deep_equal(api.nvim_win_get_cursor(c.owner), c.cursor) then M.close() end
	end })
	api.nvim_create_autocmd('WinLeave', { group = group, callback = function()
		local c = current
		if c and c.focused and api.nvim_get_current_win() == c.win then vim.schedule(function() if current == c then M.close() end end) end
	end })
	api.nvim_create_autocmd({ 'WinClosed' }, { group = group, callback = function(event)
		local c = current
		if c and (tonumber(event.match) == c.owner or tonumber(event.match) == c.win) then vim.schedule(function() if current == c then M.close() end end) end
	end })
	-- The scroll position follows the focused popup.
	api.nvim_create_autocmd('WinScrolled', { group = group, callback = function()
		local c = current
		if c and vim.v.event[tostring(c.win)] then redraw_footer(c) end
	end })
	for _, k in ipairs({ 'q', '<Esc>', '<C-[>', again }) do
		vim.keymap.set('n', k, function() M.close(true) end, { buffer = buf, silent = true, nowait = true })
	end
	if copy_key then
		local function copy() M.copy() end
		vim.keymap.set('n', copy_key, copy, { buffer = buf, silent = true, nowait = true, desc = 'Pi review: copy hash' })
	end
	return true
end

-- c: copy the commit hash (or range) to the clipboard and the unnamed register.
function M.copy()
	local c = current
	if not c or not c.copy then return false end
	vim.fn.setreg('"', c.copy)
	if vim.fn.has('clipboard') == 1 then pcall(vim.fn.setreg, '+', c.copy) end
	vim.notify('Copied ' .. (c.copy:find('%.%.') and c.copy or c.copy:sub(1, 8) .. '…'))
	return true
end

function M.open(s, owner, ci, source, again)
	local copy = ci == 0 and (s.all.parent .. '..' .. s.all.oid) or s.commits[ci].oid
	return M.show(s, owner, ci, function(width) return M.content(s, ci, nil, width) end, source, again,
		{ copy = copy, copy_label = ci == 0 and 'Copy range' or 'Copy hash' })
end

-- Pressing the key again on the same content focuses the open popup.
local function refocus()
	current.focused = true
	redraw_footer(current)
	return M.focus()
end

-- `d` on a commit row: open, focus on the second press, or reopen elsewhere.
function M.toggle(s, owner, ci, source, again)
	if M.is_open() and current.owner == owner and current.key == ci then return refocus() end
	return M.open(s, owner, ci, source, again)
end

-- `?`: the active review keys for this pane, in the same popup style.
function M.help(s, owner, source, entries, again)
	if M.is_open() and current.owner == owner and current.key == 'help' then return refocus() end
	local lines, marks, width = {}, {}, 0
	for _, entry in ipairs(entries) do width = math.max(width, display(entry[1])) end
	for _, entry in ipairs(entries) do
		local head = entry[1] .. string.rep(' ', width - display(entry[1]) + 2)
		lines[#lines + 1] = head .. entry[2]
		marks[#marks + 1] = { #lines, 0, #entry[1], 'PiIdeReviewHintAccent' }
	end
	return M.show(s, owner, 'help', function() return lines, marks, 'Review keys', '' end, source, again)
end

return M
