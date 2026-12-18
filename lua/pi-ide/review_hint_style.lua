-- Review-only colors. One cohesive surface for header, body and footer, using
-- well-known theme groups; shared peek structure and typography stay intact.
local M = {}
local api = vim.api
local roles = {
	normal = 'PiIdeReviewHintNormal',
	title = 'PiIdeReviewHintTitle',
	muted = 'PiIdeReviewHintMuted',
	key = 'PiIdeReviewHintKey',
	chrome = 'PiIdeReviewHintChrome',
	-- Body text roles (on the body surface, not the band): dimmed text,
	-- accents, the checked-out state, code and rules.
	subtle = 'PiIdeReviewHintSubtle',
	accent = 'PiIdeReviewHintAccent',
	added = 'PiIdeReviewHintAdded',
	code = 'PiIdeReviewHintCode',
	rule = 'PiIdeReviewHintRule',
}
local generated = {}
local source

-- Surface separation band: visible, but a tint rather than a slab.
local LOW, HIGH, TARGET = 1.28, 1.6, 1.32
local BAND = 1.22

local function get(group, links)
	return api.nvim_get_hl(0, { name = group, link = links == true, create = false })
end

local function luminance(rgb)
	local values={math.floor(rgb/65536)%256,math.floor(rgb/256)%256,rgb%256}
	for i,c in ipairs(values) do c=c/255;values[i]=c<=0.04045 and c/12.92 or ((c+0.055)/1.055)^2.4 end
	return values[1]*0.2126+values[2]*0.7152+values[3]*0.0722
end
local function contrast(a,b)
	local x,y=luminance(a),luminance(b)
	return (math.max(x,y)+0.05)/(math.min(x,y)+0.05)
end
local function mix(a,b,amount)
	local result=0
	for _,shift in ipairs({65536,256,1}) do
		local x,y=math.floor(a/shift)%256,math.floor(b/shift)%256
		result=result+math.floor(x+(y-x)*amount+0.5)*shift
	end
	return result
end

-- Move a color toward the surface's opposite pole until it reaches a ratio.
local function readable(fg,bg,ratio)
	if contrast(fg,bg)>=ratio then return fg end
	local pole=luminance(bg)>0.179 and 0 or 0xffffff
	for step=1,20 do
		local value=mix(fg,pole,step/20)
		if contrast(value,bg)>=ratio then return value end
	end
	return pole
end

local function distinct(a,b)
	local sum=0
	for _,shift in ipairs({65536,256,1}) do
		local d=math.floor(a/shift)%256-math.floor(b/shift)%256
		sum=sum+d*d
	end
	return math.sqrt(sum)>=10
end

