-- Extensions to snacks.image inline (document) rendering. snacks has no public
-- API for these, so they wrap methods of the internal `snacks.image.inline`
-- class; if a snacks update breaks toggling or live preview, look here.
--
-- * vim.g.markdown_images_off  -- hide all inline images (<C-R>m, render_markdown.lua)
-- * vim.g.markdown_live_off    -- disable live preview (<C-R>l)
-- * vim.g.markdown_math_scale  -- inline math glyph size vs. text (default below)
--
-- Live preview: upstream hides a concealed image while the cursor is inside
-- its source. Instead, switch that placement to non-concealed so snacks draws
-- it as virtual lines below the source, and restore it when the cursor leaves.
--
-- Sizing:
-- * Inline math ($x$, \(x\)): snacks renders every formula as display math
--   (\[x\]) and trims it to its ink, so `T`, `2\pi` and a fraction come out
--   at unrelated heights and each gets stretched to a full row. Instead,
--   render it as inline math with a strut and trim only the sides: every
--   inline image is then one strut tall, so one row maps to one line and
--   all formulas share one glyph size. The strut is LaTeX's \strut divided
--   by markdown_math_scale: a shorter strut makes the glyphs fill more of
--   the row. Computer Modern reads smaller than a terminal font at equal
--   cap height, hence a default above 1.
-- * Math in running text is held to one row (snacks only draws height-1
--   images inside a line), and no wider than its content (snacks pads such
--   images by a few cells). Lifted while live.
-- * Math in a table cell takes exactly as many cells as its source text
--   (image + blank padding, or shrunk to fit), so render-markdown's column
--   widths, measured on the source, stay right.
-- * Math and diagrams ignore the doc max_width/max_height caps (those are
--   for photos); only the window limits them, so long formulas aren't shrunk.
-- * Diagrams are shown at most 1:1 with their pixels: mmdc tags PNGs 72 dpi,
--   which snacks would scale up by 96/72 x screen scale into a blur. Inline
--   they must also fit the window height: Neovim can't scroll part-way
--   through virtual lines, so a taller image would have an unreachable middle.
-- * Diagrams render at their natural size: mermaid otherwise squeezes every
--   diagram into mmdc's page width (useMaxWidth). The diagram types come from
--   the installed mermaid's own config types, see mermaid_config().
-- * M.zoom() opens the image under the cursor in its own tab, drawn over
--   real buffer lines so a tall diagram scrolls like text.
--
-- Terminal detection: snacks recognises some terminals (Ghostty) only by their
-- answer to a version query, with a 1 s timeout. A cold start (double-clicked
-- file -> `ghostty -e nvim`) can answer too late, which turns images off for
-- the session. setup() also accepts the terminal's own $TERM_PROGRAM.

local M = {}

-- Rows an image may take while it sits in a line of text.
local FLOW_ROWS = 1

-- Default for vim.g.markdown_math_scale. Above ~1.15, brackets and
-- superscripts outgrow the strut and come out smaller than other symbols.
local MATH_SCALE = 1.15

-- LaTeX's \strut: height and depth as fractions of \baselineskip.
local STRUT_HEIGHT, STRUT_DEPTH = 0.7, 0.3

-- File-type tag for inline math sources (`<hash>-content.<tag>.tex`). snacks
-- picks the ImageMagick args by this tag (convert.magick[tag]).
local INLINE_MATH = "mathline"

--- The formula inside inline-math delimiters, or nil for display math.
---@param raw string
local function inline_math(raw)
	if raw:find("^%$%$") then
		return nil
	elseif raw:find("^%$") then
		return (raw:gsub("^%$`?", ""):gsub("`?%$$", ""))
	elseif raw:find("^\\%(") then
		return (raw:gsub("^\\%(", ""):gsub("\\%)$", ""))
	end
end

--- Invisible rule that fixes an inline formula's height (see Sizing).
local function strut()
	local k = tonumber(vim.g.markdown_math_scale) or MATH_SCALE
	return ("\\vrule height %.4f\\baselineskip depth %.4f\\baselineskip width 0pt"):format(
		STRUT_HEIGHT / k,
		STRUT_DEPTH / k
	)
end

--- Same args as snacks' math conversion, but trimming only left and right,
--- so the strut's full height survives.
---@param args snacks.image.args
local function side_trim(args)
	return function()
		local ret = vim.deepcopy(type(args) == "function" and args() or args)
		for i, a in ipairs(ret) do
			if a == "-trim" then
				table.insert(ret, i, "trim:edges=east,west")
				table.insert(ret, i, "-define")
				break
			end
		end
		return ret
	end
