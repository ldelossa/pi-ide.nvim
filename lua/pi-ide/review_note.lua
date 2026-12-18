-- A note-only peek preceding the entire review hunk. Navigation owns code.
local M = {}
local api = vim.api
local surface = require('pi-ide.peek_surface')
local pane = require('pi-ide.peek_note')
local owned = require('pi-ide.owned_buffers')
local hint_style = require('pi-ide.review_hint_style')
local ns = api.nvim_create_namespace('pi-ide-review-peek')
local current, prepared

local function empty(view)
	if api.nvim_buf_is_valid(view.source) then
		if view.prepared.persistent then
			surface.reserve(view.source,ns,view.parent,view.line-1,0,not view.after,view.prepared.mark)
		else api.nvim_buf_clear_namespace(view.source,ns,0,-1) end
	end
	view.signature=nil
	if view.height~=0 then view.height=0;view.changed(0) end
end

function M.close(user)
	local view=current
	if not view then return end
	current=nil
	if view.group then api.nvim_del_augroup_by_id(view.group) end
	empty(view)
	if api.nvim_win_is_valid(view.win) then
		if api.nvim_get_current_win()==view.win and api.nvim_win_is_valid(view.parent) then api.nvim_set_current_win(view.parent) end
		api.nvim_win_close(view.win,true)
	end
	if view.own_scope then view.buffers:close() else view.buffers:release('hint') end
	if not view.prepared.persistent and prepared==view.prepared then prepared=nil end
	if user then view.hidden() end
end

function M.reset()
	M.close()
	if prepared and api.nvim_buf_is_valid(prepared.source) then api.nvim_buf_clear_namespace(prepared.source,ns,0,-1) end
	prepared=nil
end

-- Create the zero-height layout mark before removed-code virtual lines. Keeping
-- its ID through hide/reopen preserves ordering even for a hunk at file line 1.
function M.prepare(source,parent,line,buffers,after)
	M.reset()
	prepared={source=source,parent=parent,line=line,buffers=buffers,persistent=true,after=after==true}
	prepared.mark=surface.reserve(source,ns,parent,line-1,0,not after)
end

function M.is_open() return current~=nil end
function M.is_window(win) return current~=nil and current.win==win end
function M.height() return current and current.height or 0 end
function M.source_window(win) return M.is_window(win) and current.parent or win end
function M.focus() if current then api.nvim_set_current_win(current.win) end end
function M.save() return current and api.nvim_win_is_valid(current.win) and api.nvim_win_call(current.win,vim.fn.winsaveview) end
function M.restore(view) if view and current then api.nvim_win_call(current.win,function() vim.fn.winrestview(view) end) end end
-- Footer hints for the window that has focus: the review sets a provider
-- so the hint lists the keys that work from there (source, panes, or inside).
local inside_hints={{'q','Hide'},{'C-d/u','Scroll'},{'Esc','Back'}}
M.hints=function() return inside_hints end
function M.set_hints(fn) M.hints=fn or function() return inside_hints end end

local function footer_for(view,width)
	local win=api.nvim_get_current_win()
	local hints=win==view.win and inside_hints or M.hints(win)
	return hint_style.footer(width,hints)
end

function M.refresh_footer()
	local view=current
	if not view or not view.config or not api.nvim_win_is_valid(view.win) then return end
	view.config.footer=footer_for(view,view.config.width)
	pcall(api.nvim_win_set_config,view.win,view.config)
	hint_style.pad(view.win)
end

function M.scroll(key)
	if current then api.nvim_win_call(current.win,function() vim.cmd.normal({args={'5'..vim.keycode(key)},bang=true}) end) end
end

local function geometry(view)
	local info=vim.fn.getwininfo(view.parent)[1]
	local state=api.nvim_win_call(view.parent,vim.fn.winsaveview)
	local cursor=api.nvim_win_get_cursor(view.parent)
	return table.concat({info.width,info.height,info.winbar,info.textoff,state.topline,state.topfill,state.skipcol,state.leftcol,
		cursor[1],cursor[2],api.nvim_buf_get_changedtick(view.source)},':')
end

local function above_position(view) return surface.boundary_row(view.parent,view.line,view.after) end

-- Everything except scrolling and the cursor: a change here needs a full rebuild.
local function layout_key(view)
	local info=vim.fn.getwininfo(view.parent)[1]
	local state=api.nvim_win_call(view.parent,vim.fn.winsaveview)
	return table.concat({info.width,info.height,info.winbar,info.textoff,state.leftcol,api.nvim_buf_get_changedtick(view.source)},':')
end

-- Scrolling keeps the reserved rows in place and only moves or hides the pane.
-- Rebuilding the reservation on every scroll shifted the hunk, so 'scrolloff'
-- pulled the view back, and closing offscreen made the code jump.
local function follow(view)
	api.nvim_win_call(view.parent,function() vim.cmd('redraw') end)
	local row,info=above_position(view)
	local fits=row~=nil and row>=0 and row+view.height<=info.height
	view.config.row,view.config.hide=fits and row or 0,not fits
	api.nvim_win_set_config(view.win,view.config)
	if fits then hint_style.pad(view.win) end
	view.offscreen=not fits
	view.signature=geometry(view)
	return true,not fits
end

function M.offscreen() return current~=nil and current.offscreen==true end

