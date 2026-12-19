-- Neovim-local presentation. This module never selects a stop or publishes a visit.
local api = vim.api
local checkout = require('pi-ide.review_checkout')
local notes = require('pi-ide.review_note')
local style = require('pi-ide.review_style')
local owned = require('pi-ide.owned_buffers')
local surface = require('pi-ide.peek_surface')
local M = {}
M.names = { 'inline', 'stacked', 'split' }
local presets = {
	inline = { navigator = 'tree' },
	stacked = { navigator = 'drawer', parent = 'above' },
	split = { navigator = 'drawer', parent = 'left' },
}
local headings = { 'Commits', 'Files', 'Hunks' }
local padding = api.nvim_create_namespace('pi-ide-review-parent-spacing')
local options = { 'wrap', 'scrollbind', 'cursorbind', 'foldmethod', 'foldenable', 'foldcolumn', 'foldlevel', 'winbar' }

function M.select(s, name)
	if name == 'next' or not name then name = M.names[(vim.fn.index(M.names, s.layout) + 1) % #M.names + 1] end
	if not presets[name] then error('Expected inline, stacked, split or next', 0) end
	s.layout = name
end

function M.paired(s) return not s.overview and presets[s.layout].parent ~= nil end

local function navigator(s)
	if s.overview then return 'tree' end
	if s.hidden[s.layout] then return nil end
	return presets[s.layout].navigator
end

function M.column(s, win)
	if win == s.left then return 1 end
	for i, w in ipairs(s.columns) do if win == w then return i end end
end

local function valid(w) return w and api.nvim_win_is_valid(w) end
local function close(w, buf)
	-- Never close a window that the user has repurposed.
	if valid(w) and api.nvim_win_get_buf(w) == buf then api.nvim_win_close(w, false) end
end

-- The checked-out source window is permanent, including when the sidebar is hidden.
function M.detach(s)
	local win = api.nvim_get_current_win()
	local focus = M.column(s, win) or (win == s.before and 'before' or notes.source_window(win))
	notes.close()
	if s.saved and valid(s.right) then
		api.nvim_win_call(s.right, function() vim.cmd('diffoff') end)
		for _, opt in ipairs(options) do vim.wo[s.right][opt] = s.saved[opt] end
	end
	s.saved = nil
	if s.parent and api.nvim_buf_is_valid(s.parent) then api.nvim_buf_clear_namespace(s.parent, padding, 0, -1) end
	close(s.before, s.parent)
	close(s.left, s.list)
	for i, w in ipairs(s.columns) do close(w, s.pickers[i]) end
	s.left, s.before, s.columns = nil, nil, {}
	return focus
end

local function picker(w, title)
	surface.fix(w)
	local o = vim.wo[w]
	o.number, o.relativenumber, o.wrap, o.cursorline = false, false, false, true
	o.signcolumn, o.foldcolumn, o.spell = 'no', '0', false
	style.style(w, 'List')
	if title then style.header(w,title) end
end

local function drawer(s)
	local height = math.min(8, math.max(3, math.floor(api.nvim_win_get_height(s.right) / 4)))
	local width = math.floor(api.nvim_win_get_width(s.right) / 3)
	for i, role in ipairs({ 'commits', 'files', 'hunks' }) do
		local buf = s.ensure(role)
		s.pickers[i] = buf
		local config = i == 1 and { win = s.right, split = 'below', height = height }
			or { win = s.columns[i - 1], split = 'right', width = width * (4 - i) }
		local w = api.nvim_open_win(buf, false, config)
		s.columns[i] = w
		picker(w, headings[i])
		vim.wo[w].winfixheight = true
	end
	for _, w in ipairs(s.columns) do api.nvim_win_set_width(w, width - 1) end
end

local function comparison(s, h)
	local commit = s.scope(h.ci)
	local old = h.oldPath or h.path
	local key = commit.parent .. ':' .. old
	local parent, fresh = s.ensure('parent', { path = old, revision = commit.parent, label = 'Parent · ' .. vim.fn.fnamemodify(old, ':t'), readonly = true })
	s.parent = parent
	if fresh or s.parent_key ~= key then
		local lines = h.status == 'A' and { '' } or checkout.parent_lines(s.git.root, commit.parent, h.oldPath or h.path)
		owned.set_lines(s.parent, lines)
		s.parent_key = key
	end
	local direction = presets[s.layout].parent
	s.before = api.nvim_open_win(s.parent, false, { win = s.right, split = direction })
	owned.syntax(s.before, h.path)
	local before = vim.wo[s.before]
	before.number, before.relativenumber = s.number, false
	style.header(s.before,'Parent · '..vim.fn.fnamemodify(h.oldPath or h.path,':t'),commit.parent:sub(1,8)..' · '..(h.status=='A' and 'absent' or 'read only'))
	s.saved = {}
	for _, opt in ipairs(options) do s.saved[opt] = vim.wo[s.right][opt] end
	for _, win in ipairs({ s.before, s.right }) do
		api.nvim_win_call(win, function()
			vim.cmd('diffthis')
			vim.wo.foldenable, vim.wo.wrap = false, false
		end)
	end
	local old_start=tonumber(h.patch:match('^@@ %-(%d+)'))
	local old=old_start+h.line-h.start
	s.old_line=math.max(1,math.min(old,api.nvim_buf_line_count(s.parent)))
	s.parent_note_after=old>api.nvim_buf_line_count(s.parent)
	s.parent_note_row=math.max(0,math.min(math.max(1,old)-1,api.nvim_buf_line_count(s.parent)-1))
	api.nvim_win_set_cursor(s.before, { s.old_line, 0 })
	api.nvim_win_call(s.before, function() vim.cmd('normal! zz') end)
end

-- Reserve matching rows at the parent edit boundary, including after EOF.
function M.pad_note(s,height)
	if not valid(s.before) then return end
	api.nvim_buf_clear_namespace(s.parent,padding,0,-1)
	if height==0 then return end
	surface.reserve(s.parent,padding,s.before,s.parent_note_row,height,not s.parent_note_after)
	if not s.parent_note_after then surface.show_above(s.before,s.parent_note_row+1) end
end

-- Scrollbind syncs lines, not the virtual rows above a line: when the source's
-- top line is the hint anchor, give the parent the same partial padding.
function M.follow_note(s)
	if not valid(s.before) or not valid(s.right) or s.parent_note_after or not s.parent_note_row then return end
	local current=api.nvim_win_call(s.right,vim.fn.winsaveview)
	if current.topline~=s.note_line then return end
	api.nvim_win_call(s.before,function()
		local view=vim.fn.winsaveview()
		if view.topline==s.parent_note_row+1 and view.topfill~=current.topfill then
			view.topfill=current.topfill;vim.fn.winrestview(view)
		end
	end)
end

function M.attach(s, focus)
	local nav = navigator(s)
	if nav == 'tree' then
		local width = math.max(22, math.min(48, math.floor(api.nvim_win_get_width(s.right) / 3)))
		s.list = s.ensure('tree')
		s.left = api.nvim_open_win(s.list, false, { split = 'left', win = s.right, width = width })
		picker(s.left, 'Commit review')
	elseif nav then
		drawer(s)
	end
	if M.paired(s) then comparison(s, s.stops[s.index]) end
	local target = focus == 'before' and (s.before or s.right) or focus
	if type(focus) == 'number' and focus <= 3 then target = s.left or s.columns[focus] or s.right end
	if valid(target) and api.nvim_get_current_tabpage() == s.tab then api.nvim_set_current_win(target) end
end

-- Docked selectors for the paired stacked and split comparisons.
function M.populate(s, fill, mark, preview)
	local cur = s.stops[s.index]
	local items = { {}, {}, {} }
	local function add(col, label, action, value, selected, icon, hunks, path, suffix)
		local entries = items[col]
		entries[#entries+1] = {label=label,action=action,value=value,selected=selected,icon=icon,stats=style.stats(hunks,path),suffix=suffix}
	end
	if s.all then
		add(1,'All changes','commit',0,s.ci==0,s.ci==0 and '▾' or '◆',s.all.hunks,nil,s.progress(s.all))
	end
	for i,cm in ipairs(s.commits) do
		add(1,cm.subject,'commit',i,i==s.ci,s.git.head==cm.oid and '●' or i==s.ci and '›' or '',cm.hunks,nil,s.progress(cm))
	end
	local file
	local open=s.scope(s.ci)
	for _,h in ipairs(open.hunks) do
		if file~=h.path then
			file=h.path
			add(2,file,'jump',file==cur.path and s.index or h.index,file==cur.path,h.status,open.hunks,file)
		end
		if file==cur.path then add(3,('L%d %s'):format(h.line,preview(h)),'jump',h.index,h.index==s.index,mark(s,h.index),{h}) end
	end
	s.items={}
	local kinds={'commit','file','hunk'}
	local footers={'d Details  h/l Pane','Enter Open  N Navigator','E Hint  m Reviewed'}
	for col,win in ipairs(s.columns) do
		if valid(win) and api.nvim_buf_is_valid(s.pickers[col]) and api.nvim_win_get_buf(win)==s.pickers[col] then
			local lines,colors,targets,selected={},{},{},1
			local width=api.nvim_win_get_width(win)
			local at,total=s.position()
			local right=col==1 and (s.ci==0 and 'all' or ('%d/%d'):format(s.ci,#s.commits)) or col==2 and tostring(#items[2]) or ('%d/%d'):format(at,total)
			style.header(win,headings[col],right)
			if col==1 then lines[1]=style.fit(' '..style.range(s)..' · '..open.oid:sub(1,8),width);colors[1]='PiIdeReviewMeta'
			elseif col==3 then lines[1]=style.fit(' '..cur.path,width);colors[1]='PiIdeReviewMeta' end
			for _,entry in ipairs(items[col]) do
				local row=#lines+1
				lines[row],colors[row]=style.row(width,entry.icon,entry.label,entry.stats,0,s.digits,
					{kind=kinds[col],current=entry.selected,line_digits=s.line_digits,suffix=entry.suffix})
				targets[row]=entry
				if entry.selected then selected=row end
			end
			style.footer(win,lines,colors,footers[col])
			s.items[col]=targets
			fill(s.pickers[col],lines,colors)
			require('pi-ide.menu').attach(win,{selectable=function(row) return targets[row]~=nil end})
			api.nvim_win_set_cursor(win,{selected,0})
		end
	end
end

return M
