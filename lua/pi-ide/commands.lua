-- User commands: :Pi, :PiReview and :PiWalk, each with subcommands,
-- completion that follows the word being typed, and a one-line hint above
-- the command line describing the subcommand under the cursor.
local M = {}
local api = vim.api

local function warn(err)
	vim.notify(type(err) == 'table' and err.message or tostring(err), vim.log.levels.WARN)
end

local function run(fn, ...)
	local ok, result = pcall(fn, ...)
	if not ok then warn(result) end
	return ok and result
end

local function review() return require('pi-ide.code_review') end
local function walk() return require('pi-ide.navigation') end

local function range(n) local out = {} for i = 1, n do out[i] = tostring(i) end return out end

-- Numbers for :PiReview commit N (0 is All changes) and jump N.
local function review_numbers(kind)
	local ok, s = pcall(function() return review()._session and review()._session() end)
	if not ok or not s then return {} end
	if kind == 'commit' then
		local out = range(#s.commits)
		if s.all then table.insert(out, 1, '0') end
		return out
	end
	return range(#s.stops)
end

-- What commit N / hunk N refers to, for the inline hint.
local function review_label(kind, value)
	local n = tonumber(value)
	local ok, s = pcall(function() return review()._session() end)
	if not ok or not s or not n then return nil end
	if kind == 'commit' then
		if n == 0 then return s.all and 'All changes' or nil end
		return s.commits[n] and s.commits[n].subject or nil
	end
	local h = s.stops[n]
	return h and ('%s:%d'):format(vim.fn.fnamemodify(h.path, ':t'), h.line) or nil
end

-- name = { args = completion, usage = 'usage', desc = 'what it does', run = fn(arg) }
M.specs = {
	Pi = {
		desc = 'pi-ide server and connection',
		subs = {
			{ 'start', desc = 'start the server for Pi to connect to', run = function() require('pi-ide').start() end },
			{ 'stop', desc = 'stop the server and disconnect Pi', run = function() require('pi-ide').stop() end },
			{ 'status', desc = 'show the server and connection status', run = function() require('pi-ide').status() end },
		},
	},
	PiReview = {
		desc = 'control the code review started from Pi (/ide-review)',
		subs = {
			{ 'next', usage = 'next [unreviewed]', desc = 'next hunk; "unreviewed" skips reviewed hunks', args = { 'unreviewed' },
				argdesc = { unreviewed = 'the next hunk not marked reviewed, in this scope' },
				run = function(arg) review().command(arg == 'unreviewed' and 'next_unreviewed' or 'next') end },
			{ 'prev', usage = 'prev [unreviewed]', desc = 'previous hunk; "unreviewed" skips reviewed hunks', args = { 'unreviewed' },
				argdesc = { unreviewed = 'the previous hunk not marked reviewed, in this scope' },
				run = function(arg) review().command(arg == 'unreviewed' and 'back_unreviewed' or 'back') end },
			{ 'overview', desc = "the commit's overview, or back to the hunk", run = function() review().command('overview') end },
			{ 'commit', usage = 'commit N', desc = "open commit N's overview (0 is All changes)", args = function() return review_numbers('commit') end,
				argdesc = function(value) return review_label('commit', value) end,
				run = function(arg) review().command('commit', tonumber(arg)) end },
			{ 'jump', usage = 'jump N', desc = 'open hunk N', args = function() return review_numbers('jump') end,
				argdesc = function(value) return review_label('jump', value) end,
				run = function(arg) review().command('jump', tonumber(arg)) end },
			{ 'mark', desc = 'toggle reviewed for the current hunk', run = function() review().command('mark') end },
			{ 'layout', usage = 'layout NAME|next', desc = 'inline, stacked or split; next cycles',
				args = function() return vim.list_extend(vim.deepcopy(require('pi-ide.review_layout').names), { 'next' }) end,
				argdesc = { inline = 'left tree beside the annotated source', stacked = 'parent above the current version',
					split = 'parent on the left, current version on the right', next = 'cycle inline → stacked → split' },
				run = function(arg) review().command('layout', arg) end },
			{ 'nav', desc = 'show or hide the navigator', run = function() review().command('nav') end },
			{ 'note', desc = "show or hide the hunk's hint", run = function() review().command('note') end },
			{ 'more', desc = 'expand or collapse the latest explanation card in Pi', run = function() review().command('explanation') end },
			{ 'explain', desc = 'regenerate the hint or explanation (retry after a failure)', run = function() review().command('explain') end },
			{ 'help', desc = 'show the review keys for this window', run = function() review().command('help') end },
			{ 'end', desc = 'end the review and restore the checkout', run = function() review().command('end') end },
			{ 'recover', desc = 'restore a checkout left behind by a crashed review', run = function() review().command('recover') end },
		},
		-- Older names, accepted but not offered.
		aliases = { back = 'prev', explanation = 'more',
			next_unreviewed = { 'next', 'unreviewed' }, back_unreviewed = { 'prev', 'unreviewed' } },
	},
	PiWalk = {
		desc = 'control the walkthrough started from Pi',
		subs = {
			{ 'next', desc = 'next stop', run = function()
				if run(walk().move, 'next') == false then vim.notify('No walkthrough stop in that direction') end end },
			{ 'prev', desc = 'previous stop', run = function()
				if run(walk().move, 'back') == false then vim.notify('No walkthrough stop in that direction') end end },
			{ 'jump', usage = 'jump N', desc = 'go to stop N', args = function()
				local ok, total = pcall(function() return walk().total() end)
				return ok and total and range(total) or {} end,
				argdesc = function(value) local ok, label = pcall(function() return walk().label(tonumber(value)) end); return ok and label or nil end,
				run = function(arg) run(walk().jump, tonumber(arg)) end },
			{ 'peek', desc = 'show or hide the note peek', run = function() run(walk().toggle_peek) end },
			{ 'explain', desc = "regenerate the current stop's explanation", run = function() run(walk().explain) end },
			{ 'more', desc = 'expand or collapse the latest explanation card in Pi', run = function() run(walk().more) end },
			{ 'end', desc = 'end the walkthrough', run = function()
				if run(walk().move, 'end') == false then vim.notify('No active walkthrough') end end },
		},
		aliases = { back = 'prev', dismiss = 'peek' },
	},
}

local function find(spec, name)
	local alias = spec.aliases and spec.aliases[name]
	local extra
	if type(alias) == 'table' then name, extra = alias[1], alias[2]
	elseif alias then name = alias end
	for _, sub in ipairs(spec.subs) do if sub[1] == name then return sub, extra end end
end

local function values(sub)
	local ok, list = pcall(function() return type(sub.args) == 'function' and sub.args() or sub.args or {} end)
	return ok and list or {}
end

local function describe(sub, value)
	local desc = sub.argdesc
	if type(desc) == 'function' then return desc(value) end
	return type(desc) == 'table' and desc[value] or nil
end

-- :PiReview with no arguments: every subcommand, with its arguments.
local function usage(command)
	local spec = M.specs[command]
	local width = 0
	for _, sub in ipairs(spec.subs) do width = math.max(width, #(sub.usage or sub[1])) end
	local lines = { (':%s — %s'):format(command, spec.desc) }
	for _, sub in ipairs(spec.subs) do
		local text = sub.usage or sub[1]
		lines[#lines + 1] = ('  %s%s  %s'):format(text, string.rep(' ', width - #text), sub.desc)
		if type(sub.argdesc) == 'table' then
			for _, v in ipairs(values(sub)) do
				if sub.argdesc[v] then lines[#lines + 1] = ('  %s    %s: %s'):format(string.rep(' ', width), v, sub.argdesc[v]) end
			end
		end
	end
	return table.concat(lines, '\n')
end

local function execute(command, fargs)
	local spec = M.specs[command]
	if #fargs == 0 then vim.notify(usage(command)) return end
	local sub, extra = find(spec, fargs[1])
	if not sub then
		vim.notify(('Unknown :%s subcommand "%s".\n%s'):format(command, fargs[1], usage(command)), vim.log.levels.WARN)
		return
	end
	run(sub.run, extra or fargs[2])
end

-- Words before the cursor decide what is offered: subcommands first, then
-- only that subcommand's arguments, then nothing.
function M.complete(command, arglead, line, pos)
	local spec = M.specs[command]
	local before = line:sub(1, pos):gsub('^%s*%S+', '', 1)
	local words = vim.split(vim.trim(before), '%s+', { trimempty = true })
	-- The word being typed is not complete yet.
	if arglead ~= '' then table.remove(words) end
	local options
	if #words == 0 then
		options = vim.tbl_map(function(sub) return sub[1] end, spec.subs)
	elseif #words == 1 then
		local sub = find(spec, words[1])
		options = sub and values(sub) or {}
	else
		options = {}
	end
	return vim.tbl_filter(function(o) return vim.startswith(o, arglead) end, options)
end

local function names(list) return table.concat(vim.tbl_map(function(s) return s[1] end, list), '  ') end

-- The help line for what is being typed: the command, a subcommand, or an
-- argument (with what that value means).
local function hint_text(line)
	local command, rest = line:match('^%s*(Pi%a*)!?%s*(.*)$')
	local spec = command and M.specs[command]
	if not spec then return nil end
	local word, after = rest:match('^(%S+)(.*)$')
	if not word then return spec.desc .. ' · ' .. names(spec.subs) end
	local sub = find(spec, word)
	if not sub then
		local matches = vim.tbl_filter(function(s) return vim.startswith(s[1], word) end, spec.subs)
		if #matches == 1 then return (matches[1].usage or matches[1][1]) .. ' · ' .. matches[1].desc end
		if #matches > 1 then return names(matches) end
		return ('unknown subcommand · %s'):format(names(spec.subs))
	end
	local summary = (sub.usage or sub[1]) .. ' · ' .. sub.desc
	if not after:match('^%s') then return summary end
	local arg = after:match('^%s+(%S+)')
	if not arg then
		if type(sub.argdesc) == 'table' then
			local parts = {}
			for _, v in ipairs(values(sub)) do parts[#parts + 1] = sub.argdesc[v] and (v .. ': ' .. sub.argdesc[v]) or v end
			if #parts > 0 then return table.concat(parts, ' · ') end
		end
		return summary
	end
	local text = describe(sub, arg)
	if text then return ('%s %s · %s'):format(sub[1], arg, text) end
	local partial = vim.tbl_filter(function(v) return vim.startswith(v, arg) end, values(sub))
	if #partial > 0 and #partial <= 12 then return (sub.usage or sub[1]) .. ' · ' .. table.concat(partial, '  ') end
	return summary
end

-- One dim line just above the command line. Skipped when another UI draws
-- the command line, or with setup({ command_hints = false }).
local hint = { win = nil, buf = nil }

local function close_hint()
	if hint.win and api.nvim_win_is_valid(hint.win) then pcall(api.nvim_win_close, hint.win, true) end
	hint.win = nil
end

local function show_hint()
	if vim.fn.getcmdtype() ~= ':' then return close_hint() end
	local text = hint_text(vim.fn.getcmdline())
	if not text then return close_hint() end
	text = ' ' .. text:gsub('[%c]', ' ') .. ' '
	local width = math.max(1, math.min(vim.fn.strdisplaywidth(text), vim.o.columns))
	if not (hint.buf and api.nvim_buf_is_valid(hint.buf)) then
		hint.buf = api.nvim_create_buf(false, true)
		vim.bo[hint.buf].bufhidden = 'hide'
	end
	api.nvim_buf_set_lines(hint.buf, 0, -1, false, { text })
	local row = math.max(0, vim.o.lines - math.max(1, vim.o.cmdheight) - 2)
	local config = { relative = 'editor', row = row, col = 0, width = width, height = 1, style = 'minimal',
		focusable = false, zindex = 250, noautocmd = true }
	if hint.win and api.nvim_win_is_valid(hint.win) then
		config.noautocmd = nil
		api.nvim_win_set_config(hint.win, config)
	else
		hint.win = api.nvim_open_win(hint.buf, false, config)
		vim.wo[hint.win].winhl = 'Normal:Comment,NormalFloat:Comment'
	end
	pcall(vim.cmd, 'redraw')
end

local function external_cmdline()
	for _, ui in ipairs(api.nvim_list_uis()) do if ui.ext_cmdline then return true end end
	return false
end

function M.setup()
	for command, spec in pairs(M.specs) do
		api.nvim_create_user_command(command, function(opts) execute(command, opts.fargs) end, {
			nargs = '*', desc = spec.desc,
			complete = function(arglead, line, pos) return M.complete(command, arglead, line, pos) end,
		})
	end
	local group = api.nvim_create_augroup('PiIdeCommandHints', { clear = true })
	api.nvim_create_autocmd('CmdlineChanged', { group = group, pattern = ':', callback = function()
		local ok, config = pcall(function() return require('pi-ide').config or {} end)
		if (ok and config.command_hints == false) or external_cmdline() then return close_hint() end
		pcall(show_hint)
	end })
	api.nvim_create_autocmd('CmdlineLeave', { group = group, callback = close_hint })
end

M.usage = usage
M.hint_text = hint_text

return M
