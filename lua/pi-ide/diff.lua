local M = {}
local owned = require("pi-ide.owned_buffers")

local active = {}
local refreshes = {}

function M.pending()
	return next(active) ~= nil or next(refreshes) ~= nil
end

local function find_main_editor_window()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		local buf = vim.api.nvim_win_get_buf(win)
		local cfg = vim.api.nvim_win_get_config(win)
		local floating = cfg.relative and cfg.relative ~= ""
		local buftype = vim.bo[buf].buftype
		if not floating and buftype ~= "terminal" and buftype ~= "prompt" and not owned.is_virtual(buf) then
			return win
		end
	end
	return nil
end

local function send_result(co, result)
	vim.schedule(function()
		local ok, resume_result = coroutine.resume(co, result)
		local key = tostring(co)
		if _G.pi_ide_deferred_responses and _G.pi_ide_deferred_responses[key] then
			if ok then
				_G.pi_ide_deferred_responses[key](resume_result)
			else
				_G.pi_ide_deferred_responses[key]({
					error = { code = -32603, message = "Internal error", data = tostring(resume_result) },
				})
			end
			_G.pi_ide_deferred_responses[key] = nil
		end
	end)
end

local function set_text(buf, content)
	local dos = content:find("\r\n", 1, true) and not content:gsub("\r\n", ""):find("\n", 1, true)
	local eol = content:sub(-1) == "\n"
	local lines = vim.split(dos and content:gsub("\r\n", "\n") or content, "\n", { plain = true })
	if eol then lines[#lines] = nil end
	local writable, readonly = vim.bo[buf].modifiable, vim.bo[buf].readonly
	vim.bo[buf].modifiable, vim.bo[buf].readonly = true, false
	local ok, err = pcall(function()
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].fileformat = dos and "dos" or "unix"
		vim.bo[buf].eol = eol
		vim.bo[buf].modified = false
	end)
	if vim.api.nvim_buf_is_valid(buf) then vim.bo[buf].modifiable, vim.bo[buf].readonly = writable, readonly end
	if not ok then error(err) end
end

local function get_text(buf)
	local separator = vim.bo[buf].fileformat == "dos" and "\r\n" or "\n"
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	return table.concat(lines, separator) .. (vim.bo[buf].eol and separator or "")
end

local function set_proposal(data, content)
	set_text(data.new_buf, content)
	data.proposal = content
	data.proposal_view = get_text(data.new_buf)
end

local function dirty_file(path)
	local target = vim.uv.fs_realpath(path) or path
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" and vim.bo[buf].modified then
			local name = vim.api.nvim_buf_get_name(buf)
			if name == path or vim.uv.fs_realpath(name) == target then return true end
		end
	end
	return false
end

local function draft_text(data)
	local text = get_text(data.new_buf)
	return text == data.proposal_view and data.proposal or text
end

local function revision(buf)
	return table.concat({ vim.api.nvim_buf_get_changedtick(buf), vim.bo[buf].fileformat, tostring(vim.bo[buf].eol) }, ":")
end

-- A save decision precedes the actual Pi disk write. Keep a short-lived,
-- single-use receipt, never an RPC that can reload an arbitrary path.
local function remember_refresh(tab_name, data, text)
	local buf = require("pi-ide.navigation").find_buffer(data.file_path)
	local entry = {
		client_id = data.client_id, path = data.file_path, buf = buf,
		revision = buf and revision(buf), digest = vim.fn.sha256(text), size = #text,
	}
	refreshes[tab_name] = entry
	vim.defer_fn(function()
		if refreshes[tab_name] == entry then refreshes[tab_name] = nil end
	end, 30000)
end

local function matches_disk(entry)
	local stat = vim.uv.fs_stat(entry.path)
	if not stat or stat.type ~= "file" or stat.size ~= entry.size then return false end
	local fd = vim.uv.fs_open(entry.path, "r", 0)
	if not fd then return false end
	local text = vim.uv.fs_read(fd, stat.size, 0)
	vim.uv.fs_close(fd)
	return text and vim.fn.sha256(text) == entry.digest
end

