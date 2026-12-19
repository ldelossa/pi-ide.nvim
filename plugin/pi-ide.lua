if vim.g.loaded_pi_ide then return end
vim.g.loaded_pi_ide = true

vim.api.nvim_create_user_command("PiStart", function() require("pi-ide").start() end, {})
vim.api.nvim_create_user_command("PiStop", function() require("pi-ide").stop() end, {})
vim.api.nvim_create_user_command("PiReview", function(opts)
	local action, arg = opts.fargs[1], opts.fargs[2]
	require("pi-ide.code_review").command(action, action == "layout" and arg or tonumber(arg))
end, { nargs = "+", complete = function(_, line)
	if line:match("PiReview%s+layout%s+") then
		return vim.list_extend(vim.deepcopy(require("pi-ide.review_layout").names), { "next" })
	end
	return { "overview", "commit", "jump", "next", "back", "next_unreviewed", "back_unreviewed", "mark", "layout", "nav", "note", "explanation", "help", "end", "recover" }
end })

-- Offer to restore a checkout left behind by a review that did not end cleanly.
local function review_notice() vim.schedule(function() pcall(require("pi-ide.review_checkout").notice) end) end
if vim.v.vim_did_enter == 1 then review_notice()
else vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = review_notice }) end
vim.api.nvim_create_user_command("PiStatus", function() require("pi-ide").status() end, {})

for name, action in pairs({ PiWalkNext = "next", PiWalkPrev = "back", PiWalkEnd = "end" }) do
	local function move()
		local ok, result = pcall(require("pi-ide.navigation").move, action)
		if not ok then
			vim.notify(type(result) == "table" and result.message or tostring(result), vim.log.levels.WARN)
		elseif not result then
			vim.notify("No walkthrough stop in that direction", vim.log.levels.INFO)
		end
	end
	vim.api.nvim_create_user_command(name, move, {})
	vim.keymap.set("n", "<Plug>(" .. name .. ")", move, { desc = "Pi walkthrough: " .. action })
end
vim.api.nvim_create_user_command("PiWalkJump", function(opts)
	local ok, err = pcall(require("pi-ide.navigation").jump, tonumber(opts.args))
	if not ok then vim.notify(type(err) == "table" and err.message or tostring(err), vim.log.levels.WARN) end
end, { nargs = 1 })
vim.api.nvim_create_user_command("PiWalkDismiss", function() require("pi-ide.navigation").dismiss() end, {})
for name, action in pairs({ PiWalkPeek = "peek", PiWalkExplain = "explain", PiWalkMore = "more" }) do
	local function run()
		local ok, result = pcall(require("pi-ide.navigation")[action])
		if not ok then
			vim.notify(type(result) == "table" and result.message or tostring(result), vim.log.levels.WARN)
		end
	end
	vim.api.nvim_create_user_command(name, run, {})
	vim.keymap.set("n", "<Plug>(" .. name .. ")", run, { desc = "Pi walkthrough: " .. action })
end

vim.api.nvim_create_autocmd("VimLeavePre", {
	callback = function()
		pcall(function() require("pi-ide").stop() end)
	end,
})
