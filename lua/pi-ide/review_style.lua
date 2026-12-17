local M = {}
local api = vim.api
local surface = require('pi-ide.peek_surface')

local function exists(name)
	return next(api.nvim_get_hl(0, { name = name, link = false, create = false })) ~= nil
end
local function setup()
	local groups = {
		Normal = 'NormalFloat', Header = 'WinBar', Selected = 'CursorLine',
		Meta = 'Comment', Line = 'Comment', Guide = 'NonText', Separator = exists('WinSeparator') and 'WinSeparator' or 'FloatBorder',
		Added = exists('GitSignsAdd') and 'GitSignsAdd' or 'DiagnosticOk',
		Changed = exists('GitSignsChange') and 'GitSignsChange' or 'DiagnosticInfo',
		Deleted = exists('GitSignsDelete') and 'GitSignsDelete' or 'DiagnosticError',
	}
	for name, link in pairs(groups) do api.nvim_set_hl(0, 'PiIdeReview' .. name, { link = link, default = true }) end
	for _, name in ipairs({ 'HeaderTitle', 'CurrentCommit', 'CurrentFile' }) do
		api.nvim_set_hl(0, 'PiIdeReview' .. name, { bold = true, default = true })
	end
end
setup()
api.nvim_create_autocmd('ColorScheme', { group = api.nvim_create_augroup('PiIdeReviewTheme', { clear = true }), callback = setup })

function M.style(win, kind)
	surface.style(win, kind or 'List')
	vim.wo[win].winhl = table.concat({ 'Normal:PiIdeReviewNormal', 'CursorLine:PiIdeReviewSelected',
		'WinBar:PiIdeReviewHeader', 'WinBarNC:PiIdeReviewHeader', 'WinSeparator:PiIdeReviewSeparator',
		'EndOfBuffer:PiIdeReviewNormal' }, ',')
end

local function safe(text) return text:gsub('[%c]', ' '):gsub('%%', '%%%%') end

-- Window-local winbars preserve the user's global statusline/tabline.
function M.header(win, title, metadata)
	local width = math.max(1, api.nvim_win_get_width(win) - 2)
	local clean = title:gsub('[%c]', ' ')
	local minimum = math.min(12, vim.fn.strdisplaywidth(clean))
	local right = M.fit((metadata or ''):gsub('[%c]', ' '), math.max(0, width - minimum - 2))
	local left = M.fit(clean, math.max(1, width - vim.fn.strdisplaywidth(right) - (right~='' and 1 or 0)))
	vim.wo[win].winbar = '%#PiIdeReviewHeaderTitle# ' .. safe(left) .. '%*%=%#PiIdeReviewMeta#' .. safe(right) .. ' '
end

