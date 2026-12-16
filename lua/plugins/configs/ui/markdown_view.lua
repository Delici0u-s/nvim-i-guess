-- Markdown reading view: correct soft wrap around rendered inline math.
--
-- Neovim < 0.13 wraps a line as if concealed text were still there: a hidden
-- 60-character formula source still takes 60 cells of its screen rows, so
-- lines (and tables) break early after every formula. Nothing in a buffer
-- that contains the source can avoid that, so this shows another buffer:
--
-- * The view (V) is a scratch copy of the markdown file (S), line for line,
--   with every inline formula replaced by a placeholder of figure spaces
--   (U+2007, not a 'breakat' character, so 'linebreak' moves it whole) exactly
--   as wide as its image, and the image drawn over it. Nothing is concealed,
--   so V wraps where it looks like it should.
-- * In Normal mode, when Neovim is idle (SafeState), a window showing S shows
--   V instead, at the same line and the matching column.
-- * Keys that only look around (motions, scrolling, counts, see READ_KEYS)
--   run in V. Before any other key (edits, operators, Insert, Visual, :, /,
--   u, leader mappings, marks, jumps) is processed, vim.on_key switches the
--   window to S at the matching position, so the key acts on the real file.
--   Once S is idle in Normal mode, V returns.
-- * The window keeps its options across the switch both ways; V stays unmodifiable, unlisted and free of
--   LSP clients. Only windows with 'wrap' get a view: without wrap there's
--   nothing to fix.
--
-- A line's view text is cached by its source text (formulas are found with
-- snacks' own image scan), so after an edit only changed lines are redone.
-- Placeholder widths come from the images themselves: a formula whose width
-- isn't known yet stays as source text, measured by a hidden placement, and
-- its line is rebuilt once the width is in.
--
-- Turns itself off from FIXED_IN on, where 'wrap' honours concealed width.
-- vim.g.markdown_view_off disables it (<C-R>v, render_markdown.lua).

local M = {}

local images = require("plugins.configs.ui.snacks_image")