function M.reflow()
	local view=current
	if not view then return false end
	if not api.nvim_win_is_valid(view.parent) or api.nvim_win_get_buf(view.parent)~=view.source then M.reset();return false end
	local cursor=api.nvim_win_get_cursor(view.parent)
	local signature=geometry(view)
	if view.signature==signature and not (view.reveal and view.offscreen) and #api.nvim_buf_get_extmark_by_id(view.source,ns,view.prepared.mark,{})>0 then
		view.reveal=false;return true,view.offscreen==true
	end
	if not view.reveal and view.height>0 and view.config and view.layout==layout_key(view) and api.nvim_win_is_valid(view.win)
		and #api.nvim_buf_get_extmark_by_id(view.source,ns,view.prepared.mark,{})>0 then
		return follow(view)
	end
	view.offscreen=false
	api.nvim_win_call(view.parent,function() vim.cmd('redraw') end)
	if not view.reveal and view.height>0 then
		local row,info=above_position(view)
		if not row or row<0 then view.prepared.suppressed=true;M.close();return false end
	end
	empty(view)
	local info=vim.fn.getwininfo(view.parent)[1]
	local text_width=info.width-info.textoff
	if not api.nvim__ns_set or text_width<24 or info.height<6 then M.close();return false end
	local maximum=math.min(10,math.floor(info.height*0.6))
	if maximum<3 then M.close();return false end
	local config=pane.config({relative='win',win=view.parent,row=0,col=info.textoff,width=text_width,height=maximum-1,
		zindex=60,hide=true,border=hint_style.border(),footer=footer_for(view,text_width),footer_pos='left'})
	local scroll=M.save()
	if api.nvim_win_is_valid(view.win) then api.nvim_win_set_config(view.win,config)
	else view.win=api.nvim_open_win(view.buf,false,config);surface.fix(view.win) end
	pane.render(view.win,view.buf,nil,view.title,view.location)
	hint_style.apply(view.win,view.parent,view.title,view.location)
	local height=pane.content_height(view.win,maximum)
	local row
	row,height=surface.before_anchor(view.parent,view.line,height,view.reveal,view.after)
	view.reveal=false
	if not row then M.close();return false end
	surface.reserve(view.source,ns,view.parent,view.line-1,height,not view.after,view.prepared.mark)
	view.height=height;view.changed(height)
	if not view.after then surface.show_above(view.parent,view.line) end
	api.nvim_win_call(view.parent,function() vim.cmd('redraw') end)
	row,info=above_position(view)
	if not row or row<0 or row+height>info.height then M.close();return false end
	config.row,config.height,config.hide=row,height-1,false
	api.nvim_win_set_config(view.win,config)
	hint_style.pad(view.win)
	if scroll then M.restore(scroll) end
	api.nvim_win_call(view.parent,function() vim.cmd('redraw') end)
	if not vim.deep_equal(api.nvim_win_get_cursor(view.parent),cursor) then
		api.nvim_win_set_cursor(view.parent,cursor);M.close();return false
	end
	view.config,view.layout=config,layout_key(view)
	view.signature=geometry(view)
	return true
end

function M.show(parent,line,text,title,changed,hidden,location,buffers,reveal,after)
	after=after==true
	local source=api.nvim_win_get_buf(parent)
	if current and (current.parent~=parent or current.source~=source or current.line~=line or current.after~=after or (buffers and current.buffers~=buffers)) then M.close() end
	if not prepared or prepared.source~=source or prepared.parent~=parent or prepared.line~=line or prepared.after~=after
		or (buffers and prepared.buffers~=buffers) then
		M.reset()
		prepared={source=source,parent=parent,line=line,buffers=buffers,persistent=false,after=after}
		prepared.mark=surface.reserve(source,ns,parent,line-1,0,not after)
	end
	if reveal~=false then prepared.suppressed=false
	elseif prepared.suppressed then
		api.nvim_win_call(parent,function() vim.cmd('redraw') end)
		local row=surface.boundary_row(parent,line,after)
		if not row or row<=0 then return false end
		prepared.suppressed=false
	end
	local fresh=not current
	if fresh then
		local pool=buffers or owned.new('review')
		local ok,buf=pcall(pool.ensure,pool,'hint',{label='Hunk hint',filetype='markdown',defer_filetype=true})
		if not ok then
			if not buffers then pool:close() end
			if not prepared.persistent then M.reset() end
			vim.notify('Review peek: '..tostring(buf),vim.log.levels.WARN);return false
		end
		current={parent=parent,source=source,line=line,after=after,buf=buf,win=-1,height=0,buffers=pool,own_scope=buffers==nil,prepared=prepared}
	end
	local view=current
	if view.text~=text or view.title~=title or view.location~=location then view.signature=nil end
	view.title,view.location,view.changed,view.hidden,view.reveal=title,location,changed,hidden,reveal~=false
	if view.text~=text then view.text=text;pane.content(view.buf,text) end
	local ok,shown,offscreen=pcall(M.reflow)
	if not ok or not shown then
		M.close()
		if not ok then vim.notify('Review peek: '..tostring(shown),vim.log.levels.WARN) end
		return false
	end
	if fresh then
		for _,key in ipairs({'q','E'}) do vim.keymap.set('n',key,function() M.close(true) end,{buffer=view.buf,silent=true}) end
		vim.keymap.set('n','<Esc>',function() if api.nvim_win_is_valid(parent) then api.nvim_set_current_win(parent) end end,{buffer=view.buf})
		view.group=api.nvim_create_augroup('PiIdeReviewNote',{clear=true})
		api.nvim_create_autocmd('WinClosed',{group=view.group,pattern=tostring(view.win),callback=function()
			vim.schedule(function() if current==view then M.close(true) end end)
		end})
		-- The footer follows focus: different keys work from the source, the panes and inside.
		api.nvim_create_autocmd('WinEnter',{group=view.group,callback=function()
			if current==view then M.refresh_footer() end
		end})
	end
	-- An open but scrolled-away pane is not "shown"; it returns with the hunk.
	return not offscreen
end

return M
