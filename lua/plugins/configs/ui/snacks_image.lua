-- Extensions to snacks.image inline (document) rendering. snacks has no public
-- API for these, so they wrap methods of the internal `snacks.image.inline`
-- class; if a snacks update breaks toggling or live preview, look here.
--
-- * vim.g.markdown_images_off  -- hide all inline images (<C-R>m, render_markdown.lua)
-- * vim.g.markdown_live_off    -- disable live preview (<C-R>l)
-- * vim.g.markdown_math_scale  -- inline math glyph size vs. text (default below)
--
-- Live preview: upstream hides a concealed image while the cursor is inside
-- its source. Instead, in insert mode, switch that placement to non-concealed
-- so snacks draws it as virtual lines below the source, and restore it when the
-- cursor leaves or insert mode ends. Normal and visual mode keep the rendered
-- image, so moving through a document never changes its layout. Neovim shows
-- concealed text on the cursor line unless 'concealcursor' names the mode, and
-- render-markdown sets it to '' on every render, so M.sync_conceal() (called
-- here and from render-markdown's on.render) adds those modes back while the
-- cursor line holds a rendered image; otherwise image and source both show.
--
-- Sizing:
-- * Inline math ($x$, \(x\)): snacks renders every formula as display math
--   (\[x\]) and trims it to its ink, so `T`, `2\pi` and a fraction come out
--   at unrelated heights and each gets stretched to a full row. Instead,
--   render it as inline math with a strut and trim only the sides: every
--   inline image is then one strut tall, so one row maps to one line and
--   all formulas share one glyph size. The strut is LaTeX's \strut divided
--   by markdown_math_scale: a shorter strut makes the glyphs fill more of
--   the row, but then superscripts, \left( and fractions outgrow it and get
--   shrunk to fit their row, so they come out smaller than plain formulas.
--   The default 1 (LaTeX's own \strut) holds superscripts and \left( at full
--   size; only fractions shrink, slightly.
-- * Inline math takes as many rows as it has strut heights, rounded up: one
--   for most formulas, two for a fraction, so every formula keeps the same
--   glyph size instead of a tall one being squeezed into a row. The strut's
--   pixel height is measured once per LaTeX template/header by rendering a
--   reference formula through the same pipeline (row_unit); until it's known,
--   a formula takes one row. A taller one is drawn by snacks over the line
--   and virtual lines below it, which it only does when nothing follows the
--   formula on its line (see overlays); with text after it, snacks would swap
--   it for an icon and draw it below, so there it stays one row in the text
--   and the hover shows it readably. A one-row formula is exactly as wide as
--   its content at row height: snacks' own width pads short images by a few
--   cells and squeezes long ones. Lifted while live.
-- * A formula with text after it must stay one row (see above), so its
--   display-size commands (\dfrac, \dbinom, \displaystyle) are rendered at
--   text size (TEXT_STYLE): 1.1 rows instead of 1.8, so barely shrunk.
-- * Display math ($$x$$) keeps its natural height even on a line with other
--   text, e.g. `> $$x$$` in a blockquote, where snacks would squeeze it into
--   one row.
-- * Math in a table cell takes exactly as many cells as its source text
--   (image + blank padding, or shrunk to fit), so render-markdown's column
--   widths, measured on the source, stay right.
-- * Math is rendered as wide as it is (snacks' LaTeX template would clip it
--   at \linewidth); a formula wider than the window is shrunk to fit it.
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
-- * Zoom and hover draw their own copy of the image (own_copy), never the
--   document's: snacks tells placements of one image apart only by underline
--   colour, which Neovim doesn't send for text that isn't underlined, so a
--   second placement of the same image is drawn at the first one's size.
--   Math copies also render at hover-rows x the density, so they stay sharp.
-- * Hover: resting the cursor (CursorHold) on an inline formula outside
--   insert mode shows it enlarged in a float below it, each strut
--   vim.g.markdown_math_hover_rows rows tall (default HOVER_ROWS), narrowed to
--   the window. vim.g.markdown_math_hover_off turns it off (<C-R>h).
--
-- Wrapping: a one-row image is a run of placeholder characters, so soft wrap
-- can split it over two screen rows. wrap_pad() reads where the character
-- before the image sits on screen and, if the image wouldn't fit the rest of
-- that row, puts blank cells before it so it starts on the next. Recomputed
-- whenever an image or render-markdown redraws (M.refit). Lines still break
-- early after formulas: Neovim wraps a line with its hidden (concealed) text
-- still taking its width, so a formula's source pushes the text after it;
-- only wrap off avoids that.
--
-- Render speed: snacks runs at most 3 converters at once (MAX_PROCS, a local
-- in snacks.image.convert), and one formula costs ~0.7 s of LaTeX, so a screen
-- of 20 formulas took ~5 s. Two fixes, both through the debug library (if a
-- snacks update renames what they reach for, a warning says so and snacks'
-- own behaviour stays):
-- * raise_job_limit(): MAX_PROCS = vim.g.markdown_render_jobs (default: the
--   CPU count).
-- * batch_latex(): LaTeX's start-up is most of that 0.7 s, so formulas whose
--   conversion starts in the same tick (one screenful) are typeset in one
--   run, a page each (standalone's `multi`), and split with pdfseparate into
--   the PDFs snacks' tex step would have made; snacks then skips that step
--   and only rasterizes. If the run doesn't give one page per formula (e.g.
--   a LaTeX error swallowed a page), each formula is converted on its own,
--   as before, so errors are reported as before.
--
-- Terminal detection: snacks recognises some terminals (Ghostty) only by their
-- answer to a version query, with a 1 s timeout. A cold start (double-clicked
-- file -> `ghostty -e nvim`) can answer too late, which turns images off for
-- the session. setup() also accepts the terminal's own $TERM_PROGRAM.

local M = {}

-- Rows of an inline formula that fits the strut (and of any inline formula
-- in a table cell, or before its row unit is measured).
local FLOW_ROWS = 1

-- Formula rendered to measure the strut's pixel height (see row_unit). Any
-- formula that fits inside the strut gives the same height.
local UNIT_FORMULA = "x"

-- Default for vim.g.markdown_math_hover_rows: rows per strut in the hover.
local HOVER_ROWS = 3

-- Pixels ImageMagick's rasterizing may add to a formula that fits the strut
-- (the same strut comes out 39 or 40 px); not a reason for another row.
local RASTER_SLACK = 1

-- Default for vim.g.markdown_math_scale (see Sizing). Above 1, superscripts
-- and \left( outgrow the strut and come out smaller than other formulas.
local MATH_SCALE = 1

-- Tag suffix of the enlarged copies M.zoom and the hover draw (see own_copy).
local ZOOM = "zoom"

-- LaTeX's \strut: height and depth as fractions of \baselineskip.
local STRUT_HEIGHT, STRUT_DEPTH = 0.7, 0.3

-- File-type tag for inline math sources (`<hash>-content.<tag>.tex`). snacks
-- picks the ImageMagick args by this tag (convert.magick[tag]).
local INLINE_MATH = "mathline"

-- Display-size commands made text-size in a formula that must stay one row
-- (text follows it): a \dfrac is ~1.8 rows and would be squeezed to ~55%.
-- Local to the formula: \begin{math} is a group.
local TEXT_STYLE = "\\let\\dfrac\\tfrac\\let\\dbinom\\tbinom\\let\\displaystyle\\textstyle "

-- 'concealcursor' modes in which a rendered image keeps its source hidden on
-- the cursor line: every mode but insert (see Live preview).
local KEEP_RENDERED = "nvc"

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

--- Whether anything but blanks follows a single-line source on its line.
---@param buf number
---@param range? number[] 1-indexed {row, col, end_row, end_col}
local function text_follows(buf, range)
	if not range or range[1] ~= range[3] then
		return false
	end
	local line = vim.api.nvim_buf_get_lines(buf, range[1] - 1, range[1], false)[1] or ""
	return line:sub(range[4] + 1):find("%S") ~= nil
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

--- The cell box snacks fits a placement into: its windows' size.
---@param img snacks.image.Placement
local function window_cells(img)
	local width, height = vim.o.columns, vim.o.lines
	for _, win in ipairs(img:wins()) do
		width = math.min(width, vim.api.nvim_win_get_width(win))
		height = math.min(height, vim.api.nvim_win_get_height(win))
	end
	return { width = width, height = height }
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

--- Strut pixel heights by reference source: a number once measured, false
--- while converting; plus the placements waiting for each.
---@type table<string, number|false>
local units = {}
---@type table<string, table<snacks.image.Placement, true>>
local unit_waiting = {}

--- Reference source measuring the strut for a rendered inline-math file: the
--- same document with UNIT_FORMULA in place of the formula, written next to
--- it in the cache. nil if the file isn't one of ours.
---@param src string `.mathline.tex` file
---@return string?
local function unit_source(src)
	local fd = io.open(src)
	if not fd then
		return nil
	end
	local text = fd:read("*a")
	fd:close()
	local open, close = "\\begin{math}", "\\end{math}"
	local ref, n = text:gsub(open .. ".-" .. close, function()
		return ("\\begin{math}%s %s\\end{math}"):format(strut(), UNIT_FORMULA)
	end)
	if n ~= 1 then
		return nil
	end
	local file = ("%s/%s-unit.%s.tex"):format(Snacks.image.config.cache, vim.fn.sha256(ref):sub(1, 8), INLINE_MATH)
	if not vim.uv.fs_stat(file) then
		local out = assert(io.open(file, "w"))
		out:write(ref)
		out:close()
	end
	return file
end

--- Pixel height of one strut (one row) for an inline-math placement, or nil
--- while it is being measured; the placement is updated once it is known.
---@param img snacks.image.Placement
---@return number?
local function row_unit(img)
	local ref = img._flow and img._flow.unit_src
	if not ref then
		return nil
	end
	if units[ref] then
		return units[ref]
	end
	unit_waiting[ref] = unit_waiting[ref] or {}
	unit_waiting[ref][img] = true
	if units[ref] == nil then
		units[ref] = false
		local convert
		convert = Snacks.image.convert.convert({
			src = ref,
			on_done = function()
				vim.schedule(function()
					local info = not convert:error() and convert.meta.info
					units[ref] = info and info.size.height > 0 and info.size.height or nil
					local waiting = unit_waiting[ref] or {}
					unit_waiting[ref] = nil
					if not units[ref] then
						return -- failed: formulas stay one row, measured again next time
					end
					for p in pairs(waiting) do
						if not p.closed then
							p._state = nil
							p:update()
						end
					end
				end)
			end,
		})
		convert:run()
	end
	return nil
end

---@param opts table placement opts
local function uncap(opts)
	opts.max_width, opts.max_height = nil, nil
end

--- Whether snacks draws a multi-row image over its source line instead of
--- replacing it with an icon (same rule as snacks' render_grid can_overlay):
--- nothing after it on the line, and the line not wrapped in any window.
---@param img snacks.image.Placement
local function overlays(img)
	local r = img.opts.range
	if not r or r[1] ~= r[3] then
		return false
	end
	if text_follows(img.buf, r) then
		return false
	elseif img._view then
		return true -- drawn by view_extmarks, which handles wrapped lines
	end
	local line = vim.api.nvim_buf_get_lines(img.buf, r[1] - 1, r[1], false)[1] or ""
	local width = vim.api.nvim_strwidth(line)
	for _, win in ipairs(img:wins()) do
		local info = vim.fn.getwininfo(win)[1]
		if vim.wo[win].wrap and info.width - info.textoff < width then
			return false
		end
	end
	return true
end

--- Rows for a non-live inline formula: its height in struts, rounded up so
--- its glyphs stay strut-sized (see Sizing); and the strut's pixel height.
---@param img snacks.image.Placement
---@return integer rows, number? unit
local function flow_rows(img)
	local info, unit = img.img.info, row_unit(img)
	if not (info and unit) or table_cell_width(img) then
		return FLOW_ROWS, unit
	end
	local rows = math.max(FLOW_ROWS, math.ceil((info.size.height - RASTER_SLACK) / unit))
	if rows > FLOW_ROWS and not overlays(img) then
		return FLOW_ROWS, unit
	end
	return rows, unit
end

--- Rows per strut in the hover, also the density factor of enlarged copies.
local function hover_rows()
	return tonumber(vim.g.markdown_math_hover_rows) or HOVER_ROWS
end

--- ImageMagick args with the density multiplied by hover_rows().
---@param args snacks.image.args
local function enlarged(args)
	return function()
		local ret = vim.deepcopy(type(args) == "function" and args() or args)
		for i, a in ipairs(ret) do
			if a == "-density" and tonumber(ret[i + 1]) then
				ret[i + 1] = tonumber(ret[i + 1]) * hover_rows()
			end
		end
		return ret
	end
end

--- A copy of `src` in the cache, so it becomes a separate image (see header,
--- Zoom and hover). Math sources (`.math.tex`, `.mathline.tex`) get the ZOOM
--- tag, so they render enlarged; they're copied from the PDF snacks already
--- made of them if it's there, which skips LaTeX (~0.7 s of the ~1 s).
--- Falls back to `src` if it can't be copied.
---@param src string
---@return string
local function own_copy(src)
	local name = vim.fs.basename(src)
	local tag = name:match("%.(math%w*)%.tex$")
	local cache = Snacks.image.config.cache
	local from, out = src, nil
	if tag then
		local pdf = Snacks.image.convert.convert({ src = src }):tmpfile("pdf")
		local ext = vim.uv.fs_stat(pdf) and "pdf" or "tex"
		from = ext == "pdf" and pdf or src
		local id = vim.fn.sha256(from .. hover_rows()):sub(1, 8)
		out = ("%s/%s-%s.%s%s.%s"):format(cache, id, ZOOM, tag, ZOOM, ext)
	else
		out = ("%s/%s-%s-%s"):format(cache, vim.fn.sha256(src):sub(1, 8), ZOOM, name)
	end
	if vim.uv.fs_stat(out) then
		return out
	end
	local ok = vim.uv.fs_copyfile(from, out)
	return ok and out or src
end

--- Cells wide an image is at `px_per_row` image pixels per row.
---@param info snacks.image.Info
---@param px_per_row number
local function cells_wide(info, px_per_row)
	local t = Snacks.image.terminal.size()
	return math.ceil(info.size.width / px_per_row * t.cell_height / t.cell_width)
end

---@type table<number, snacks.image.inline>
local instances = {}

--- Blank cells to put before a one-row inline image so that soft wrap doesn't
--- split it across two screen rows (see Wrapping in the header); 0 if it
--- fits. Measured, not modelled: screenpos() of the character before the
--- formula already accounts for 'linebreak', 'breakindent', hidden text and
--- virtual text. A line out of view keeps its last padding.
---@param img snacks.image.Placement
---@param width integer the image's width in cells
local function wrap_pad(img, width)
	local r = img.opts.range
	local win = img:wins()[1]
	if not (r and win and vim.wo[win].wrap) then
		return 0
	end
	local info = vim.fn.getwininfo(win)[1]
	local left, right = info.wincol + info.textoff, info.wincol + info.width - 1
	if width > right - left + 1 then
		return 0 -- wider than a row: it can't avoid wrapping
	end
	local start = left
	if r[2] > 0 then
		local p = vim.fn.screenpos(win, r[1], r[2])
		if p.row == 0 then
			return img._wrap_pad or 0
		end
		start = p.endcol + 1
	end
	if start > right then
		return 0 -- starts the next row anyway
	end
	return start + width - 1 > right and right - start + 1 or 0
end

--- Text-area column of a view placement's placeholder (markdown_view), where
--- its rows below the first start; 0 while it isn't on screen.
---@param img snacks.image.Placement
local function view_column(img)
	local r, win = img.opts.range, img:wins()[1]
	if not (r and win) then
		return 0
	end
	local p = vim.fn.screenpos(win, r[1], r[2] + 1)
	local info = vim.fn.getwininfo(win)[1]
	return p.row > 0 and math.max(0, p.col - info.wincol - info.textoff) or 0
end

--- Extmarks for a placement in a markdown_view buffer: the image's first row
--- drawn over its placeholder (overlay: the placeholder already takes the
--- width, so nothing is hidden), further rows as virtual lines under it. A
--- placement still measuring its width (opts.view_raw) draws nothing.
---@param img snacks.image.Placement
---@param extmarks table[] what snacks would set
local function view_extmarks(img, extmarks)
	if img.opts.view_raw then
		return {}
	end
	local hl = "SnacksImage" .. img.id
	local rows = {}
	local function collect(chunks)
		for _, c in ipairs(chunks or {}) do
			if c[2] == hl then
				rows[#rows + 1] = c[1]
			end
		end
	end
	for _, e in ipairs(extmarks) do
		collect(e.virt_text)
		for _, l in ipairs(e.virt_lines or {}) do
			collect(l)
		end
	end
	local r = img.opts.range
	if not (r and rows[1]) then
		return {}
	end
	local out = {
		{
			row = r[1] - 1,
			col = r[2],
			virt_text = { { rows[1], hl } },
			virt_text_pos = "overlay",
			virt_text_hide = false,
		},
	}
	if #rows > 1 then
		local pad = (" "):rep(img._view_pad or 0)
		local lines = {}
		for i = 2, #rows do
			lines[#lines + 1] = { { pad }, { rows[i], hl } }
		end
		out[2] = { row = r[1] - 1, col = r[2], virt_lines = lines }
	end
	return out
end

--- Placements made by other modules (markdown_view) that hover and refit
--- treat like the buffer's own inline formulas.
---@type table<number, table<snacks.image.Placement, true>>
local tracked = {}

--- Let hover and refit see a placement made outside snacks' inline scan.
---@param img snacks.image.Placement
function M.track(img)
	tracked[img.buf] = tracked[img.buf] or {}
	tracked[img.buf][img] = true
end

---@param img snacks.image.Placement
function M.untrack(img)
	if tracked[img.buf] then
		tracked[img.buf][img] = nil
	end
end

--- Every inline-formula placement of `buf`: snacks' own and tracked ones.
---@param buf number
---@return snacks.image.Placement[]
local function formulas(buf)
	local ret = {}
	for _, img in pairs(instances[buf] and instances[buf].imgs or {}) do
		ret[#ret + 1] = img
	end
	for img in pairs(tracked[buf] or {}) do
		ret[#ret + 1] = img
	end
	return ret
end

--- Whether `src` is an inline formula's rendered source (see Sizing).
---@param src string
function M.is_inline_math(src)
	return src:find("%." .. INLINE_MATH .. "%.tex$") ~= nil
end

--- Re-place the inline formulas after `img` on its line: its width or wrap
--- padding moved them.
---@param img snacks.image.Placement
local function refit_after(img)
	local self = instances[img.buf]
	local r = img.opts.range
	if not (self and r) then
		return
	end
	for _, other in pairs(self.imgs) do
		local o = other.opts.range
		if other ~= img and other._flow and o and o[1] == r[1] and o[2] > r[2] then
			other:update()
		end
	end
end

---@param img snacks.image.Placement
---@param live boolean
local function set_live(img, live)
	if (img._live or false) == live then
		return
	end
	img._live = live or nil
	img.opts.conceal = not live
	if img._flow and live then
		img.opts.max_height = img._flow.max_height -- placement.state sets it otherwise
	end
	img.hidden = false
	img._state = nil -- force a re-render; conceal isn't part of the state diff
	img:update()
end

--- Insert or replace mode: the only modes where sources are shown live.
local function editing()
	return vim.fn.mode():find("^[iR]") ~= nil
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

--- Find the function holding upvalue `name`, searching `fn`'s upvalues
--- (functions and tables of functions) breadth-first.
---@param fn function
---@param name string
---@return function?, integer?
local function find_upvalue(fn, name)
	local queue, seen = { fn }, {}
	while #queue > 0 do
		local f = table.remove(queue, 1)
		if not seen[f] then
			seen[f] = true
			for i = 1, math.huge do
				local n, v = debug.getupvalue(f, i)
				if not n then
					break
				elseif n == name then
					return f, i
				elseif type(v) == "function" then
					queue[#queue + 1] = v
				elseif type(v) == "table" then
					for _, m in pairs(v) do
						if type(m) == "function" then
							queue[#queue + 1] = m
						end
					end
				end
			end
		end
	end
end

---@type snacks.image.Convert[]
local batch = {}

-- Environment wrapping each formula in a batch document: one page each.
local BATCH_ENV = "snacksbatchpage"

--- The tex -> pdf step of a conversion, if it still has to run.
---@param conv snacks.image.Convert
local function pending_tex_step(conv)
	for _, step in ipairs(conv.steps or {}) do
		if step.name == "tex" then
			return not (step.done or vim.uv.fs_stat(step.file)) and step or nil
		end
	end
end

--- Split a LaTeX document into preamble and body; nil if it isn't one.
---@param file string
---@return string?, string?
local function tex_parts(file)
	local fd = io.open(file)
	if not fd then
		return nil
	end
	local text = fd:read("*a")
	fd:close()
	local b = text:find("\\begin{document}", 1, true)
	local e = b and text:match(".*()\\end{document}")
	if not (b and e) then
		return nil
	end
	return text:sub(1, b - 1), text:sub(b + #"\\begin{document}", e - 1)
end

--- Typeset several formula documents sharing a preamble in one LaTeX run and
--- put each page where its conversion's tex step writes; then run them.
---@param run fun(conv: snacks.image.Convert) snacks' Convert:run
---@param preamble string
---@param group {conv: snacks.image.Convert, body: string}[]
local function run_batch(run, preamble, group)
	local function fallback()
		for _, g in ipairs(group) do
			run(g.conv)
		end
	end
	local multi, n = preamble:gsub("(\\documentclass%[)", "%1multi=" .. BATCH_ENV .. ",", 1)
	if n ~= 1 then
		return fallback()
	end
	local pages = {}
	for i, g in ipairs(group) do
		pages[i] = ("\\begin{%s}%s\\end{%s}\n"):format(BATCH_ENV, g.body, BATCH_ENV)
	end
	local doc = ("%s\\newenvironment{%s}{}{}\n\\begin{document}\n%s\\end{document}\n"):format(
		multi,
		BATCH_ENV,
		table.concat(pages)
	)
	local cache = Snacks.image.config.cache
	local base = ("%s/%s-batch"):format(cache, vim.fn.sha256(doc):sub(1, 8))
	local fd = io.open(base .. ".tex", "w")
	if not fd then
		return fallback()
	end
	fd:write(doc)
	fd:close()

	local function cleanup()
		for _, ext in ipairs({ ".tex", ".pdf", ".log" }) do
			os.remove(base .. ext)
		end
	end
	local tex = { "tectonic", "-Z", "continue-on-errors", "--outdir", cache, base .. ".tex" }
	vim.system(tex, { cwd = cache }, function()
		local split = { "pdfseparate", base .. ".pdf", base .. "-%d.pdf" }
		vim.system(split, {}, function()
			vim.schedule(function()
				local ok = vim.uv.fs_stat(base .. "-" .. (#group + 1) .. ".pdf") == nil
				for i = 1, #group do
					ok = ok and vim.uv.fs_stat(("%s-%d.pdf"):format(base, i)) ~= nil
				end
				for i, g in ipairs(group) do
					local page = ("%s-%d.pdf"):format(base, i)
					local step = ok and pending_tex_step(g.conv)
					if step then
						vim.uv.fs_rename(page, step.file)
					else
						os.remove(page)
					end
				end
				os.remove(("%s-%d.pdf"):format(base, #group + 1))
				cleanup()
				fallback() -- with the pages in place, snacks skips its tex step
			end)
		end)
	end)
end

--- Batch the LaTeX runs of formulas converted in the same tick (see header).
local function batch_latex()
	if vim.fn.executable("tectonic") ~= 1 or vim.fn.executable("pdfseparate") ~= 1 then
		return
	end
	local fn, i = find_upvalue(Snacks.image.convert.convert, "Convert")
	local Convert = fn and select(2, debug.getupvalue(fn, i))
	if type(Convert) ~= "table" or type(Convert.run) ~= "function" then
		return vim.notify("snacks_image: converter not found; LaTeX renders one by one", vim.log.levels.WARN)
	end
	local run = Convert.run
	Convert.run = function(self)
		if not pending_tex_step(self) then
			return run(self)
		end
		batch[#batch + 1] = self
		if #batch == 1 then
			vim.schedule(function()
				local convs = batch
				batch = {}
				local groups, order = {}, {}
				for _, conv in ipairs(convs) do
					local preamble, body = tex_parts(conv.src)
					if preamble then
						if not groups[preamble] then
							groups[preamble] = {}
							order[#order + 1] = preamble
						end
						table.insert(groups[preamble], { conv = conv, body = body })
					else
						run(conv)
					end
				end
				for _, preamble in ipairs(order) do
					local group = groups[preamble]
					if #group == 1 then
						run(group[1].conv)
					else
						run_batch(run, preamble, group)
					end
				end
			end)
		end
	end
end

--- Let snacks run as many converters at once as there are CPUs (see header).
local function raise_job_limit()
	local jobs = tonumber(vim.g.markdown_render_jobs) or vim.uv.available_parallelism()
	local fn, i = find_upvalue(Snacks.image.convert.convert, "MAX_PROCS")
	if fn and type(select(2, debug.getupvalue(fn, i))) == "number" then
		debug.setupvalue(fn, i, jobs)
	else
		vim.notify("snacks_image: converter limit not found; images render slower", vim.log.levels.WARN)
	end
end

function M.setup()
	local inline = require("snacks.image.inline")
	raise_job_limit()
	batch_latex()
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
	magick[INLINE_MATH .. ZOOM] = side_trim(enlarged(magick.math))
	magick["math" .. ZOOM] = enlarged(magick.math)

	-- snacks wraps content in \[...\] unless it starts with \begin, so hand it
	-- a math environment; then retag the file so the side-only trim applies.
	local latex = doc.transforms.latex
	doc.transforms.latex = function(img, ctx)
		local inner = img.ext == "math.tex" and inline_math(vim.trim(img.content or ""))
		if inner then
			local compact = text_follows(ctx.buf, img.range) and TEXT_STYLE or ""
			img.content = ("\\begin{math}%s%s %s\\end{math}"):format(compact, strut(), inner)
		end
		latex(img, ctx)
		-- snacks' template uses standalone's `varwidth`, which caps the page at
		-- \linewidth: a longer formula is clipped (display) or wrapped onto a
		-- second line (inline). Let it be as wide as its content.
		img.content = img.content and img.content:gsub("(%f[%w]varwidth)([,%]])", "%1=\\maxdimen%2")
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
		local rows, unit = FLOW_ROWS, nil
		if self._flow and not self._live then
			rows, unit = flow_rows(self)
			self.opts.max_height = rows
		end
		if self._native and info then
			local cells = Snacks.image.util.pixels_to_cells(info.size)
			self.opts.max_width, self.opts.max_height = cells.width, cells.height
		end
		local state = placement_state(self)
		if self._zoom then -- snacks never scales up; the zoom size is final
			state.loc.width, state.loc.height = self.opts.width, self.opts.height
		end
		if self._display and info then
			-- snacks squeezes images of <= 2 rows into one when anything
			-- precedes them on the line, a blockquote's `>` included
			local size = Snacks.image.util.fit(self.img.file, window_cells(self), { info = info })
			if size.height > state.loc.height then
				state.loc.width, state.loc.height = size.width, size.height
			end
		end
		self._rows = state.loc.height
		self._pad = nil
		if self._flow and info and unit and rows > FLOW_ROWS then
			-- snacks gives small images their natural size; box it in whole
			-- rows at the strut's scale (the image sits centred in the box)
			state.loc.height = rows
			state.loc.width = math.max(1, math.min(window_cells(self).width, cells_wide(info, unit)))
			self._rows = rows
		elseif self._flow and info and state.loc.height == 1 then
			local w = cells_wide(info, info.size.height)
			-- (a view's placeholder already is the image's width)
			local cell = not self._live and not self._view and table_cell_width(self)
			if cell then
				w = math.min(w, cell)
			end
			-- not snacks' width: it rounds the natural height up to 2 rows and
			-- then halves the width, squeezing a long formula to ~60%
			state.loc.width = math.max(1, math.min(window_cells(self).width, w))
			if cell then
				self._pad = cell - state.loc.width
			end
		end
		if self._view and info then
			-- markdown_view: placeholder width, and where rows 2.. go
			state.view_pad = self._rows > 1 and view_column(self) or nil
			self._view_pad = state.view_pad
			if self.opts.on_width then
				self.opts.on_width(state.loc.width)
			end
		end
		if self._flow and not self._live and not self._view and state.loc.height == 1 then
			local pad = wrap_pad(self, state.loc.width)
			-- part of the state, so snacks redraws exactly when it changes
			state.wrap_pad, self._wrap_pad = pad, pad
			local prev = self._state
			if prev and (prev.wrap_pad ~= pad or prev.loc.width ~= state.loc.width) then
				vim.schedule(function()
					refit_after(self) -- images further along move with this one
				end)
			end
		else
			self._wrap_pad = nil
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
		if self._view then
			return placement_render(self, view_extmarks(self, extmarks))
		end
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
				if not self._live and self._wrap_pad and self._wrap_pad > 0 then
					-- doesn't fit the rest of its screen row: start on the next
					e.virt_text = vim.list_extend({ { (" "):rep(self._wrap_pad) } }, e.virt_text or {})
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
			and editing()
			and cursor_in(buf, opts.range)
		if live then
			opts.conceal = false
		end
		local flow, native, display
		if opts and opts.inline and (opts.type == "chart" or opts.type == "math") then
			uncap(opts)
			native = opts.type == "chart"
			-- $x$ / \(x\) sits in the text; $$x$$ is display math wherever it is
			local tagged = src:find("%." .. INLINE_MATH .. "%.tex$") ~= nil
			display = opts.type == "math" and not tagged
			if opts.type == "math" and tagged then
				flow = { max_height = opts.max_height, unit_src = unit_source(src) }
				if not live then
					opts.max_height = FLOW_ROWS
				end
			end
		end
		local img = placement_new(buf, src, opts)
		img._live = live or nil
		img._flow = flow
		img._native = native
		img._display = display
		img._view = opts and opts.view or nil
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
		local hover_group = vim.api.nvim_create_augroup("snacks.image.hover." .. buf, { clear = true })
		vim.api.nvim_create_autocmd("CursorHold", {
			group = hover_group,
			buffer = buf,
			callback = function()
				M.hover()
			end,
		})
		vim.api.nvim_create_autocmd("CursorMoved", {
			group = hover_group,
			buffer = buf,
			callback = function()
				M.hover_prepare()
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
			M.sync_conceal(vim.api.nvim_get_current_win())
			return inline_conceal(self)
		end

		-- Match on the source range, not on extmarks (upstream uses
		-- self:get): a live image's extmarks sit only on the source's last
		-- line, so the cursor on its first line would flip it back.
		local reveal = editing()
		for _, img in pairs(self.imgs) do
			img:show()
			if img._live or img.opts.conceal then
				local r = img.opts.range or { img.opts.pos[1], 0, img.opts.pos[1], 0 }
				set_live(img, reveal and cursor_in(self.buf, r))
			end
		end
		M.sync_conceal(vim.api.nvim_get_current_win())
	end
end

--- Re-check every inline formula's wrap padding in `win`'s buffer (see
--- Wrapping); called after render-markdown redraws, which moves text.
---@param win number
function M.refit(win)
	if not vim.api.nvim_win_is_valid(win) then
		return
	end
	for _, img in ipairs(formulas(vim.api.nvim_win_get_buf(win))) do
		if img._flow and not img._live then
			img:update()
		end
	end
end

--- Keep the cursor line's rendered images over their source outside insert
--- mode (see Live preview): add KEEP_RENDERED to the window's 'concealcursor'
--- while the cursor line holds a concealed image, and take back only what was
--- added once it doesn't. Safe to call any time, for any window.
---@param win number
function M.sync_conceal(win)
	if not vim.api.nvim_win_is_valid(win) then
		return
	end
	local buf = vim.api.nvim_win_get_buf(win)
	local cc = vim.wo[win].concealcursor
	-- strip our letters only if nobody has reset the option since we set it
	local mine = vim.w[win].snacks_image_cc
	local base = cc
	if mine and mine.value == cc then
		base = (cc:gsub("[" .. vim.pesc(mine.added) .. "]", ""))
	end

	local need = false
	local self = instances[buf]
	if self and not vim.g.markdown_images_off and not editing() then
		local row = vim.api.nvim_win_get_cursor(win)[1]
		for _, img in pairs(self.imgs) do
			local r = img.opts.range or { img.opts.pos[1], 0, img.opts.pos[1], 0 }
			if img.opts.conceal and not img._live and r[1] <= row and r[3] >= row then
				need = true
				break
			end
		end
	end

	local added = ""
	if need then
		for c in KEEP_RENDERED:gmatch(".") do
			added = added .. (base:find(c, 1, true) and "" or c)
		end
	end
	local value = base .. added
	if value ~= cc then
		vim.wo[win].concealcursor = value
	end
	vim.w[win].snacks_image_cc = added ~= "" and { value = value, added = added } or nil
end

--- Fill a scratch buffer with `h` lines and draw `src` over them at exactly
--- w x h cells (M.zoom, hover).
---@param buf number
---@param src string
---@param w integer
---@param h integer
---@return snacks.image.Placement
local function draw(buf, src, w, h)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(("\n"):rep(h - 1), "\n"))
	Snacks.util.bo(buf, {
		buftype = "nofile",
		bufhidden = "wipe",
		modifiable = false,
		swapfile = false,
	})
	return Snacks.image.placement.new(buf, src, {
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
end

---@type {win: number, source: snacks.image.Placement, img: snacks.image.Placement}?
local hover

local function hover_close()
	if hover then
		local h = hover
		hover = nil
		h.img:close()
		if vim.api.nvim_win_is_valid(h.win) then
			vim.api.nvim_win_close(h.win, true)
		end
	end
end

--- The rendered inline formula under the cursor, if any.
---@return snacks.image.Placement?
local function formula_at_cursor()
	if editing() then
		return nil
	end
	local row, col = unpack(vim.api.nvim_win_get_cursor(0))
	for _, img in ipairs(formulas(vim.api.nvim_get_current_buf())) do
		local r = img.opts.range
		if img._flow and not img._live and r and r[1] == row and r[3] == row and col >= r[2] and col < r[4] then
			return img
		end
	end
end

--- Start rendering the hover image of the formula under the cursor, so it's
--- ready (or nearly) by the time CursorHold shows it.
function M.hover_prepare()
	local source = not vim.g.markdown_math_hover_off and formula_at_cursor()
	if source and source.img:ready() then
		Snacks.image.image.new(own_copy(source.img.src))
	end
end

--- Show the inline formula under the cursor enlarged in a float below it
--- (see Hover), or close the float once the cursor has left its formula.
function M.hover()
	local source = not vim.g.markdown_math_hover_off and formula_at_cursor()
	if hover and hover.source == source and vim.api.nvim_win_is_valid(hover.win) then
		return
	end
	hover_close()
	local info = source and source.img.info
	if not (source and info and source.img:ready()) then
		return
	end

	-- size: hover_rows rows per strut, narrowed to the window
	local per_strut = hover_rows()
	local _, unit = flow_rows(source)
	local px_per_row = (unit or info.size.height) / per_strut
	local wininfo = vim.fn.getwininfo(vim.api.nvim_get_current_win())[1]
	local avail = wininfo.width - wininfo.textoff
	local w = cells_wide(info, px_per_row)
	local h = math.ceil(info.size.height / px_per_row)
	if w > avail then
		h = math.max(1, math.ceil(h * avail / w))
		w = avail
	end

	local buf = vim.api.nvim_create_buf(false, true)
	local img = draw(buf, own_copy(source.img.src), w, h)
	local r = source.opts.range
	local win = vim.api.nvim_open_win(buf, false, {
		relative = "win",
		bufpos = { r[1] - 1, r[2] },
		row = source._rows or FLOW_ROWS,
		col = 0,
		width = w,
		height = h,
		style = "minimal",
		focusable = false,
		noautocmd = true,
	})
	Snacks.util.wo(win, Snacks.image.config.wo or {})
	hover = { win = win, source = source, img = img }

	vim.api.nvim_create_autocmd({ "CursorMoved", "ModeChanged", "BufLeave", "WinScrolled", "WinResized" }, {
		group = vim.api.nvim_create_augroup("snacks.image.hover", { clear = true }),
		callback = function(ev)
			if not hover then
				return true
			end
			if ev.event == "BufLeave" or ev.event == "WinResized" or formula_at_cursor() ~= hover.source then
				hover_close()
				return true
			end
		end,
	})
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

		draw(buf, own_copy(src), w, h)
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