end

--- Same rule snacks uses (placement.lua is_inline): a single-line source
--- with other text before or after it on that line.
---@param buf number
---@param range? number[] 1-indexed {row, col, end_row, end_col}
local function in_text_flow(buf, range)
	if not range or range[1] ~= range[3] then
		return false
	end
	local line = vim.api.nvim_buf_get_lines(buf, range[1] - 1, range[1], false)[1] or ""
	return line:sub(1, range[2]):find("%S") ~= nil or line:sub(range[4] + 1):find("%S") ~= nil
end

---@param buf number
---@param row number 0-indexed
---@param col number 0-indexed
local function in_table(buf, row, col)
	local ok, node = pcall(vim.treesitter.get_node, { bufnr = buf, pos = { row, col }, ignore_injections = true })
	while ok and node do
		if node:type() == "pipe_table" then
			return true
		end
		node = node:parent()
	end
	return false
end

--- Display width of a placement's source text if it sits in a table cell.
---@param img snacks.image.Placement
---@return integer?
local function table_cell_width(img)
	local r = img.opts.range
	if not r or r[1] ~= r[3] or not in_table(img.buf, r[1] - 1, r[2]) then
		return nil
	end
	local ok, text = pcall(vim.api.nvim_buf_get_text, img.buf, r[1] - 1, r[2], r[3] - 1, r[4], {})
	return ok and vim.api.nvim_strwidth(table.concat(text)) or nil
end