-- Code highlights the surface must not imitate: a hint is prose, not a line.
local function avoided()
	local colors={}
	for _,name in ipairs({'CursorLine','Visual','DiffAdd','DiffChange','DiffText','DiffDelete','ColorColumn'}) do
		local bg=get(name).bg
		if bg then colors[#colors+1]=bg end
	end
	return colors
end

local function usable(bg,normal,avoid)
	local ratio=contrast(bg,normal.bg)
	if ratio<LOW or ratio>HIGH then return false end
	for _,other in ipairs(avoid) do if not distinct(bg,other) then return false end end
	return true
end

local function surface(normal)
	local avoid=avoided()
	for _,name in ipairs({'NormalFloat','Pmenu'}) do
		local bg=get(name).bg
		if bg and usable(bg,normal,avoid) then return bg end
	end
	-- No standard surface fits: a neutral tint of the theme's own background.
	-- Accent-colored tints are avoided; they read as diff or diagnostic rows.
	local first
	for step=1,40 do
		local bg=mix(normal.bg,normal.fg,step/80)
		if contrast(bg,normal.bg)>=TARGET then
			first=first or bg
			if usable(bg,normal,avoid) then return bg end
		end
	end
	return first or normal.bg
end

-- Header/footer band: one further neutral step from the body so the start
-- and end of the hint read clearly, without a border or another hue.
local function band(bg,normal)
	local avoid=avoided()
	local first
	for step=1,40 do
		local value=mix(bg,normal.fg,step/80)
		if contrast(value,bg)>=BAND then
			first=first or value
			local clear=true
			for _,other in ipairs(avoid) do if not distinct(value,other) then clear=false end end
			if clear then return value end
		end
	end
	return first or bg
end

local function accent(names,bg,ratio,fallback)
	for _,name in ipairs(names) do
		local fg=get(name).fg
		if fg and contrast(fg,bg)>=ratio then return fg end
	end
	return readable(fallback,bg,ratio)
end

local function palette()
	local normal=get('Normal')
	if not (normal.fg and normal.bg) then return nil end
	local bg=surface(normal)
	local fg=readable(normal.fg,bg,4.5)
	local chrome=band(bg,normal)
	local muted=get('Comment').fg or mix(fg,chrome,0.35)
	return {
		bg=bg, fg=fg, chrome=chrome,
		title=accent({'Title','Function','Directory'},chrome,4.0,readable(normal.fg,chrome,4.5)),
		key=accent({'Special','Title','Function'},chrome,4.0,readable(normal.fg,chrome,4.5)),
		muted=readable(muted,chrome,3.0),
		subtle=readable(muted,bg,3.0),
		accent=accent({'Special','Title','Function'},bg,3.5,fg),
		added=accent({'Added','DiffAdded','diffAdded','GitSignsAdd','DiagnosticOk','String'},bg,3.0,fg),
		code=accent({'String','Constant','Special'},bg,3.5,fg),
		rule=mix(readable(muted,bg,1.6),bg,0.35),
	}
end

local function set(role,value)
	local name=roles[role]
	local current=get(name,true)
	-- Preserve an explicit user highlight override instead of repainting it.
	if next(current) and not vim.deep_equal(current,generated[role]) then return end
	api.nvim_set_hl(0,name,value)
	generated[role]=get(name,true)
end

local function refresh()
	local colors=palette()
	local base=get('GlancePreviewNormal')
	if not next(base) then base=get('NormalFloat') end
	local body=vim.deepcopy(base)
	body.default,body.link,body.ctermfg,body.ctermbg=nil,nil,nil,nil
	if colors then body.fg,body.bg=colors.fg,colors.bg else
		local popup=get('Pmenu');body.fg,body.bg=popup.fg or base.fg,popup.bg or base.bg
		colors={bg=body.bg,fg=body.fg,chrome=body.bg,title=body.fg,key=body.fg,muted=body.fg,
			subtle=body.fg,accent=body.fg,added=body.fg,code=body.fg,rule=body.fg}
	end
	set('normal',body)
	set('chrome',{fg=colors.muted,bg=colors.chrome})
	set('title',{fg=colors.title,bg=colors.chrome,bold=true})
	set('muted',{fg=colors.muted,bg=colors.chrome})
	set('key',{fg=colors.key,bg=colors.chrome,bold=true})
	set('subtle',{fg=colors.subtle,bg=colors.bg})
	set('accent',{fg=colors.accent,bg=colors.bg,bold=true})
	set('added',{fg=colors.added,bg=colors.bg})
	set('code',{fg=colors.code,bg=colors.bg})
	set('rule',{fg=colors.rule,bg=colors.bg})
end

function M.refresh()
	-- Normal can resolve through the focused float's winhighlight. Derive the
	-- surface against the real source, not against the hint's own color role.
	if source and api.nvim_win_is_valid(source) then return api.nvim_win_call(source,refresh) end
	return refresh()
end

M.roles = roles

-- Review footer chunks: keys and labels share the header/footer band.
-- right: optional text at the footer's right edge (for example a scroll position).
function M.footer(width,hints,right)
	local result,used={},0
	for index,hint in ipairs(hints) do
		-- The first key starts at the body's text column, matching the header.
		local lead=index==1 and '' or ' '
		local size=vim.fn.strdisplaywidth(lead..hint[1]..' '..hint[2])+1
		if used+size<=width then
			result[#result+1]={lead..hint[1],roles.key}
			result[#result+1]={' '..hint[2]..' ',roles.muted}
			used=used+size
		end
	end
	if right and right~='' and used+#right+2<=width then
		result[#result+1]={string.rep(' ',width-used-vim.fn.strdisplaywidth(right)-2),roles.chrome}
		result[#result+1]={right,roles.muted}
	end
	return #result>0 and result or {{' ',roles.chrome}}
end

function M.border()
	return {'','','','','',{' ',roles.chrome},'',''}
end

-- style=minimal resets 'foldcolumn' on every config update, so callers
-- reapply this after nvim_win_set_config.
function M.pad(win)
	vim.wo[win].foldcolumn='1'
	vim.wo[win].fillchars='eob: ,fold: ,foldopen: ,foldclose: ,foldsep: '
end

-- right: place the location at the header's right edge instead of after the title.
function M.apply(win,parent,title,location,right)
	source=parent
	M.refresh()
	local parts={}
	local mapped={Normal=1,NormalNC=1,NormalFloat=1,EndOfBuffer=1,WinBar=1,WinBarNC=1,FloatBorder=1,FloatFooter=1,FoldColumn=1}
	for entry in vim.wo[win].winhl:gmatch('[^,]+') do
		if not mapped[entry:match('^([^:]+)')] then parts[#parts+1]=entry end
	end
	for _,group in ipairs({'Normal','NormalNC','NormalFloat','EndOfBuffer','FoldColumn'}) do
		parts[#parts+1]=group..':'..roles.normal
	end
	-- Header and footer rows carry the band that marks the hint's edges.
	for _,group in ipairs({'WinBar','WinBarNC','FloatBorder','FloatFooter'}) do
		parts[#parts+1]=group..':'..roles.chrome
	end
	vim.wo[win].winhl=table.concat(parts,',')
	-- One blank cell of inner padding: Neovim offsets the footer by one cell,
	-- so body and header share that text column.
	M.pad(win)
	if title then
		local function clean(text) return (text:gsub('%%','%%%%'):gsub('[%c]',' ')) end
		vim.wo[win].winbar='%#'..roles.title..'# '..clean(title)
			..(location and location~='' and ('%#'..roles.muted..'#'..(right and '%=' or '  ')..clean(location)..(right and ' ' or '')) or '')
	end
end

M.refresh()
api.nvim_create_autocmd('ColorScheme', { group=api.nvim_create_augroup('PiIdeReviewHintColors',{clear=true}), callback=function()
	-- Let the colorscheme and Glance finish setting their global groups first.
	vim.schedule(M.refresh)
end })
return M