function M.refresh(tab_name, client_id)
	local entry = refreshes[tab_name]
	if not entry or entry.client_id ~= client_id then
		error({ code = -32602, message = "No accepted review awaiting refresh for this client" })
	end
	refreshes[tab_name] = nil
	local buf = entry.buf
	if not buf or not vim.api.nvim_buf_is_loaded(buf) then return "REVIEW_UNLOADED" end
	if vim.bo[buf].modified or revision(buf) ~= entry.revision
		or require("pi-ide.navigation").find_buffer(entry.path) ~= buf or not matches_disk(entry) then
		return "REVIEW_REFRESH_SKIPPED"
	end
	-- Let Neovim handle reload notifications, undo history and LSP sync.
	-- Never force :edit! or permanently change the user's autoread policy.
	local saved = vim.bo[buf].autoread
	vim.bo[buf].autoread = true
	local ok = pcall(vim.cmd, "checktime " .. buf)
	if vim.api.nvim_buf_is_valid(buf) then vim.bo[buf].autoread = saved end
	if not ok or not vim.api.nvim_buf_is_loaded(buf) or vim.bo[buf].modified then return "REVIEW_REFRESH_SKIPPED" end
	local text = get_text(buf)
	if #text <= 2 and require("pi-ide.text").is_empty(buf) then text = "" end
	if vim.bo[buf].bomb then text = "\239\187\191" .. text end
	if vim.fn.sha256(text) ~= entry.digest then return "REVIEW_REFRESH_SKIPPED" end
	require("pi-ide.selection").update()
	return "REVIEW_REFRESHED"
end

local function resolve_saved(tab_name)
	local data = active[tab_name]
	if not data or data.status ~= "pending" then return false end
	if data.staged and dirty_file(data.file_path) then
		vim.notify("Save or discard unsaved changes in the original file before accepting the review.", vim.log.levels.WARN)
		return false
	end
	data.status = "saved"
	local text = draft_text(data)
	pcall(function() vim.bo[data.new_buf].modified = false end)
	if data.refresh_after_save then remember_refresh(tab_name, data, text) end
	data.on_result("FILE_SAVED", text)
	return true
end

local function resolve_rejected(tab_name)
	local data = active[tab_name]
	if not data or data.status ~= "pending" then return end
	data.status = "rejected"
	data.on_result("DIFF_REJECTED", tab_name)
end

local function setup_autocmds(tab_name)
	local data = active[tab_name]
	local group_name = "PiIdeDiff_" .. data.new_buf
	local group = vim.api.nvim_create_augroup(group_name, { clear = true })
	data.augroup = group

	vim.api.nvim_create_autocmd("BufWriteCmd", {
		group = group,
		buffer = data.new_buf,
		callback = function()
			if resolve_saved(tab_name) then vim.schedule(function() M.cleanup(tab_name) end) end
		end,
	})

	vim.api.nvim_create_autocmd("WinClosed", {
		group = group,
		callback = function(args)
			local closed = tonumber(args.match)
			if closed == data.original_win or closed == data.new_win then
				resolve_rejected(tab_name)
				vim.schedule(function() M.cleanup(tab_name) end)
				return
			end
			if not vim.api.nvim_win_is_valid(data.original_win)
				or not vim.api.nvim_win_is_valid(data.new_win) then
				resolve_rejected(tab_name)
				vim.schedule(function() M.cleanup(tab_name) end)
			end
		end,
	})

	vim.api.nvim_create_autocmd("TabClosed", {
		group = group,
		callback = function()
			if not vim.api.nvim_tabpage_is_valid(data.tabpage) then
				resolve_rejected(tab_name)
				vim.schedule(function() M.cleanup(tab_name) end)
			end
		end,
	})

	vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
		group = group,
		buffer = data.new_buf,
		callback = function()
			resolve_rejected(tab_name)
			vim.schedule(function() M.cleanup(tab_name) end)
		end,
	})
end

