return function()
	local snacks = require("snacks")
	snacks.setup({
		bigfile = { enabled = true },
		dashboard = { enabled = false },
		explorer = {
			enabled = true,
			-- false: netrw still handles :Ex/:Hex/:Vex and scp:// URLs.
			-- Setting true routes `nvim <dir>` and directory buffers to snacks,
			-- but it hooks BufEnter in a way that has historically been fragile.
			replace_netrw = false,
			trash = true, -- delete via system trash, not unlink
		},
		picker = {
			enabled = true,
			-- <A-c> in any picker adds the picked files to Claude's context.
			actions = {
				claude_add = function(picker)
					require("plugins.configs.tools.claudecode.picker").add(picker)
				end,
			},
			win = {
				input = {
					keys = { ["<A-c>"] = { "claude_add", mode = { "n", "i" }, desc = "Claude: add to context" } },
				},
				list = { keys = { ["<A-c>"] = { "claude_add", desc = "Claude: add to context" } } },
			},
			sources = {
				explorer = {
					hidden = true, -- show dotfiles by default
					ignored = false, -- but respect .gitignore
					auto_close = false,
					layout = { preset = "sidebar", preview = false },
					win = {
						list = {
							keys = {
								["<C-h>"] = "toggle_hidden",
								["<C-i>"] = "toggle_ignored",
							},
						},
					},
				},
			},
		},
		-- Inline images + LaTeX math in markdown via the kitty graphics protocol
		-- (Ghostty). Replaces image.nvim; don't run both, they fight over the
		-- same terminal escape sequences. Math needs `tectonic` or `pdflatex`.
		image = {
			enabled = true,
			doc = {
				inline = true,
				-- Caps for images (photos, screenshots). Math and diagrams
				-- ignore them and fit the window instead (snacks_image.lua).
				max_width = 80,
				max_height = 20,
				-- Hide the source (![alt](src), $math$, ```mermaid blocks) once
				-- the image is drawn; it reappears while typing inside it (insert mode).
				conceal = function(_, type)
					return type == "math" or type == "image" or type == "chart"
				end,
			},
			-- Render math at the text's size, not snacks' default \Large, so
			-- $x$ in a sentence needs no shrinking to fit its line.
			math = { latex = { font_size = "normalsize" } },
			convert = {
				-- Surface converter failures (missing mmdc/tectonic, bad LaTeX)
				-- instead of silently drawing nothing.
				notify = true,
				magick = {
					-- `-background none` before reading keeps SVG transparency
					-- (otherwise ImageMagick rasterizes onto white).
					vector = { "-background", "none", "-density", 192, "{src}[{page}]" },
				},
			},
		},
		indent = { enabled = false },
		input = { enabled = true },
		notifier = { enabled = true },
		quickfile = { enabled = true },
		scroll = { enabled = false },
		statuscolumn = { enabled = false },
		words = { enabled = true },
	})
	require("plugins.configs.ui.snacks_image").setup() -- toggle + live preview hooks
	local kb = require("utils.keybinds")
	-- Pickers (<C-t> prefix). Telescope was removed; snacks.picker covers these.
	kb.map("n", "<C-t>f", function()
		snacks.picker.files()
	end, { desc = "Snacks: find files" })
	kb.map("n", "<C-t>g", function()
		snacks.picker.grep_buffers()
	end, { desc = "Snacks: grep buffer" })
	kb.map("n", "<C-t>G", function()
		snacks.picker.grep()
	end, { desc = "Snacks: live grep" })
	kb.map("n", "<C-t>b", function()
		snacks.picker.buffers()
	end, { desc = "Snacks: buffers" })
	kb.map("n", "<C-t>h", function()
		snacks.picker.help()
	end, { desc = "Snacks: help tags" })
	kb.map("n", "<C-t>m", function()
		snacks.picker.man()
	end, { desc = "Snacks: man pages" })
	-- Lookup pickers, tweaked in snacks_pickers.lua: search by key/name or by
	-- description.
	local pickers = require("plugins.configs.ui.snacks_pickers")
	kb.map("n", "<C-t>k", pickers.keymaps, { desc = "Snacks: keymaps" })
	kb.map("n", "<C-t>c", pickers.commands, { desc = "Snacks: commands" })
	-- Explorer. <C-e> prefix mirrors netrw's <C-e>x.
	kb.map("n", "<C-e>e", function()
		snacks.explorer.reveal()
	end, { desc = "Snacks: explorer (reveal current file)" })

	kb.map("n", "<C-e>E", function()
		snacks.explorer({ cwd = vim.uv.cwd() })
	end, { desc = "Snacks: explorer (cwd)" })
	-- Notifier (drop-in for nvim-notify)
	vim.notify = snacks.notifier.notify
	-- Words (highlight word under cursor)
	kb.map("n", "]]", function()
		snacks.words.jump(1)
	end, { desc = "Snacks: next word ref" })
	kb.map("n", "[[", function()
		snacks.words.jump(-1)
	end, { desc = "Snacks: prev word ref" })
	-- Scratch buffer
	kb.map("n", "<leader>.", function()
		snacks.scratch()
	end, { desc = "Snacks: scratch" })
	kb.map("n", "<leader>S", function()
		snacks.scratch.select()
	end, { desc = "Snacks: select scratch" })
	-- Git blame / lazygit (if you have it installed)
	kb.map("n", "<leader>gb", function()
		snacks.git.blame_line()
	end, { desc = "Snacks: git blame line" })
	kb.map("n", "<leader>lg", function()
		snacks.lazygit()
	end, { desc = "Snacks: lazygit" })
end
