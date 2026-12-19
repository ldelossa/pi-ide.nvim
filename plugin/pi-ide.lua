if vim.g.loaded_pi_ide then return end
vim.g.loaded_pi_ide = true

-- :Pi, :PiReview and :PiWalk with subcommands, completion and inline hints.
local commands = require("pi-ide.commands")
commands.setup()

-- <Plug> maps for both modes, named after the subcommands they run.
for name, args in pairs({
	PiReviewNext = { "PiReview", "next" }, PiReviewPrev = { "PiReview", "prev" },
	PiReviewNextUnreviewed = { "PiReview", "next", "unreviewed" }, PiReviewPrevUnreviewed = { "PiReview", "prev", "unreviewed" },
	PiReviewMark = { "PiReview", "mark" }, PiReviewOverview = { "PiReview", "overview" },
	PiReviewExplain = { "PiReview", "explain" }, PiReviewMore = { "PiReview", "more" }, PiReviewEnd = { "PiReview", "end" },
	PiWalkNext = { "PiWalk", "next" }, PiWalkPrev = { "PiWalk", "prev" }, PiWalkEnd = { "PiWalk", "end" },
	PiWalkPeek = { "PiWalk", "peek" }, PiWalkExplain = { "PiWalk", "explain" }, PiWalkMore = { "PiWalk", "more" },
}) do
	vim.keymap.set("n", "<Plug>(" .. name .. ")", function() vim.cmd(table.concat(args, " ")) end,
		{ desc = ":" .. table.concat(args, " ") })
end

-- Offer to restore a checkout left behind by a review that did not end cleanly.
local function review_notice() vim.schedule(function() pcall(require("pi-ide.review_checkout").notice) end) end
if vim.v.vim_did_enter == 1 then review_notice()
else vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = review_notice }) end

vim.api.nvim_create_autocmd("VimLeavePre", {
	callback = function()
		pcall(function() require("pi-ide").stop() end)
	end,
})