local function open_diff(params, client_id, on_result, staged)
	local tab_name = params.tab_name

	if active[tab_name] or refreshes[tab_name] then
		error({ code = -32602, message = "Diff tab already exists" })
	end

	if not find_main_editor_window() then
		error({ code = -32000, message = "No suitable editor window for diff" })
	end

	vim.cmd("tabnew")
	local tabpage = vim.api.nvim_get_current_tabpage()
	local tabnew_buf = vim.api.nvim_get_current_buf()

	local data = {
		tabpage = tabpage,
		client_id = client_id,
		file_path = params.new_file_path,
		status = "opening",
		on_result = on_result,
		staged = staged,
		refresh_after_save = staged and params.refresh_after_save == true,
	}
	active[tab_name] = data
	data.initial_buf = tabnew_buf
	data.buffers = owned.new("edit", tab_name)

	local old_exists = vim.fn.filereadable(params.old_file_path) == 1
	if staged then
		local buf = data.buffers:ensure("original", { path = params.old_file_path, logical_path = params.old_file_path,
			label = "Original snapshot", readonly = true })
		data.original_buf, data.original_ephemeral = buf, true
		set_text(buf, params.old_file_contents)
		vim.bo[buf].modifiable = false
		vim.api.nvim_set_current_buf(buf)
	elseif old_exists then
		vim.cmd("edit " .. vim.fn.fnameescape(params.old_file_path))
	else
		local buf = data.buffers:ensure("original", { path = params.old_file_path, logical_path = params.old_file_path,
			label = "Original snapshot", readonly = true })
		data.original_buf, data.original_ephemeral = buf, true
		vim.api.nvim_set_current_buf(buf)
	end
	local original_win = vim.api.nvim_get_current_win()
	local original_buf = vim.api.nvim_get_current_buf()
	data.original_win, data.original_buf = original_win, original_buf
	-- :tabnew creates an empty unnamed buffer that lingers in the bufferlist.
	-- Drop it now (skipped if :edit reused it as original_buf).
	if tabnew_buf ~= original_buf and vim.api.nvim_buf_is_valid(tabnew_buf)
		and vim.api.nvim_buf_get_name(tabnew_buf) == "" and not vim.bo[tabnew_buf].modified
		and vim.api.nvim_buf_line_count(tabnew_buf) == 1 and vim.api.nvim_buf_get_lines(tabnew_buf,0,1,false)[1] == "" then
		pcall(vim.api.nvim_buf_delete, tabnew_buf, { force = true })
	end

	vim.cmd(vim.o.columns < 120 and "belowright split" or "vsplit")
	local new_buf = data.buffers:ensure("proposed", { path = params.new_file_path, logical_path = params.new_file_path,
		label = "Proposed changes", buftype = "acwrite", modifiable = true })
	data.new_buf = new_buf
	vim.api.nvim_set_current_buf(new_buf)
	set_proposal(data, params.new_file_contents)
	local ft = vim.bo[original_buf].filetype
	if ft == nil or ft == "" then
		ft = vim.filetype.match({ filename = params.new_file_path })
			or vim.filetype.match({ filename = params.old_file_path })
			or ""
	end
	if ft ~= "" then
		pcall(vim.api.nvim_buf_call, new_buf, function() vim.bo[new_buf].filetype = ft end)
		if vim.bo[original_buf].filetype == "" then
			pcall(vim.api.nvim_win_call, original_win, function() vim.bo[original_buf].filetype = ft end)
		end
	end
	local function label(role, path)
		local name = vim.fn.fnamemodify(path, ":t"):gsub("[%c]", " "):gsub("%%", "%%%%")
		return "%#Title# " .. role .. "%*  %<" .. name
	end
	vim.wo[original_win].winbar = label(staged and "Original snapshot" or "Original", params.old_file_path)
	vim.wo.winbar = label("Proposed", params.new_file_path)
	-- FileType hooks may set window-local folds. Enable diff in both panes
	-- only after those hooks have configured the buffers.
	vim.api.nvim_win_call(original_win, function() vim.cmd("diffthis") end)
	vim.cmd("diffthis")
	local new_win = vim.api.nvim_get_current_win()

	pcall(vim.api.nvim_set_option_value, "winfixbuf", true, { scope = "local", win = original_win })
	pcall(vim.api.nvim_set_option_value, "winfixbuf", true, { scope = "local", win = new_win })

	data.new_win = new_win
	if staged and params.allow_replan then
		for _, buf in ipairs({ original_buf, new_buf }) do
			vim.api.nvim_buf_create_user_command(buf, "PiReplan", function()
				if data.status == "pending" then data.on_result("REPLAN_REQUEST") end
			end, { desc = "Pause Pi and keep this draft without saving it" })
		end
		vim.wo[new_win].winbar = label("Proposed", params.new_file_path)
			.. " %= :w save   :PiReplan park   :tabclose discard "
	end
	setup_autocmds(tab_name)
	data.status = "pending"
end

function M.open(params, client_id, on_result, staged)
	local existed = active[params.tab_name] ~= nil
	local ok, err = pcall(open_diff, params, client_id, on_result, staged)
	if not ok then
		if not existed then M.cleanup(params.tab_name) end
		error(err)
	end
	return revision(active[params.tab_name].new_buf)
end