function M.range(s) return s.commits[1].parent:sub(1,8) .. '..' .. s.commits[#s.commits].oid:sub(1,8) end

-- A compact non-action footer sits at the bottom when content fits; long
-- lists scroll naturally. Blank/metadata/footer rows never become choices.
function M.footer(win, lines, colors, text)
	local info = vim.fn.getwininfo(win)[1]
	while #lines < info.height - 1 do lines[#lines + 1] = '' end
	lines[#lines + 1] = M.fit(' ' .. text, info.width)
	colors[#lines] = 'PiIdeReviewMeta'
end

-- Truncate labels in display cells, not bytes. Icon and numeric columns never move.
function M.fit(text, width)
	if width <= 0 then return '' end
	if vim.fn.strdisplaywidth(text) <= width then return text end
	local lo, hi = 0, vim.fn.strchars(text)
	while lo < hi do
		local mid = math.ceil((lo + hi) / 2)
		if vim.fn.strdisplaywidth(vim.fn.strcharpart(text, 0, mid)) <= width - 1 then lo = mid else hi = mid - 1 end
	end
	return vim.fn.strcharpart(text, 0, lo) .. '…'
end

function M.stats(hunks, path)
	local result = { added = 0, deleted = 0 }
	for _, h in ipairs(hunks) do
		if not path or h.path == path then
			for line in h.patch:gmatch('[^\n]+') do
				if line:sub(1, 1) == '+' then result.added = result.added + 1
				elseif line:sub(1, 1) == '-' then result.deleted = result.deleted + 1 end
			end
		end
	end
	return result
end

function M.row(width, icon, label, stats, indent, digits, options)
	width, indent, digits, options = math.max(0, width), indent or 0, digits or 3, options or {}
	local prefix
	if options.guide then
		-- Tree rows: dim guides, then the row's own glyph, then the label.
		prefix = options.guide .. (icon or '') .. string.rep(' ', options.gap or 1)
	else
		prefix = string.rep(' ', indent) .. M.fit(icon or '', 2)
		prefix = prefix .. string.rep(' ', math.max(0, indent + 3 - vim.fn.strdisplaywidth(prefix)))
	end
	local meta, plus, minus = '', '', ''
	if stats then
		local added, deleted = tostring(stats.added), tostring(stats.deleted)
		plus = '+' .. string.rep(' ', math.max(0, digits - #added)) .. added
		minus = '-' .. string.rep(' ', math.max(0, digits - #deleted)) .. deleted
		meta = plus .. ' ' .. minus
	end
	if width - vim.fn.strdisplaywidth(prefix) - #meta < 4 then meta = '' end
	local available = math.max(0, width - vim.fn.strdisplaywidth(prefix) - #meta - (meta ~= '' and 1 or 0))
	local suffix = options.suffix and options.suffix ~= '' and options.suffix or nil
	-- A dim trailing tag (e.g. contributing commits) survives label truncation.
	if suffix and available - vim.fn.strdisplaywidth(suffix) - 1 >= 6 then
		available = available - vim.fn.strdisplaywidth(suffix) - 1
	else suffix = nil end
	local text, label_marks = M.fit(label, available), {}
	if options.kind == 'file' then
		local directory, filename = label:match('^(.*)/([^/]+)$')
		if directory then
			local full = directory .. '/' .. filename
			if vim.fn.strdisplaywidth(full) > available then
				local room = available - vim.fn.strdisplaywidth(filename) - 1
				text = room >= 2 and (M.fit(directory, room) .. '/' .. filename) or M.fit(filename, available)
			else text = full end
			local slash = text:match('^.*()/')
			if slash then label_marks[#label_marks + 1] = { 0, slash, 'PiIdeReviewMeta' } end
		end
		if options.current then label_marks[#label_marks + 1] = { #(text:match('^(.*)/') or '') + (text:find('/',1,true) and 1 or 0), #text, 'PiIdeReviewCurrentFile' } end
	elseif options.kind == 'hunk' then
		local line, excerpt = label:match('^(L%d+)%s+(.*)$')
		if line then
			local field = line .. string.rep(' ', math.max(1, (options.line_digits or 2) + 2 - vim.fn.strdisplaywidth(line)))
			text = M.fit(field .. excerpt, available)
			label_marks[#label_marks + 1] = { 0, math.min(#field,#text), 'PiIdeReviewLine' }
			if not options.current then label_marks[#label_marks + 1] = { math.min(#field,#text), #text, 'PiIdeReviewMeta' } end
		end
	elseif options.kind == 'commit' and options.current then
		label_marks[#label_marks + 1] = { 0, #text, 'PiIdeReviewCurrentCommit' }
	end
	if suffix then
		label_marks[#label_marks + 1] = { #text + 1, #text + 1 + #suffix, 'PiIdeReviewGuide' }
		text = text .. ' ' .. suffix
	end
	local head = prefix .. text
	local gap = math.max(0, width - vim.fn.strdisplaywidth(head) - #meta)
	local value = M.fit(head .. string.rep(' ', gap) .. meta, width)
	local marks = {}
	if meta ~= '' then
		local start = #head + gap
		marks = { { start + #plus + 1, #value, stats.deleted==0 and 'PiIdeReviewMeta' or 'PiIdeReviewDeleted' },
			{ start, start + #plus, stats.added==0 and 'PiIdeReviewMeta' or 'PiIdeReviewAdded' } }
	end
	for _, mark in ipairs(label_marks) do
		if mark[2] > mark[1] then marks[#marks + 1] = { #prefix + mark[1], #prefix + mark[2], mark[3] } end
	end
	local group = icon == 'A' and 'PiIdeReviewAdded' or icon == 'D' and 'PiIdeReviewDeleted'
		or icon == 'M' and 'PiIdeReviewChanged' or 'Directory'
	if options.guide then
		if #options.guide > 0 then marks[#marks + 1] = { 0, #options.guide, 'PiIdeReviewGuide' } end
		if icon and icon ~= '' then marks[#marks + 1] = { #options.guide, #options.guide + #icon, options.icon_group or group } end
	elseif icon and icon ~= '' then marks[#marks + 1] = { indent, indent + #icon, group } end
	return value, { marks = marks }
end

return M
