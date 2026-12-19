-- Review key bindings. Defaults can be overridden or disabled (false) with
-- require('pi-ide').setup({ review = { keys = { mark = 'x', help = false } } }).
-- Each value is a key or a list of keys. `source` keys apply in the checked-out
-- source buffer, which keeps the user's own mappings when a key is taken.
local M = {}

-- name, default, description, panes ('all' review panes, or specific roles)
M.actions = {
	{ 'open', '<CR>', 'Open the selected commit, file or hunk' },
	{ 'next', ']h', 'Next hunk' },
	{ 'back', '[h', 'Previous hunk' },
	{ 'next_unreviewed', ']u', 'Next unreviewed hunk' },
	{ 'back_unreviewed', '[u', 'Previous unreviewed hunk' },
	{ 'mark', 'm', 'Toggle reviewed' },
	{ 'overview', 'O', 'Commit overview / back to the hunk' },
	{ 'details', 'd', 'Commit details (again to focus)' },
	{ 'note', 'E', 'Show or hide the hunk hint' },
	{ 'nav', 'N', 'Show or hide navigation' },
	{ 'layout_next', 'L', 'Next layout' },
	{ 'layout_inline', '1', 'Inline layout' },
	{ 'layout_stacked', '2', 'Stacked layout' },
	{ 'layout_split', '3', 'Split layout' },
	{ 'pane_left', 'h', 'Previous drawer pane' },
	{ 'pane_right', 'l', 'Next drawer pane' },
	{ 'scroll_down', '<C-d>', 'Scroll the hint down' },
	{ 'scroll_up', '<C-u>', 'Scroll the hint up' },
	{ 'help', '?', 'Show these keys' },
	{ 'explanation', '<C-o>', 'Expand or collapse the explanation in Pi' },
	{ 'explain', 'R', 'Regenerate the hint or explanation (retry, resume)' },
	{ 'quit', 'Q', 'End the review and restore the checkout' },
	-- Inside the commit details popup.
	{ 'copy', 'c', 'Copy the commit hash (details popup)' },
}

M.source_actions = {
	{ 'note', { '<M-e>', '<LocalLeader>re' }, 'Show or hide the hunk hint' },
	{ 'scroll_down', '<M-d>', 'Scroll the hint down' },
	{ 'scroll_up', '<M-u>', 'Scroll the hint up' },
	{ 'explanation', '<M-o>', 'Expand or collapse the explanation in Pi' },
	{ 'explain', '<M-r>', 'Regenerate the hint or explanation (retry, resume)' },
	{ 'nav', '<LocalLeader>rn', 'Show or hide navigation' },
	{ 'layout_next', '<LocalLeader>rl', 'Next layout' },
	{ 'layout_inline', '<LocalLeader>r1', 'Inline layout' },
	{ 'layout_stacked', '<LocalLeader>r2', 'Stacked layout' },
	{ 'layout_split', '<LocalLeader>r3', 'Split layout' },
	{ 'help', '<LocalLeader>r?', 'Show review keys' },
}

local function normalize(value, name)
	if value == false or value == nil then return {} end
	if type(value) == 'string' then value = { value } end
	assert(type(value) == 'table', 'review.keys.' .. name .. ' must be a key, a list of keys or false')
	for _, key in ipairs(value) do assert(type(key) == 'string' and key ~= '', 'review.keys.' .. name .. ' has an invalid key') end
	return value
end

local function resolve(list, overrides)
	local result = {}
	for _, action in ipairs(list) do
		local name = action[1]
		local value = action[2]
		if overrides and overrides[name] ~= nil then value = overrides[name] end
		result[name] = normalize(value, name)
	end
	return result
end

-- Keys after applying user configuration: { name = { 'key', ... } }.
function M.get()
	local config = (require('pi-ide').config or {}).review or {}
	local keys = config.keys or {}
	assert(type(keys) == 'table', 'review.keys must be a table')
	return resolve(M.actions, keys), resolve(M.source_actions, keys.source)
end

return M