function M.open_blocking(params, client_id)
	local co = coroutine.running()
	M.open(params, client_id, function(status, text)
		send_result(co, { content = { { type = "text", text = status }, { type = "text", text = text } } })
	end, false)
	return coroutine.yield()
end

local function owned_review(tab_name, client_id)
	local data = active[tab_name]
	if not data or data.client_id ~= client_id or not data.staged or data.status ~= "pending"
		or not vim.api.nvim_win_is_valid(data.new_win) or not vim.api.nvim_buf_is_valid(data.new_buf) then
		error({ code = -32602, message = "No open review with that ID" })
	end
	return data
end

function M.get_draft(tab_name, client_id)
	local data = owned_review(tab_name, client_id)
	return revision(data.new_buf), draft_text(data)
end

-- Pi holds the matching draft before asking us to close. This operation
-- must never emit a save or rejection, even when WinClosed fires.
function M.park(tab_name, client_id, expected_revision)
	local data = owned_review(tab_name, client_id)
	if revision(data.new_buf) ~= expected_revision then return "DIFF_STALE" end
	data.status = "parked"
	M.cleanup(tab_name)
	return "DIFF_PARKED"
end

function M.update(tab_name, content, client_id, expected_revision)
	local data = owned_review(tab_name, client_id)
	local buf = data.new_buf
	local current = revision(buf)
	if expected_revision ~= nil then
		if expected_revision ~= current then return "DIFF_STALE", current end
	elseif vim.bo[buf].modified or get_text(buf) ~= data.proposal_view then
		-- A staged client predating versioned reviews cannot confirm a stale edit.
		error({ code = -32000, message = "The IDE proposal has unsaved editor changes. Update refused; accept them with :w or close the diff to discard them." })
	end
	vim.api.nvim_win_call(data.new_win, function()
		local view = vim.fn.winsaveview()
		set_proposal(data, content)
		vim.cmd("diffupdate")
		vim.fn.winrestview(view)
	end)
	return "DIFF_UPDATED", revision(buf)
end

function M.cleanup(tab_name)
	local data = active[tab_name]
	if not data then return end
	active[tab_name] = nil

	if data.augroup then pcall(vim.api.nvim_del_augroup_by_id, data.augroup) end

	if data.original_win and vim.api.nvim_win_is_valid(data.original_win) then
		pcall(vim.api.nvim_set_option_value, "winfixbuf", false, { scope = "local", win = data.original_win })
	end
	if data.new_win and vim.api.nvim_win_is_valid(data.new_win) then
		pcall(vim.api.nvim_set_option_value, "winfixbuf", false, { scope = "local", win = data.new_win })
	end

	if data.tabpage and vim.api.nvim_tabpage_is_valid(data.tabpage) then
		local num = vim.api.nvim_tabpage_get_number(data.tabpage)
		pcall(vim.cmd, "tabclose " .. num)
	end

	if data.buffers then data.buffers:close() end
	local initial = data.initial_buf
	if initial and vim.api.nvim_buf_is_valid(initial) and vim.api.nvim_buf_get_name(initial) == ""
		and not vim.bo[initial].modified and vim.api.nvim_buf_line_count(initial) == 1
		and vim.api.nvim_buf_get_lines(initial,0,1,false)[1] == "" then
		pcall(vim.api.nvim_buf_delete, initial, { force = true })
	end

	if data.file_path and not data.refresh_after_save then
		local abs = vim.fn.fnamemodify(data.file_path, ":p")
		vim.defer_fn(function()
			for _, buf in ipairs(vim.api.nvim_list_bufs()) do
				if vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_buf_get_name(buf) == abs then
					vim.api.nvim_buf_call(buf, function() pcall(vim.cmd, "silent! checktime") end)
				end
			end
		end, 300)
	end
end

function M.close_tab(tab_name, client_id)
	local data = active[tab_name]
	if not data or (client_id and data.client_id ~= client_id) then return end
	if data.status == "pending" then resolve_rejected(tab_name) end
	M.cleanup(tab_name)
end

function M.close_client(client_id)
	for name, entry in pairs(refreshes) do
		if entry.client_id == client_id then refreshes[name] = nil end
	end
	for tab_name, data in pairs(active) do
		if data.client_id == client_id then M.close_tab(tab_name, client_id) end
	end
end

function M.close_all()
	refreshes = {}
	for tab_name, _ in pairs(active) do M.close_tab(tab_name) end
end

return M
