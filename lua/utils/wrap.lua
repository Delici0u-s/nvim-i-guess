-- Line wrap toggle that is remembered per filetype across sessions.
--
-- Toggling saves the new value for the current buffer's filetype; windows
-- showing a buffer of that filetype get it from then on. Filetypes never
-- toggled keep their normal defaults (global nowrap, markdown's ftplugin wrap).
-- Logic only -- the key is in configs/keymaps/editor.lua.

local M = {}

M.settings = {
	state_file = vim.fs.joinpath(vim.fn.stdpath("state"), "wrap.json"),
}

local saved -- { [filetype] = boolean }, read once on first use

local function load()
	if saved then
		return saved
	end
	saved = {}
	local fd = io.open(M.settings.state_file, "r")
	if fd then
		local ok, data = pcall(vim.json.decode, fd:read("*a"))
		fd:close()
		saved = ok and type(data) == "table" and data or {}
	end
	return saved
end

local function save()
	vim.fn.mkdir(vim.fs.dirname(M.settings.state_file), "p")
	local fd = io.open(M.settings.state_file, "w")
	if not fd then
		vim.notify("Wrap: can't write " .. M.settings.state_file, vim.log.levels.WARN)
		return
	end
	-- An empty Lua table encodes as a JSON array; keep it an object.
	fd:write(next(saved) and vim.json.encode(saved) or "{}")
	fd:close()
end

--- Saved wrap value for buffer `buf`'s filetype, or nil if never toggled.
function M.saved(buf)
	return load()[vim.bo[buf].filetype]
end

--- Flip wrap in the current window and remember it for this filetype.
function M.toggle()
	local wrap = not vim.wo.wrap
	vim.wo.wrap = wrap
	load()[vim.bo.filetype] = wrap
	save()
	local ft = vim.bo.filetype ~= "" and vim.bo.filetype or "no filetype"
	vim.notify(("Line wrap %s (%s)"):format(wrap and "on" or "off", ft))
end

--- Apply saved values whenever a buffer gets a filetype or a window.
--- FileType autocmds made here run after ftplugins, so a saved value wins.
function M.setup()
	vim.api.nvim_create_autocmd({ "FileType", "BufWinEnter" }, {
		group = vim.api.nvim_create_augroup("remembered_wrap", { clear = true }),
		callback = function(ev)
			local wrap = M.saved(ev.buf)
			-- Usually the current window; else the first one showing the buffer.
			local win = vim.api.nvim_get_current_buf() == ev.buf and vim.api.nvim_get_current_win()
				or vim.fn.bufwinid(ev.buf)
			if wrap ~= nil and win ~= -1 then
				vim.wo[win].wrap = wrap
			end
		end,
		desc = "Apply the remembered line wrap for this filetype",
	})
end

return M
