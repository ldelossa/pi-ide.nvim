-- From the repository root:
-- nvim --headless -u NONE --cmd 'set runtimepath^=.' -l tests/diff_folding.lua
local api = vim.api
local diff = require("pi-ide.diff")
local changed_line = 25
local path = vim.fn.tempname() .. ".lua"

local function check_equal(actual, expected, label)
	assert(actual == expected, ("%s: expected %s, got %s"):format(label, tostring(expected), tostring(actual)))
end

local function run()
	local lines = { "local function demo()" }
	for i = 1, 50 do lines[#lines + 1] = ("  print(%d)"):format(i) end
	lines[#lines + 1] = "end"
	local old_text = table.concat(lines, "\n") .. "\n"
	lines[changed_line] = "  print(999)"
	local new_text = table.concat(lines, "\n") .. "\n"
	local file = assert(io.open(path, "wb"))
	assert(file:write(old_text))
	assert(file:close())

	vim.cmd("filetype off")
	vim.o.foldlevel = 99
	_G.pi_ide_test_fold = function() return 1 end
	local hook_called = {}
	api.nvim_create_autocmd("FileType", {
		pattern = "lua",
		callback = function(ev)
			hook_called[ev.buf] = true
			vim.wo[0][0].foldexpr = "v:lua.pi_ide_test_fold()"
			vim.wo[0][0].foldmethod = "expr"
		end,
	})

	local cases = {
		{ mode = "versioned", columns = 119, layout = "col" },
		{ mode = "legacy", columns = 120, layout = "row" },
	}
	for _, case in ipairs(cases) do
		local mode = case.mode
		vim.o.columns = case.columns
		local params = {
			tab_name = mode,
			old_file_path = path,
			old_file_contents = old_text,
			new_file_path = path,
			new_file_contents = new_text,
		}
		if mode == "versioned" then
			diff.open(params, "test-client", function() end, true)
		else
			local co = coroutine.create(function() diff.open_blocking(params, "test-client") end)
			assert(coroutine.resume(co))
			check_equal(coroutine.status(co), "suspended", "legacy call waiting for review")
		end

		vim.cmd("diffupdate")
		local wins = api.nvim_tabpage_list_wins(0)
		check_equal(#wins, 2, mode .. " pane count")
		local layout = vim.fn.winlayout()
		check_equal(layout[1], case.layout, mode .. " layout at " .. case.columns .. " columns")
		if case.layout == "col" then
			local bottom_buf = api.nvim_win_get_buf(layout[2][2][2])
			check_equal(vim.bo[bottom_buf].buftype, "acwrite", mode .. " bottom pane is the proposal")
		end
		for _, win in ipairs(wins) do
			local buf = api.nvim_win_get_buf(win)
			local is_proposal = vim.bo[buf].buftype == "acwrite"
			local pane = mode .. (is_proposal and " proposal" or " original")
			check_equal(hook_called[buf], true, pane .. " FileType hook")
			api.nvim_win_call(win, function()
				check_equal(vim.wo.diff, true, pane .. " diff mode")
				check_equal(vim.wo.foldmethod, "diff", pane .. " foldmethod")
				check_equal(vim.fn.foldclosed(changed_line), -1, pane .. " hunk visibility")
				check_equal(api.nvim_buf_get_lines(buf, changed_line - 1, changed_line, false)[1],
					is_proposal and "  print(999)" or "  print(24)", pane .. " hunk text")
				local highlight = vim.fn.synIDattr(vim.fn.diff_hlID(changed_line, 10), "name")
				assert(highlight:match("^Diff"), pane .. " hunk is not highlighted")
			end)
		end
		diff.close_tab(mode, "test-client")
		print(mode .. " review keeps both changed lines visible")
	end
end

local ok, err = xpcall(run, debug.traceback)
os.remove(path)
assert(ok, err)
