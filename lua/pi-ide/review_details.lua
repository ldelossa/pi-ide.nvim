-- Commit details popup for review selectors: author, dates and the message.
-- Preview with `d`, focus with a second `d`; moving the selector cursor, or
-- q/Esc/Ctrl-[ inside, dismisses it. Never changes the review position.
local M = {}
local api = vim.api
local hint_style = require('pi-ide.review_hint_style')
local ns = api.nvim_create_namespace('pi-ide-review-details')
local current

local function valid(win) return win and api.nvim_win_is_valid(win) end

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

local function person(name, email)
	if not name or name == '' then return nil end
	return name .. (email and email ~= '' and (' <' .. email .. '>') or '')
end

-- Lines and highlight marks for one commit or the All changes summary.
-- Short labels for well-known Git trailers; other keys show as written.
local trailer_labels = {
	['co-authored-by'] = 'Co-author', ['signed-off-by'] = 'Signed-off', ['reviewed-by'] = 'Reviewed',
	['acked-by'] = 'Acked', ['tested-by'] = 'Tested', ['reported-by'] = 'Reported',
	['suggested-by'] = 'Suggested', ['helped-by'] = 'Helped', ['cc'] = 'Cc',
}

-- Lines and highlight marks for one commit or the All changes summary.
function M.content(s, ci, now)
	now = now or os.time()
	local lines, marks, fields = {}, {}, {}
	-- Header fields are collected first so the label column fits the longest label.
	local function field(label, value, muted) fields[#fields + 1] = { label, value, muted } end
	local function flush()
		local width = 9
		for _, f in ipairs(fields) do width = math.max(width, vim.fn.strdisplaywidth(f[1])) end
		for _, f in ipairs(fields) do
			local head = f[1] .. string.rep(' ', width - vim.fn.strdisplaywidth(f[1]) + 1)
			lines[#lines + 1] = head .. f[2]
			marks[#marks + 1] = { #lines, 0, #head, 'PiIdeReviewHintMuted' }
			if f[3] then
				local at = (head .. f[2]):find(f[3], #head + 1, true)
				if at then marks[#marks + 1] = { #lines, at - 1, at - 1 + #f[3], 'PiIdeReviewHintMuted' } end
			end
		end
		fields = {}
	end
	local function dated(label, iso)
		local text, epoch = M.date(iso)
		if not text then return end
		local ago = '(' .. relative(now - epoch) .. ')'
		field(label, text .. ' ' .. ago, ago)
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
		field('Range', all.parent:sub(1, 8) .. '..' .. all.oid:sub(1, 8))
		field('Commits', tostring(#s.commits))
		if #authors > 0 then field(#authors == 1 and 'Author' or 'Authors', table.concat(authors, ', ')) end
		if first then
			local span = first[2] == last[2] and first[2] or (first[2] .. ' – ' .. last[2])
			local ago = '(' .. relative(now - last[1]) .. ')'
			field('Dates', span .. ' ' .. ago, ago)
		end
		flush()
		lines[#lines + 1] = ''
		local width = #tostring(#s.commits)
		for i, c in ipairs(s.commits) do
			local number = ('%' .. width .. 'd  '):format(i)
			lines[#lines + 1] = number .. c.subject
			marks[#marks + 1] = { #lines, 0, #number, 'PiIdeReviewHintMuted' }
		end
		return lines, marks, 'All changes', all.parent:sub(1, 8) .. '..' .. all.oid:sub(1, 8)
	end
	local c = s.commits[ci]
	local author = person(c.author, c.authorEmail)
	if author then field('Author', author, c.authorEmail and c.authorEmail ~= '' and ('<' .. c.authorEmail .. '>') or nil) end
	dated('Date', c.authorDate)
	local committer = person(c.committer, c.committerEmail)
	if committer and (committer ~= author or (c.committerDate and c.committerDate ~= c.authorDate)) then
		local text = M.date(c.committerDate)
		field('Committer', committer .. (text and (' (' .. text .. ')') or ''), text and ('(' .. text .. ')') or nil)
	end
	if type(c.trailers) == 'table' then
		for _, t in ipairs(c.trailers) do
			if type(t) == 'table' and type(t.key) == 'string' and type(t.value) == 'string' then
				local email = t.value:match('(<[^<>]+>)%s*$')
				field(trailer_labels[t.key:lower()] or t.key, t.value, email)
			end
		end
	end
	flush()
	if #lines > 0 then lines[#lines + 1] = '' end
	local text = type(c.description) == 'string' and c.description ~= '' and c.description
		or (c.message ~= nil and c.message ~= '' and c.message or c.subject)
	local message = vim.split(text:gsub('\r', ''), '\n', { plain = true })
	lines[#lines + 1] = message[1]
	marks[#marks + 1] = { #lines, 0, #message[1], 'PiIdeReviewCurrentCommit' }
	local body = vim.list_slice(message, 2)
	while body[1] and vim.trim(body[1]) == '' do table.remove(body, 1) end
	if #body > 0 then
		lines[#lines + 1] = ''
		vim.list_extend(lines, body)
	end
	local state = s.git and s.git.head == c.oid and 'checked out' or 'preview'
	return lines, marks, ('Commit %d/%d'):format(ci, #s.commits), c.oid:sub(1, 8) .. ' · ' .. state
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

-- Show a popup beside `owner` at its cursor row. `source` is the review
-- source window, whose palette the shared hint colors are derived against.
-- `key` identifies the content (a commit number, or 'help'); pressing `again`
-- on the same content focuses the popup.
function M.show(s, owner, key, lines, marks, title, location, source, again)
	M.close()
	local buf = s.buffers:ensure('details', { label = 'Commit details' })
	require('pi-ide.owned_buffers').set_lines(buf, lines)
	api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for _, m in ipairs(marks) do
		if m[3] > m[2] then api.nvim_buf_set_extmark(buf, ns, m[1] - 1, m[2], { end_col = m[3], hl_group = m[4] }) end
	end
	local pos = api.nvim_win_get_position(owner)
	local room = vim.o.columns - (pos[2] + api.nvim_win_get_width(owner) + 1)
	local width = 0
	for _, line in ipairs(lines) do width = math.max(width, vim.fn.strdisplaywidth(line)) end
	width = math.max(width, vim.fn.strdisplaywidth(title .. '  ' .. location)) + 2
	local col = pos[2] + api.nvim_win_get_width(owner) + 1
	if room - 1 >= 24 then width = math.min(width, 74, room - 1)
	else
		-- No room beside a wide window (e.g. the source): overlay its right side.
		width = math.min(width, 74, vim.o.columns - 2)
		col = math.max(0, vim.o.columns - width - 1)
	end
	if width < 24 then return false end
	local cursor = api.nvim_win_get_cursor(owner)
	local maximum = math.max(4, math.floor(vim.o.lines / 2))
	again = again or 'd'
	local config = { relative = 'editor', row = 0, col = col,
		width = width, height = 2, style = 'minimal', zindex = 70, focusable = true,
		border = hint_style.border(), footer = hint_style.footer(width, { { again, 'Focus' }, { 'q', 'Close' } }), footer_pos = 'left' }
	local win = api.nvim_open_win(buf, false, config)
	require('pi-ide.peek_surface').fix(win)
	vim.wo[win].wrap, vim.wo[win].linebreak, vim.wo[win].cursorline = true, true, false
	hint_style.apply(win, source, title, location)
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
	current = { win = win, buf = buf, owner = owner, cursor = cursor, key = key, group = group, config = config }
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
	for _, k in ipairs({ 'q', '<Esc>', '<C-[>', again }) do
		vim.keymap.set('n', k, function() M.close(true) end, { buffer = buf, silent = true, nowait = true })
	end
	return true
end

function M.open(s, owner, ci, source, again)
	local lines, marks, title, location = M.content(s, ci)
	return M.show(s, owner, ci, lines, marks, title, location, source, again)
end

-- Pressing the key again on the same content focuses the open popup.
local function refocus()
	local footer = hint_style.footer(current.config.width, { { 'q', 'Close' }, { 'Esc', 'Back' } })
	current.config.footer = footer
	api.nvim_win_set_config(current.win, current.config)
	hint_style.pad(current.win)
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
	for _, entry in ipairs(entries) do width = math.max(width, vim.fn.strdisplaywidth(entry[1])) end
	for _, entry in ipairs(entries) do
		local head = entry[1] .. string.rep(' ', width - vim.fn.strdisplaywidth(entry[1]) + 2)
		lines[#lines + 1] = head .. entry[2]
		marks[#marks + 1] = { #lines, 0, #entry[1], 'PiIdeReviewHintKey' }
	end
	return M.show(s, owner, 'help', lines, marks, 'Review keys', '', source, again)
end

return M
