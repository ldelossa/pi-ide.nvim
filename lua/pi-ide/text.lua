local M = {}

-- JSON text sent over the IDE connection must end on a UTF-8 boundary.
function M.prefix(text, max_bytes)
	if #text <= max_bytes then return text end
	local n = max_bytes
	while n > 0 and text:byte(n + 1) >= 128 and text:byte(n + 1) < 192 do n = n - 1 end
	return text:sub(1, n)
end

-- Neovim exposes one empty line with 'eol' for both an empty file and a
-- single LF. line2byte(2) is not reliable after a checktime reload.
function M.is_empty(buf)
	return vim.api.nvim_buf_line_count(buf) == 1 and vim.api.nvim_buf_call(buf, function()
		return vim.fn.wordcount().bytes == 0
	end)
end

return M
