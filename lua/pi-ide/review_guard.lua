-- Code windows in the review tab (the checked-out source and the parent
-- comparison) never change buffer behind the review's back. Any foreign buffer
-- that lands there (:edit, LSP jumps, gf, pickers, :b N) is put back and opened
-- at the same position in one reused exploration tab instead.
local M = {}
local api = vim.api

local function valid_tab(tab) return tab and api.nvim_tabpage_is_valid(tab) end

-- Show `buf` at `cursor` in the exploration tab, creating it next to the review.
local function explore(s, buf, cursor)
	local win
	if valid_tab(s.explore) then
		api.nvim_set_current_tabpage(s.explore)
		win = api.nvim_get_current_win()
		api.nvim_win_set_buf(win, buf)
	else
		vim.cmd('tab sbuffer ' .. buf)
		s.explore = api.nvim_get_current_tabpage()
		win = api.nvim_get_current_win()
		if not s.explore_told then
			s.explore_told = true
			vim.notify('Opened in the review exploration tab; the review stays in its own tab.', vim.log.levels.INFO)
		end
	end
	if cursor then pcall(api.nvim_win_set_cursor, win, cursor) end
	api.nvim_win_call(win, function() vim.cmd('normal! zz') end)
end

-- hooks.expected(win) -> the buffer the review shows there now, or nil when
-- the window is not guarded; hooks.busy() while the review itself moves;
-- hooks.restored(win) after a foreign buffer was put back.
function M.install(s, hooks)
	s.guard_views = {}
	-- BufLeave fires even when the buffer stays visible elsewhere (BufWinLeave
	-- does not), so the review's own view is always captured before a jump.
	api.nvim_create_autocmd('BufLeave', { group = s.group, callback = function(event)
		local win = api.nvim_get_current_win()
		if hooks.expected(win) == event.buf then
			s.guard_views[win] = { buf = event.buf, view = api.nvim_win_call(win, vim.fn.winsaveview) }
		end
	end })
	api.nvim_create_autocmd('BufWinEnter', { group = s.group, callback = function(event)
		if hooks.busy() or api.nvim_get_current_tabpage() ~= s.tab then return end
		local win = api.nvim_get_current_win()
		local expected = hooks.expected(win)
		if not expected or expected == event.buf then return end
		local foreign = event.buf
		-- Restore after the jump finishes; changing buffers inside the event is unsafe.
		vim.schedule(function()
			if hooks.busy() or not api.nvim_win_is_valid(win) or not api.nvim_buf_is_valid(foreign) or api.nvim_win_get_buf(win) ~= foreign then return end
			local back = hooks.expected(win)
			if not back or not api.nvim_buf_is_valid(back) then return end
			local cursor = api.nvim_win_get_cursor(win)
			local saved = s.guard_views[win]
			api.nvim_win_set_buf(win, back)
			if saved and saved.buf == back then api.nvim_win_call(win, function() vim.fn.winrestview(saved.view) end) end
			explore(s, foreign, cursor)
			local ok, err = pcall(hooks.restored, win)
			if not ok then vim.notify('Pi review: ' .. tostring(err), vim.log.levels.DEBUG) end
		end)
	end })
end

-- At review end, close the exploration tab unless something there is modified.
function M.close(s)
	local tab = s.explore
	s.explore = nil
	if not valid_tab(tab) or #api.nvim_list_tabpages() < 2 then return end
	for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
		if vim.bo[api.nvim_win_get_buf(win)].modified then return end
	end
	pcall(vim.cmd, 'silent! ' .. api.nvim_tabpage_get_number(tab) .. 'tabclose')
end

return M