--- mermaid's per-diagram config keys (flowchart, sequence, ...), read from
--- the `MermaidConfig` interface of the mermaid package next to mmdc.
---@return string[]
local function mermaid_diagram_types()
	local cli = vim.fn.exepath("mmdc")
	if cli == "" then
		return {}
	end
	for dir in vim.fs.parents(vim.fn.resolve(cli)) do
		local fd = io.open(dir .. "/node_modules/mermaid/dist/config.type.d.ts")
		if fd then
			local text = fd:read("*a")
			fd:close()
			local body = text:match("export interface MermaidConfig {(.-)\n}") or ""
			local types = {}
			for line in body:gmatch("[^\n]+") do
				types[#types + 1] = line:match("^%s+'?([%w%-]+)'?%?: %w+Config;$")
			end
			table.sort(types) -- stable JSON, so the cache key is stable too
			return types
		end
	end
	return {}
end

--- mmdc config (JSON) turning off useMaxWidth for every diagram type, and
--- the file holding it. Computed once; nil if mermaid can't be found.
local mermaid_config = setmetatable({}, {
	__call = function(self)
		if self.json == nil then
			local entries = vim.tbl_map(function(t)
				return vim.json.encode(t) .. ':{"useMaxWidth":false}'
			end, mermaid_diagram_types())
			self.json = #entries > 0 and ("{" .. table.concat(entries, ",") .. "}") or false
			if self.json then
				local dir = Snacks.image.config.cache
				vim.fn.mkdir(dir, "p")
				self.file = ("%s/mermaid-%s.json"):format(dir, vim.fn.sha256(self.json):sub(1, 8))
				if not vim.uv.fs_stat(self.file) then
					local fd = assert(io.open(self.file, "w"))
					fd:write(self.json)
					fd:close()
				end
			end
		end
		return self.json or nil, self.file
	end,
})

---@param opts table placement opts
local function uncap(opts)
	opts.max_width, opts.max_height = nil, nil
end

---@type table<number, snacks.image.inline>
local instances = {}

---@param img snacks.image.Placement
---@param live boolean
local function set_live(img, live)
	if (img._live or false) == live then
		return
	end
	img._live = live or nil
	img.opts.conceal = not live
	if img._flow then
		img.opts.max_height = live and img._flow.max_height or FLOW_ROWS
	end
	img.hidden = false
	img._state = nil -- force a re-render; conceal isn't part of the state diff
	img:update()
end

---@param buf number
---@param range? number[] 1-indexed {row, col, end_row, end_col}
local function cursor_in(buf, range)
	if not range or buf ~= vim.api.nvim_get_current_buf() then
		return false
	end
	local from, to = vim.fn.line("v"), vim.fn.line(".")
	return range[1] <= math.max(from, to) and range[3] >= math.min(from, to)
end

function M.setup()
	local inline = require("snacks.image.inline")
	local placement = require("snacks.image.placement")
	local doc = require("snacks.image.doc")

	-- Terminal detection fallback (see header): a terminal is also detected
	-- when it names itself in $TERM_PROGRAM.
	for _, e in ipairs(Snacks.image.terminal.envs()) do
		if e.terminal then
			e.env = e.env or {}
			e.env.TERM_PROGRAM = e.env.TERM_PROGRAM or e.terminal
		end
	end

	local magick = Snacks.image.config.convert.magick
	magick[INLINE_MATH] = side_trim(magick.math)

	-- snacks wraps content in \[...\] unless it starts with \begin, so hand it
	-- a math environment; then retag the file so the side-only trim applies.
	local latex = doc.transforms.latex
	doc.transforms.latex = function(img, ctx)
		local inner = img.ext == "math.tex" and inline_math(vim.trim(img.content or ""))
		if inner then
			img.content = ("\\begin{math}%s %s\\end{math}"):format(strut(), inner)
		end
		latex(img, ctx)
		if inner then
			img.ext = INLINE_MATH .. ".tex"
		end
	end

	-- Natural-size diagrams: hand mmdc the config file, and fold the config
	-- into the cache name so diagrams cached without it render again.
	local mermaid_args = Snacks.image.config.convert.mermaid
	Snacks.image.config.convert.mermaid = function()
		local args = vim.deepcopy(type(mermaid_args) == "function" and mermaid_args() or mermaid_args)
		local _, file = mermaid_config()
		if file then
			vim.list_extend(args, { "-c", file })
		end
		return args
	end
	local mermaid = doc.transforms.mermaid
	doc.transforms.mermaid = function(img, ctx)
		if mermaid then
			mermaid(img, ctx)
		end
		local json = mermaid_config()
		if img.content and json then
			img.content_id = vim.fn.sha256(img.content .. json):sub(1, 8)
		end
	end

	-- Final size tweaks, once the image's pixel size is known.
	local placement_state = placement.state
	placement.state = function(self)
		local info = self.img.info
		if self._native and info then
			local cells = Snacks.image.util.pixels_to_cells(info.size)
			self.opts.max_width, self.opts.max_height = cells.width, cells.height
		end
		local state = placement_state(self)
		if self._zoom then -- snacks never scales up; the zoom size is final
			state.loc.width, state.loc.height = self.opts.width, self.opts.height
		end
		self._pad = nil
		if self._flow and info and state.loc.height == 1 then
			local t = Snacks.image.terminal.size()
			local w = math.ceil(info.size.width / info.size.height * t.cell_height / t.cell_width)
			local cell = not self._live and table_cell_width(self)
			if cell then
				w = math.min(w, cell)
			end
			state.loc.width = math.max(1, math.min(state.loc.width, w))
			if cell then
				self._pad = cell - state.loc.width
			end
		end
		return state
	end

	-- Editing a source (typing in a link/$math$) changes its src, so snacks
	-- creates a fresh placement on every keystroke. Start it live if the
	-- cursor is in it, otherwise it overlays the text being typed.
	-- Small images (inline $math$) render as inline virtual text anchored at
	-- the start of their source. While live, anchor it after the source so
	-- the preview reads `$x^2$ x²` instead of `x² $x^2$`.
	local placement_render = placement._render
	placement._render = function(self, extmarks)
		for _, e in ipairs(extmarks) do
			if e.virt_text_pos == "inline" and e.end_row then
				if self._live then
					e.row, e.col = e.end_row, e.end_col
					e.end_row, e.end_col = nil, nil
					e.virt_text = vim.list_extend({ { " " } }, e.virt_text or {}) -- gap after source
				elseif self._pad and self._pad > 0 then
					-- table cell: fill the rest of the source's width
					e.virt_text = vim.list_extend(e.virt_text or {}, { { (" "):rep(self._pad) } })
				end
			end
		end
		return placement_render(self, extmarks)
	end

	local placement_new = placement.new
	placement.new = function(buf, src, opts)
		if opts and opts.zoom then -- M.zoom(): sized there, never live
			local img = placement_new(buf, src, opts)
			img._zoom = true
			return img
		end
		local live = opts
			and opts.inline
			and opts.conceal
			and not vim.g.markdown_live_off
			and cursor_in(buf, opts.range)
		if live then
			opts.conceal = false
		end
		local flow, native
		if opts and opts.inline and (opts.type == "chart" or opts.type == "math") then
			uncap(opts)
			native = opts.type == "chart"
			local tagged = src:find("%." .. INLINE_MATH .. "%.tex$") ~= nil
			if opts.type == "math" and (tagged or in_text_flow(buf, opts.range)) then
				flow = { max_height = opts.max_height }
				if not live then
					opts.max_height = FLOW_ROWS
				end
			end
		end
		local img = placement_new(buf, src, opts)
		img._live = live or nil
		img._flow = flow
		img._native = native
		return img
	end

	local inline_new = inline.new
	inline.new = function(buf)
		local self = inline_new(buf)
		instances[buf] = self
		-- upstream only re-evaluates on CursorMoved/ModeChanged; keep the
		-- preview following the cursor while typing too.
		vim.api.nvim_create_autocmd({ "CursorMovedI", "TextChangedI" }, {
			group = vim.api.nvim_create_augroup("snacks.image.live." .. buf, { clear = true }),
			buffer = buf,
			callback = function()
				if buf == vim.api.nvim_get_current_buf() then
					vim.schedule(function()
						self:conceal()
					end)
				end
			end,
		})
		vim.api.nvim_create_autocmd("BufWipeout", {
			buffer = buf,
			once = true,
			callback = function()
				instances[buf] = nil
			end,
		})
		return self
	end

	local inline_update = inline.update
	inline.update = function(self)
		if vim.g.markdown_images_off then
			for _, img in pairs(self.imgs) do
				img:close()
			end
			self.imgs, self.idx = {}, {}
			return
		end
		return inline_update(self)
	end

	local inline_conceal = inline.conceal
	inline.conceal = function(self)
		if vim.g.markdown_live_off then
			for _, img in pairs(self.imgs) do
				set_live(img, false)
			end
			return inline_conceal(self)
		end

		-- Match on the source range, not on extmarks (upstream uses
		-- self:get): a live image's extmarks sit only on the source's last
		-- line, so the cursor on its first line would flip it back.
		local mode = vim.fn.mode():sub(1, 1):lower()
		local reveal = not vim.wo.concealcursor:find(mode)
		for _, img in pairs(self.imgs) do
			img:show()
			if img._live or img.opts.conceal then
				local r = img.opts.range or { img.opts.pos[1], 0, img.opts.pos[1], 0 }
				set_live(img, reveal and cursor_in(self.buf, r))
			end
		end
	end
end

--- Open the image under the cursor (image link, $math$, ```mermaid) in a new
--- tab. Small images grow to fill the window; big ones show 1:1 (narrowed to
--- the window width) over real buffer lines, so they scroll like text. `q`
--- closes it.
function M.zoom()
	Snacks.image.doc.at_cursor(function(src)
		if not src then
			return vim.notify("No image under cursor", vim.log.levels.WARN)
		end
		local image = Snacks.image.image.new(src)
		if not (image:ready() and image.info) then
			return vim.notify("Image is still rendering", vim.log.levels.INFO)
		end

		vim.cmd.tabnew()
		local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
		Snacks.util.wo(win, Snacks.image.config.wo or {})
		local wininfo = vim.fn.getwininfo(win)[1]
		local avail_w, avail_h = wininfo.width - wininfo.textoff, wininfo.height

		local cells = Snacks.image.util.pixels_to_cells(image.info.size)
		local scale = math.min(avail_w / cells.width, math.max(1, avail_h / cells.height))
		local w = math.max(1, math.floor(cells.width * scale))
		local h = math.max(1, math.floor(cells.height * scale + 0.5))

		vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(("\n"):rep(h - 1), "\n"))
		Snacks.util.bo(buf, {
			buftype = "nofile",
			bufhidden = "wipe",
			modifiable = false,
			swapfile = false,
		})
		Snacks.image.placement.new(buf, src, {
			zoom = true,
			inline = true, -- one image row drawn over each buffer line...
			conceal = true, -- ...which snacks only does when concealing (nothing to hide here)
			pos = { 1, 0 },
			range = { 1, 0, h, 0 },
			width = w,
			height = h,
			max_width = w,
			max_height = h,
		})
		vim.keymap.set("n", "q", "<cmd>tabclose<cr>", { buffer = buf, desc = "Image: close zoom" })
	end)
end

--- Re-run inline rendering for every visible buffer with images attached.
function M.refresh()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		local buf = vim.api.nvim_win_get_buf(win)
		if vim.b[buf].snacks_image_attached then
			vim.api.nvim_exec_autocmds("BufWinEnter", { buffer = buf })
			local self = instances[buf]
			if self and buf == vim.api.nvim_get_current_buf() then
				vim.schedule(function()
					self:conceal()
				end)
			end
		end
	end
end

return M
