-- The actual note-pane presentation shared by walkthroughs and reviews.
-- Controllers own navigation, anchoring, reservations and close behavior.
local M = {}
local api = vim.api
local surface = require('pi-ide.peek_surface')
local decor = require('pi-ide.peek_style')
local owned = require('pi-ide.owned_buffers')

function M.config(options)
	-- A single bottom row holds the shortcuts; no surrounding frame.
	return vim.tbl_extend('force', {
		style = 'minimal', zindex = 45,
		border = { '', '', '', '', '', { ' ', 'FloatFooter' }, '', '' },
	}, options)
end

function M.content(buf, text)
	local lines = vim.split(text, '\n', { plain = true })
	if owned.is_owned(buf) then owned.set_lines(buf, lines)
	else
		vim.bo[buf].modifiable = true
		api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].modifiable, vim.bo[buf].modified = false, false
	end
	decor.highlight(buf, lines)
end

function M.render(win, buf, text, title, location)
	surface.style(win, 'Preview')
	if owned.is_owned(buf) then owned.syntax(win, nil, 'markdown') end
	vim.wo[win].signcolumn, vim.wo[win].number, vim.wo[win].relativenumber = 'no', false, false
	vim.wo[win].winbar = surface.section('WinBarTitle', title)
		.. (location and surface.section('WinBarFilename', location) or '')
	if text ~= nil then M.content(buf, text) end
end

-- Measure using the real window's wrap/linebreak and terminal-cell geometry.
-- The winbar is inside configured height; the footer adds one outside row.
function M.content_height(win, maximum)
	local rows = api.nvim_win_text_height(win, { max_height = math.max(1, maximum - 2) }).all
	return math.min(maximum, math.max(1, rows) + 2)
end

function M.footer(width, hints)
	local result, used = {}, 0
	for _, hint in ipairs(hints) do
		local size = vim.fn.strdisplaywidth(hint[1] .. ' ' .. hint[2]) + 2
		if used + size <= width then
			result[#result + 1] = { ' ' .. hint[1], 'Special' }
			result[#result + 1] = { ' ' .. hint[2] .. ' ', 'FloatFooter' }
			used = used + size
		end
	end
	return #result > 0 and result or ' '
end

return M