-- First Neovim with conceal-aware 'wrap' (news-0.13: "'wrap' is now
-- conceal-aware", neovim PR #40897); from here on this module does nothing.
local FIXED_IN = "nvim-0.13"

-- Placeholder cell for a formula in the view (see header).
local PLACEHOLDER = "\u{2007}"

-- Normal-mode keys that run in the view (see header). Keys taking a
-- character argument, and two-key commands by prefix, are listed apart.
local READ_KEYS = {}
for _, k in ipairs({
	"h", "j", "k", "l", "w", "b", "e", "W", "B", "E", "0", "^", "$", ";", ",",
	"1", "2", "3", "4", "5", "6", "7", "8", "9",
	"<Esc>", "<Up>", "<Down>", "<Left>", "<Right>", "<Home>", "<End>", "<PageUp>", "<PageDown>",
	"<C-D>", "<C-U>", "<C-F>", "<C-B>", "<C-E>", "<C-Y>",
	"<ScrollWheelUp>", "<ScrollWheelDown>", "<ScrollWheelLeft>", "<ScrollWheelRight>",
	"<LeftMouse>", "<LeftRelease>", "<MouseMove>",
}) do
	READ_KEYS[k] = true
end
local ARG_KEYS = { f = true, F = true, t = true, T = true }
local PREFIX_KEYS = {
	g = { j = true, k = true, ["0"] = true, ["$"] = true, ["_"] = true, e = true, E = true, m = true, M = true },
	z = { t = true, z = true, b = true, ["<CR>"] = true, ["."] = true, ["-"] = true, h = true, l = true, s = true, e = true },
}

-- Window options not carried across a switch.
local KEEP_WINDOW_OPTIONS = { scroll = true, previewwindow = true, winfixbuf = true, diff = true }

---@class markdown.View
---@field src number source buffer S
---@field buf number view buffer V
---@field lines string[] V's text
---@field segs (markdown.Seg[]|false)[] per line: formulas, false if none, nil if not scanned
---@field imgs table<number, snacks.image.Placement[]> per line
---@field scanning? boolean

---@class markdown.Seg
---@field src string rendered source of the formula
---@field s integer byte range in S (0-based, end exclusive)
---@field e integer
---@field vs integer byte range in V
---@field ve integer
---@field w? integer placeholder width; nil while measuring (source text kept)

---@type table<number, markdown.View> by source buffer
local views = {}
---@type table<number, markdown.View> by view buffer
local by_view = {}

-- Inline formulas of a source line, by the line's text (empty: none); a line
-- not in here hasn't been scanned yet.
---@type table<string, {src: string, s: integer, e: integer}[]>
local formulas_of = {}
-- Image widths in cells, by rendered source.
---@type table<string, integer>
local widths = {}

function M.enabled()
	return vim.fn.has(FIXED_IN) == 0 and not vim.g.markdown_view_off
end

--- Build a line's view text and segments from its formulas.
---@param text string
---@param found {src: string, s: integer, e: integer}[]
---@return string, markdown.Seg[]
local function build(text, found)
	local out, segs, at = {}, {}, 0
	local len = 0
	for _, f in ipairs(found) do
		out[#out + 1] = text:sub(at + 1, f.s)
		len = len + (f.s - at)
		local w = widths[f.src]
		local piece = w and PLACEHOLDER:rep(w) or text:sub(f.s + 1, f.e)
		segs[#segs + 1] = { src = f.src, s = f.s, e = f.e, vs = len, ve = len + #piece, w = w }
		out[#out + 1] = piece
		len = len + #piece
		at = f.e
	end
	out[#out + 1] = text:sub(at + 1)
	return table.concat(out), segs
end

--- Map a byte column between S and V on line `lnum` (to_view: S -> V).
---@param v markdown.View
---@param lnum integer
---@param col integer
---@param to_view boolean
local function map_col(v, lnum, col, to_view)
	local delta = 0
	for _, seg in ipairs(v.segs[lnum] or {}) do
		local from_s, from_e = seg.s, seg.e
		local to_s = seg.vs
		if not to_view then
			from_s, from_e, to_s = seg.vs, seg.ve, seg.s
		end
		if col < from_s then
			break
		elseif col < from_e then
			return to_s
		end
		delta = (to_view and (seg.ve - seg.e) or (seg.e - seg.ve))
	end
	return math.max(0, col + delta)
end

---@param v markdown.View
---@param lnum integer
local function close_line(v, lnum)
	for _, img in ipairs(v.imgs[lnum] or {}) do
		images.untrack(img)
		img:close()
	end
	v.imgs[lnum] = nil
end

local sync

--- Placements for the formulas of V's visible lines; scan lines not seen yet.
---@param v markdown.View
local function fill(v)
	local from, to
	for _, win in ipairs(vim.fn.win_findbuf(v.buf)) do
		local info = vim.fn.getwininfo(win)[1]
		from = math.min(from or info.topline, info.topline)
		to = math.max(to or info.botline, info.botline)
	end
	if not from then
		return
	end
	to = math.min(to, #v.lines)
	local unscanned = false
	for lnum = from, to do
		if v.segs[lnum] == nil then
			unscanned = true
		elseif v.segs[lnum] and not v.imgs[lnum] then
			v.imgs[lnum] = {}
			for _, seg in ipairs(v.segs[lnum]) do
				local img = Snacks.image.placement.new(v.buf, seg.src, {
					inline = true,
					conceal = false,
					type = "math",
					view = true,
					view_raw = not seg.w,
					pos = { lnum, seg.vs },
					range = { lnum, seg.vs, lnum, seg.ve },
					on_width = function(w)
						if widths[seg.src] ~= w then
							widths[seg.src] = w
							vim.schedule(function()
								sync(v)
							end)
						end
					end,
				})
				images.track(img)
				table.insert(v.imgs[lnum], img)
			end
		end
	end
	if unscanned and not v.scanning then
		v.scanning = true
		Snacks.image.doc.find(v.src, function(matches)
			local found = {}
			for _, m in ipairs(matches) do
				local r = m.range
				if m.src and r and r[1] == r[3] and images.is_inline_math(m.src) then
					found[r[1]] = found[r[1]] or {}
					table.insert(found[r[1]], { src = m.src, s = r[2], e = r[4] })
				end
			end
			local lines = vim.api.nvim_buf_get_lines(v.src, from - 1, to, false)
			for i, text in ipairs(lines) do
				local f = found[from + i - 1] or {}
				table.sort(f, function(a, b)
					return a.s < b.s
				end)
				formulas_of[text] = f
			end
			v.scanning = false
			sync(v)
		end, { from = from, to = to })
	end
end

--- Bring V's text in line with S (only lines whose view text changed), then
--- fill the visible part.
---@param v markdown.View
function sync(v)
	if not (vim.api.nvim_buf_is_valid(v.src) and vim.api.nvim_buf_is_valid(v.buf)) then
		return
	end
	local src_lines = vim.api.nvim_buf_get_lines(v.src, 0, -1, false)
	local want, want_segs = {}, {}
	for i, text in ipairs(src_lines) do
		local found = formulas_of[text]
		if found then
			if #found > 0 then
				want[i], want_segs[i] = build(text, found)
			else
				want[i], want_segs[i] = text, false
			end
		else
			want[i] = text -- not scanned yet: segs stay nil
		end
	end

	-- splice only the changed block, so placements elsewhere survive
	local old = v.lines
	local a = 1
	while a <= #old and a <= #want and old[a] == want[a] do
		a = a + 1
	end
	local b_old, b_new = #old, #want
	while b_old >= a and b_new >= a and old[b_old] == want[b_new] do
		b_old, b_new = b_old - 1, b_new - 1
	end
	if a <= b_old or a <= b_new then
		for lnum = a, b_old do
			close_line(v, lnum)
		end
		local delta = (b_new - a + 1) - (b_old - a + 1)
		local imgs = {}
		for lnum, list in pairs(v.imgs) do
			if lnum < a then
				imgs[lnum] = list
			elseif lnum > b_old then
				for _, img in ipairs(list) do
					local r, p = img.opts.range, img.opts.pos
					r[1], r[3], p[1] = r[1] + delta, r[3] + delta, p[1] + delta
				end
				imgs[lnum + delta] = list
			end
		end
		v.imgs = imgs
		vim.bo[v.buf].modifiable = true
		vim.api.nvim_buf_set_lines(v.buf, a - 1, b_old, false, vim.list_slice(want, a, b_new))
		vim.bo[v.buf].modifiable = false
		for _, list in pairs(v.imgs) do
			for _, img in ipairs(list) do
				img:update()
			end
		end
	end
	-- same text, new segments (scanned, or measured widths): redo placements
	for i = 1, #want do
		local seen, now = v.segs[i], want_segs[i]
		if i < a or i > b_new then
			if (seen == nil) ~= (now == nil) or (seen and now and #seen ~= #now) then
				close_line(v, i)
			end
		end
	end
	v.lines, v.segs = want, want_segs
	fill(v)
end

--- The view of source buffer `buf`, created on first use.
---@param buf number
---@return markdown.View
local function view_of(buf)
	local v = views[buf]
	if v and vim.api.nvim_buf_is_valid(v.buf) then
		return v
	end
	local V = vim.api.nvim_create_buf(false, true)
	v = { src = buf, buf = V, lines = { "" }, segs = {}, imgs = {} }
	views[buf], by_view[V] = v, v
	vim.b[V].markdown_view_of = buf
	pcall(vim.api.nvim_buf_set_name, V, vim.api.nvim_buf_get_name(buf) .. " [view]")
	Snacks.util.bo(V, { buftype = "nofile", bufhidden = "hide", swapfile = false, undolevels = -1 })
	sync(v)
	vim.bo[V].filetype = vim.bo[buf].filetype
	vim.bo[V].modifiable = false

	vim.api.nvim_buf_attach(buf, false, {
		on_lines = function()
			if not views[buf] then
				return true
			end
			if #vim.fn.win_findbuf(V) > 0 then
				vim.schedule(function()
					sync(v)
				end)
			end
		end,
	})
	local group = vim.api.nvim_create_augroup("markdown_view." .. V, { clear = true })
	vim.api.nvim_create_autocmd({ "WinScrolled", "WinResized" }, {
		group = group,
		callback = function()
			if #vim.fn.win_findbuf(V) > 0 then
				vim.schedule(function()
					fill(v)
					for _, list in pairs(v.imgs) do
						for _, img in ipairs(list) do
							img:update()
						end
					end
				end)
			end
		end,
	})
	vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
		group = group,
		buffer = buf,
		once = true,
		callback = function()
			views[buf], by_view[V] = nil, nil
			pcall(vim.api.nvim_del_augroup_by_id, group)
			vim.schedule(function()
				if vim.api.nvim_buf_is_valid(V) then
					vim.api.nvim_buf_delete(V, { force = true })
				end
			end)
		end,
	})
	return v
end

--- Show `to` in `win` in place of `from`, keeping the view on the same line
--- and the cursor on the matching column.
---@param win number
---@param v markdown.View
---@param to_view boolean
local function swap(win, v, to_view)
	local to = to_view and v.buf or v.src
	local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
	-- the window keeps its options whichever buffer it shows (BufWinEnter
	-- handlers, e.g. the remembered wrap, would otherwise reset them)
	local opts = {}
	for name, info in pairs(vim.api.nvim_get_all_options_info()) do
		if info.scope == "win" and not KEEP_WINDOW_OPTIONS[name] then
			opts[name] = vim.api.nvim_get_option_value(name, { win = win })
		end
	end
	local lnum = math.min(view.lnum, vim.api.nvim_buf_line_count(to))
	view.col = map_col(v, lnum, view.col, to_view)
	view.lnum = lnum
	view.curswant = nil
	vim.api.nvim_win_call(win, function()
		vim.cmd(("keepalt keepjumps buffer %d"):format(to))
		for name, value in pairs(opts) do
			pcall(vim.api.nvim_set_option_value, name, value, { win = win, scope = "local" })
		end
		vim.fn.winrestview(view)
	end)
	if to_view then
		fill(v)
	end
end

--- Whether `win`, showing `buf`, should show a view (see header).
local function wants_view(win, buf)
	return M.enabled()
		and not vim.g.markdown_images_off
		and vim.bo[buf].buftype == ""
		and vim.bo[buf].filetype == "markdown"
		and vim.b[buf].snacks_image_attached
		and vim.api.nvim_win_get_config(win).relative == ""
		and vim.wo[win].wrap
		and not vim.wo[win].diff
end

-- Read-only key state: prefix ("g", "z") or argument (after f/t) pending.
local prefix, want_arg = nil, false

--- Whether typed key(s) `keys` only look around (see READ_KEYS).
---@param keys string raw keycodes
local function reads_only(keys)
	local tokens = {}
	local s = vim.fn.keytrans(keys)
	local i = 1
	while i <= #s do
		local tok = s:match("^<[^<>]+>", i) or vim.fn.strcharpart(s:sub(i), 0, 1)
		tokens[#tokens + 1] = tok
		i = i + #tok
	end
	for _, tok in ipairs(tokens) do
		if want_arg then
			want_arg = false
		elseif prefix then
			local ok = PREFIX_KEYS[prefix][tok]
			prefix = nil
			if not ok then
				return false
			end
		elseif PREFIX_KEYS[tok] then
			prefix = tok
		elseif ARG_KEYS[tok] then
			want_arg = true
		elseif not READ_KEYS[tok] then
			return false
		end
	end
	return true
end

--- Before a key that isn't read-only runs in a view, put the source in the
--- window, right here: the key then runs on the file, with any count or
--- prefix typed before it still pending. (Deferring the switch doesn't work:
--- with a count pending, Neovim runs no scheduled callbacks until the
--- command completes.)
local function on_key(_, typed)
	if typed == "" then
		return
	end
	local win = vim.api.nvim_get_current_win()
	local v = by_view[vim.api.nvim_win_get_buf(win)]
	if not v or vim.api.nvim_get_mode().mode:sub(1, 1) ~= "n" or reads_only(typed) then
		return
	end
	prefix, want_arg = nil, false
	if vim.api.nvim_buf_is_valid(v.src) then
		local ok, err = pcall(swap, win, v, false)
		if not ok then
			vim.notify("markdown_view: " .. tostring(err), vim.log.levels.ERROR)
		end
	end
end

local function on_safe_state()
	if vim.api.nvim_get_mode().mode ~= "n" or vim.fn.reg_executing() ~= "" then
		return
	end
	local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
	local v = by_view[buf]
	if v then
		if not (vim.api.nvim_buf_is_valid(v.src) and wants_view(win, v.src) and vim.wo[win].wrap) then
			swap(win, v, false) -- turned off, or wrap went off: back to the file
		end
		return
	end
	if wants_view(win, buf) then
		local view = view_of(buf)
		sync(view)
		swap(win, view, true)
	end
end

--- Show the source again in every window showing a view (turning it off).
function M.leave_all()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		local v = by_view[vim.api.nvim_win_get_buf(win)]
		if v and vim.api.nvim_buf_is_valid(v.src) then
			swap(win, v, false)
		end
	end
end

function M.setup()
	if vim.fn.has(FIXED_IN) == 1 then
		return
	end
	local group = vim.api.nvim_create_augroup("markdown_view", { clear = true })
	vim.on_key(on_key, vim.api.nvim_create_namespace("markdown_view"))
	vim.api.nvim_create_autocmd("SafeState", { group = group, callback = on_safe_state })
	vim.api.nvim_create_autocmd("LspAttach", {
		group = group,
		callback = function(ev)
			if by_view[ev.buf] then
				vim.schedule(function()
					pcall(vim.lsp.buf_detach_client, ev.buf, ev.data.client_id)
				end)
			end
		end,
	})
end

return M
