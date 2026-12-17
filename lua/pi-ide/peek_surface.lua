-- Shared presentation primitives, independent of walkthrough/review navigation.
local M = {}
local api = vim.api

function M.reserve(buf, ns, win, row, height, above, id)
	local lines = {}
	for _ = 1, height do lines[#lines + 1] = { { '', 'NonText' } } end
	api.nvim__ns_set(ns, { wins = { win } })
	return api.nvim_buf_set_extmark(buf, ns, row, 0, { id = id, virt_lines = lines, virt_lines_above = above == true })
end

-- Review annotations precede the first edit, including a boundary after EOF.
-- Only an explicit reveal may
-- reposition nearby context; async/exploration reflow clips or defers instead.
function M.boundary_row(win,line,after)
	local info=vim.fn.getwininfo(win)[1]
	local pos=vim.fn.screenpos(win,line,1)
	if pos.row==0 then return nil,info end
	local prefix=api.nvim_win_text_height(win,{start_row=line-1,end_row=line-1,end_vcol=0}).all
	if after then
		local rows=api.nvim_win_text_height(win,{start_row=line-1,end_row=line-1}).all-prefix
		return pos.row-info.winrow-info.winbar+rows,info
	end
	return pos.row-info.winrow-info.winbar-prefix,info
end

function M.before_anchor(win,line,height,reveal,after)
	local result=api.nvim_win_call(win,function()
		vim.cmd('redraw')
		local info=vim.fn.getwininfo(win)[1]
		local prefix=api.nvim_win_text_height(win,{start_row=line-1,end_row=line-1,end_vcol=0}).all
		local cursor=api.nvim_win_get_cursor(win)
		local span=after and 1 or prefix+1
		if not after and cursor[1]>=line then span=api.nvim_win_text_height(win,{start_row=line-1,end_row=cursor[1]-1,max_height=info.height+1}).all end
		height=math.min(height,info.height-span-1)
		if height<3 then return end
		local row=M.boundary_row(win,line,after)
		if reveal and cursor[1]>=line and (not row or row<0 or row+height+span+1>info.height) then
			local view=vim.fn.winsaveview();local scrolloff=vim.wo[win].scrolloff
			view.topline=line;view.topfill=after and 0 or prefix;view.skipcol=0
			vim.wo[win].scrolloff=0;vim.fn.winrestview(view);vim.cmd('redraw');vim.wo[win].scrolloff=scrolloff
			if not vim.deep_equal(api.nvim_win_get_cursor(win),cursor) then api.nvim_win_set_cursor(win,cursor);return end
			row=M.boundary_row(win,line,after)
		end
		if not row or row<0 then return end
		height=math.min(height,info.height-row-span-1)
		if height<3 then return end
		return {row=row,height=height}
	end)
	if type(result)=='table' then return result.row,result.height end
end

-- Virtual rows above the viewport's first buffer line need explicit topfill.
function M.show_above(win, line)
	api.nvim_win_call(win,function()
		local view=vim.fn.winsaveview()
		if view.topline==line then
			view.topfill=api.nvim_win_text_height(win,{start_row=line-1,end_row=line-1,end_vcol=0}).all
			vim.fn.winrestview(view)
		end
	end)
end

function M.anchor(win, limit)
	return api.nvim_win_call(win, function()
		local cursor = api.nvim_win_get_cursor(win)
		local rest = api.nvim_win_text_height(win, { start_row = cursor[1] - 1, end_row = cursor[1] - 1,
			start_vcol = math.max(0, vim.fn.virtcol('.') - 1) })
		local extra = math.max(0, rest.all - rest.fill - 1)
		local row = vim.fn.winline() + extra
		if row <= limit then return row end
		local saved = vim.wo[win].scrolloff
		vim.wo[win].scrolloff = 0
		local ok, err = pcall(function()
			for _ = 1, api.nvim_win_get_height(win) do
				local before = row
				vim.cmd.normal({ args = { vim.keycode('<C-e>') }, bang = true })
				row = vim.fn.winline() + extra
				if row <= limit or row >= before then break end
			end
			if row > limit then vim.cmd('normal! zt'); row = vim.fn.winline() + extra end
		end)
		vim.wo[win].scrolloff = saved
		if not ok then error(err) end
		if api.nvim_win_get_cursor(win)[1] ~= cursor[1] then api.nvim_win_set_cursor(win, cursor); return nil end
		if row <= limit then return row end
	end)
end

function M.visible_anchor(win, info, line)
	local pos = vim.fn.screenpos(win, line, 1)
	if pos.row == 0 then return end
	local size = api.nvim_win_text_height(win, { start_row = line - 1, end_row = line - 1 })
	return pos.row - info.winrow - info.winbar + size.all - size.fill
end

-- Plugin-only panes keep their buffer: :edit, :bnext and similar fail with
-- Neovim's standard winfixbuf error instead of hijacking the pane.
function M.fix(win)
	if win and api.nvim_win_is_valid(win) then pcall(api.nvim_set_option_value, 'winfixbuf', true, { scope = 'local', win = win }) end
end

function M.group(name, fallback)
	local group = 'Glance' .. name
	if next(api.nvim_get_hl(0, { name = group, link = false, create = false })) then return group end
	return fallback
end

function M.style(win, kind)
	local wo = vim.wo[win]
	wo.wrap = kind == 'Preview'
	wo.linebreak, wo.smoothscroll = wo.wrap, wo.wrap
	wo.cursorline = kind == 'List'
	wo.winfixwidth, wo.winfixheight, wo.foldenable = true, true, false
	wo.winhl = table.concat({
		'Normal:' .. M.group(kind .. 'Normal', 'NormalFloat'),
		'CursorLine:' .. M.group(kind .. 'CursorLine', 'CursorLine'),
		'EndOfBuffer:' .. M.group(kind .. 'EndOfBuffer', 'NonText'),
	}, ',')
	if kind == 'List' then require('pi-ide.menu').attach(win) end
end

function M.section(group, text)
	return '%#' .. M.group(group, 'WinBar') .. '# ' .. text:gsub('%%', '%%%%'):gsub('[%c]', ' ')
end

return M
