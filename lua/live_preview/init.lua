-- lua/live_preview/init.lua
local util = require("live_preview.util")
local ws = require("live_preview.http.ws")
local ls_server = require("live_preview.server")
local ls_util = require("live_preview.http.util")
local file = require("live_preview.file")
local M = {}

local content_name = "content.md"
local index_name = "index.html"
local refresh_events = { "InsertLeave", "TextChanged", "TextChangedI", "TextChangedP", "BufWritePost" }

M.config = {
	-- bind address; "0.0.0.0" for network access
	host = "127.0.0.1",
	open_browser = true,

	-- Path to a custom CSS file.
	custom_css = "",

	debounce_ms = 100,

	-- "dark" | "light"
	default_theme = "light",

	-- Extra asset roots (symlink targets / directories images may be served from).
	extra_asset_roots = {},

    -- Render raw HTML embedded in markdown.
	allow_raw_html = true,

	-- YAML front matter (jekyell style --- ... --- at the top of the file):
	-- "panel" = strip it from the preview, show in a collapsible panel above
	-- "hide"  = strip it entirely
	-- "raw"   = leave it in the document (renders as markdown)
	yaml_mode = "panel",

	-- Fraction (0–1): 0.5 = middle of viewport, 1.0 = bottom edge
	bottom_padding = 0.5,
}

function M.setup(opts)
	M.config = vim.tbl_deep_extend("force", M.config, opts or {})
	M.config.bottom_padding = math.max(0, math.min(1, M.config.bottom_padding))
end

-- Internal state
M._augroup = nil
M._active_bufnr = nil
M._last_text_by_buf = {}
M._server_instance = nil
M._written_tick = {}
M._refresh_timer = nil
M._refresh_bufnr = nil
M._workspace_dir = nil
M._token = nil          -- live-server auth token (one per server lifetime)
M._follow_augroup = nil
M._change_range = {}    -- {bufnr: {first, last, linecount_changed}}
M._buf_attached = {}    -- {bufnr: true} tracks nvim_buf_attach

---@type {line:integer, col:integer, mode:string, text:string}|nil
M._last_cursor = nil

---------------------------------------------------------------------------
-- Workspace
---------------------------------------------------------------------------

local function ensure_workspace(bufnr)
	local dir = util.workspace_for_buffer(bufnr)
	file.mkdirp(dir)
	return dir
end

---------------------------------------------------------------------------
-- Index HTML
---------------------------------------------------------------------------

local function write_index(dir)
	local dst = vim.fs.joinpath(dir, index_name)
	local src = file.resolve_asset("assets/live_preview/index.html")
	if not src then
		error("Could not locate assets/live_preview/index.html in runtimepath. Make sure the plugin ships it.")
	end
	local content = file.read_text(src)

	local style_css = file.resolve_asset("assets/live_preview/style.css")
	if not style_css then
		error("Could not locate assets/live_preview/style.css")
	end

	content = content:gsub("__BOTTOM_PADDING__", function() return tostring(M.config.bottom_padding) end)
	content = content:gsub("__STYLE_CSS__", function() return file.read_text(style_css) end)
	content = content:gsub("__THEME__", function() return M.config.default_theme end)
	content = content:gsub("__ALLOW_HTML__", function() return M.config.allow_raw_html ~= false and "true" or "false" end)
	content = content:gsub("__YAML_MODE__", function()
		local m = M.config.yaml_mode
		if m ~= "hide" and m ~= "raw" then m = "panel" end
		return m
	end)

	-- Inline custom CSS after the bundled styles so user rules win the cascade.
	if M.config.custom_css and M.config.custom_css ~= "" then
		local css_src = vim.fn.expand(M.config.custom_css)
		local ok, css = pcall(file.read_text, css_src)
		if ok and css then
			content = content:gsub("</head>", function()
				return "<style>\n" .. css .. "\n</style>\n</head>"
			end, 1)
		else
			vim.notify("Live Preview: custom_css not readable: " .. css_src, vim.log.levels.WARN)
		end
	end

	file.write_text(dst, content)
	return dst
end

local function write_js(dir)
    local assets_dir = file.resolve_asset("assets/live_preview/")
    if not assets_dir then
        vim.notify("Live Preview: Could not locate assets directory", vim.log.levels.WARN)
        return
    end

    local ok, err = pcall(function()
        for name, ft in vim.fs.dir(assets_dir) do
            if ft == "file" and name:match("%.js$") then
                local src = file.resolve_asset("assets/live_preview/" .. name)
                local dst = vim.fs.joinpath(dir, name)
                if src then
                    local content = file.read_text(src)
                    file.write_text(dst, content)
                end
            end
        end
    end)

    if not ok then
        vim.notify("Live Preview: Failed to write JavaScript assets: " .. tostring(err), vim.log.levels.ERROR)
    end
end

---------------------------------------------------------------------------
-- Mermaid extraction
---------------------------------------------------------------------------

-- Extracts the mermaid fenced code block covering the cursor using Tree-sitter.
---@param bufnr integer
---@return string|nil
local function extract_under_cursor(bufnr)
    local function get_node_text(node)
        return vim.treesitter.get_node_text(node, bufnr)
    end

	local ok, parser = pcall(vim.treesitter.get_parser, bufnr, "markdown")
	if not ok then
		error("No Tree-sitter parser for markdown")
	end
	local tree = parser:parse()[1]
	local root = tree:root()

	local query = vim.treesitter.query.parse(
		"markdown",
		[[
    (fenced_code_block
      (info_string) @info
      (code_fence_content) @content)
  ]])

	local cursor = vim.api.nvim_win_get_cursor(0)
	local cur_row = cursor[1] - 1

	for _, nodes, _ in query:iter_matches(root, bufnr, 0, -1) do
		-- nodes[1] = info, nodes[2] = content (thanks to query order)
		local info = nodes[1]
		local content = nodes[2]
		local block = info:parent()
		local srow, _, erow, _ = block:range()
		if cur_row >= srow and cur_row <= erow then
			local info_txt = get_node_text(info):lower()
			if info_txt:match("mermaid") then
				return get_node_text(content)
			end
		end
	end
	error("Cursor is not inside a mermaid fenced code block")
end

-- Fallback: simple regex scan for the nearest mermaid block above the cursor
local function fallback_scan(bufnr)
	local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local row = vim.api.nvim_win_get_cursor(0)[1]
	local i = row
	-- search upwards for ```mermaid
	while i >= 1 do
		if lines[i]:match("^%s*```%s*mermaid") then
			break
		end
		i = i - 1
	end
	if i < 1 then
		return nil
	end
	i = i + 1
	local acc = {}
	while i <= #lines and not lines[i]:match("^%s*```%s*$") do
		table.insert(acc, lines[i])
		i = i + 1
	end
	return table.concat(acc, "\n")
end

local function extract_mermaid_under_cursor(bufnr)
	local ok, text = pcall(extract_under_cursor, bufnr)
	if not (ok and text and #text > 0) then
		text = nil
	end

	if text and #text > 0 then
		return text
	end
	local fallback = fallback_scan(bufnr)
	if not fallback or #fallback == 0 then
		error("No ```mermaid fenced code block found under (or above) the cursor")
	end
	return fallback
end

---------------------------------------------------------------------------
-- Content writing (unified: markdown or mermaid)
---------------------------------------------------------------------------

-- Get the content to write based on filetype.
-- Markdown buffers: entire buffer.
-- Mermaid files (.mmd, .mermaid): entire buffer wrapped in mermaid fence.
-- Others: mermaid block under cursor wrapped in fence.
---@param bufnr integer
---@return string
local function get_content(bufnr)
	local text
	local ft = vim.bo[bufnr].filetype
	if ft == "markdown" then
		local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
		text = table.concat(lines, "\n")
	elseif vim.api.nvim_buf_get_name(bufnr):match("%.mmd$")
		or vim.api.nvim_buf_get_name(bufnr):match("%.mermaid$") then
		-- .mmd / .mermaid files: treat entire buffer as mermaid
		local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
		text = "```mermaid\n" .. table.concat(lines, "\n") .. "\n```\n"
	else
		-- Other filetypes: extract mermaid block under cursor, wrap in code fence
		local mermaid_text = extract_mermaid_under_cursor(bufnr)
		text = "```mermaid\n" .. mermaid_text .. "\n```\n"
	end

	return text
end

-- Same as get_content but never errors (returns nil on failure).
---@param bufnr integer
---@return string|nil
local function get_content_safe(bufnr)
	local ok, text = pcall(get_content, bufnr)
	if ok and text and #text > 0 then
		return text
	end
	return nil
end

local function write_content(dir, text, bufnr)
	local path = vim.fs.joinpath(dir, content_name)
	file.write_text(path, text)
	-- Sidecar recording the source file's directory. The server's asset
	-- route resolves relative image paths against it, and re-reads it per
	-- request so buffer switches retarget it.
	if bufnr then
		local name = vim.api.nvim_buf_get_name(bufnr)
		local src_dir = name ~= "" and vim.fs.dirname(name) or nil
		if src_dir and src_dir ~= "" then
			pcall(file.write_text, vim.fs.joinpath(dir, "asset_root"), src_dir)
		end
	end
	return path
end

---------------------------------------------------------------------------
-- Change range tracking (for partial renders in the browser)
---------------------------------------------------------------------------

local function track_changes(bufnr)
    if M._buf_attached[bufnr] then return end
    local ok, result = pcall(function()
        return vim.api.nvim_buf_attach(bufnr, false, {
            on_lines = function(_, _, _, firstline, lastline, new_lastline)
                local line_delta = (new_lastline - firstline) - (lastline - firstline)
                local c = M._change_range[bufnr]
                if not c then
                    M._change_range[bufnr] = {
                        first = firstline,
                        last = new_lastline,
                        linecount_changed = (line_delta ~= 0),
                    }
                else
                    c.first = math.min(c.first, firstline)
                    c.last = math.max(c.last, new_lastline)
                    if line_delta ~= 0 then c.linecount_changed = true end
                end
            end,
            on_detach = function()
                M._buf_attached[bufnr] = false
                M._change_range[bufnr] = nil
            end,
        })
    end)
    if ok and result then
        M._buf_attached[bufnr] = true
    end
end

---------------------------------------------------------------------------
-- Refresh logic
---------------------------------------------------------------------------

local function maybe_refresh(bufnr)
	bufnr = bufnr or vim.api.nvim_get_current_buf()

	-- Read the tick before the text: the content we write is at least this new.
	local tick = vim.api.nvim_buf_get_changedtick(bufnr)
	local text = get_content_safe(bufnr)
	if not text then
		return false
	end

	-- Grab and clear the tracked change range for this reload batch.
	local change_range = M._change_range[bufnr]
	M._change_range[bufnr] = nil

	if M._last_text_by_buf[bufnr] == text then
		-- The edit didn't change what the preview shows. Tell the browser, so a
		-- cursor message held back for this tick is released.
		M._written_tick[bufnr] = tick
		if M._server_instance then
			pcall(ws.broadcast, M._server_instance, { type = "tick", tick = tick })
		end
		return false
	end

	local dir = M._workspace_dir or ensure_workspace(bufnr)
	write_content(dir, text, bufnr)
	M._last_text_by_buf[bufnr] = text
	M._written_tick[bufnr] = tick

	if M._server_instance then
		pcall(ls_server.reload, M._server_instance, content_name, tick, change_range)
	end

	return true
end

local function debounced_refresh(bufnr)
	M._refresh_bufnr = bufnr -- the timer refreshes whichever buffer asked last
	if not M._refresh_timer then
		M._refresh_timer = vim.loop.new_timer()
	end
	if M._refresh_timer:is_active() then return end
	M._refresh_timer:start(M.config.debounce_ms, 0, vim.schedule_wrap(function()
		local b = M._refresh_bufnr
		-- Buffer switched meanwhile: start() already wrote the new buffer.
		if b ~= M._active_bufnr then return end
		pcall(maybe_refresh, b)
	end))
end

---------------------------------------------------------------------------
-- Cursor sync (nvim -> browser)
---------------------------------------------------------------------------

-- Line offset between the nvim buffer and content.md.
-- markdown: 0. .mmd/.mermaid: content.md gets a "```mermaid" line prepended.
-- anything else: content.md holds only an extracted block, so no mapping.
local function content_line_offset(bufnr)
	if vim.bo[bufnr].filetype == "markdown" then return 0 end
	local name = vim.api.nvim_buf_get_name(bufnr)
	if name:match("%.mmd$") or name:match("%.mermaid$") then return 1 end
	return nil
end

---@param bufnr integer
---@param force boolean|nil  send even if nothing changed (e.g. on start / browser hello)
---@param settled boolean|nil set by the deferred retry
local function send_cursor_sync(bufnr, force, settled)
	if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then return end
	if vim.api.nvim_get_current_buf() ~= bufnr then return end

    local tick = vim.api.nvim_buf_get_changedtick(bufnr)
	local offset = content_line_offset(bufnr)
	if not offset then return end

	local pos = vim.api.nvim_win_get_cursor(0)
	local mode = vim.api.nvim_get_mode().mode

	-- Insert completion (modes "ic" / "ix") passes through transient states:
	-- nvim deletes the typed text, then re-inserts the match, and fires
	-- CursorMovedI in between. Re-read the state once the loop has settled.
	if not settled and (mode == "ic" or mode == "ix") then
		vim.schedule(function() send_cursor_sync(bufnr, force, true) end)
		return
	end

	local text = vim.api.nvim_get_current_line()

	local last = M._last_cursor
	if not force and last
		and last.line == pos[1] and last.col == pos[2]
		and last.mode == mode and last.text == text then
		return
	end
	M._last_cursor = { line = pos[1], col = pos[2], mode = mode, text = text }

	if M._server_instance then
		local ok, err = pcall(ws.broadcast, M._server_instance, {
			type = "cursor",
            -- 0-based line in content.md
			line = pos[1] - 1 + offset,
            -- 0-based BYTE column; JS converts to UTF-16
			col = pos[2],
			mode = mode,
            -- current line, so the cursor is right before the debounced reload
			text = text,
            tick = tick,
            -- false while this edit's content hasn't been pushed yet: the
            -- browser holds the cursor until that content has rendered
            fresh = M._written_tick[bufnr] == tick,
			total = vim.api.nvim_buf_line_count(bufnr) + offset,
		})
		if not ok then
			vim.notify("Live Preview: cursor broadcast failed: " .. tostring(err), vim.log.levels.ERROR)
		end
	end
end

---------------------------------------------------------------------------
-- Cursor sync (browser -> nvim)
---------------------------------------------------------------------------

-- Move the cursor in the previewed buffer to a position sent by the browser.
---@param msg table {line: number (0-based, content.md), col: number (0-based BYTE col)}
local function goto_position(msg)
	local bufnr = M._active_bufnr
	if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then return end

	-- Same mapping as nvim -> browser sync (nil = extracted mermaid block, no mapping)
	local offset = content_line_offset(bufnr)
	if not offset then return end

	-- The message comes from the browser, validate before proceeding.
	if type(msg.line) ~= "number" or msg.line ~= msg.line then return end

	-- Only move the cursor if the buffer is visible somewhere.
	local win = vim.fn.bufwinid(bufnr)
	if win == -1 then return end

	local count = vim.api.nvim_buf_line_count(bufnr)
	local lnum = math.max(1, math.min(count, math.floor(msg.line) - offset + 1))
	local text = vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1] or ""

	local col = type(msg.col) == "number" and msg.col == msg.col and math.floor(msg.col) or 0
	col = math.max(0, math.min(math.max(#text - 1, 0), col))

	-- Snap to the start of a multibyte character.
	if col > 0 and vim.str_utf_start then
		local ok, back = pcall(vim.str_utf_start, text, col + 1)
		if ok and type(back) == "number" then col = col + back end
	end

	if not pcall(vim.api.nvim_win_set_cursor, win, { lnum, col }) then return end

	-- Pre-seed the dedupe state used by send_cursor_sync, so the CursorMoved
	-- event this triggers is not echoed back to the browser (which would
	-- scroll the page under the user's mouse).
	M._last_cursor = {
		line = lnum,
		col = col,
		mode = vim.api.nvim_get_mode().mode,
		text = text,
	}

	-- nvim may not be the focused window; make sure the move is drawn.
	pcall(vim.cmd, "redraw")
end

-- Handle messages sent by the browser over the websocket. Runs in a libuv
-- callback.
local function on_browser_message(raw)
	vim.schedule(function()
		local ok, msg = pcall(vim.json.decode, raw)
		if not ok or type(msg) ~= "table" then return end

		if msg.type == "hello" then
			send_cursor_sync(M._active_bufnr, true)
		elseif msg.type == "goto" then
			goto_position(msg)
		end
	end)
end

---------------------------------------------------------------------------
-- Autocmds
---------------------------------------------------------------------------

local function set_autocmds_for_buffer(bufnr)
	if M._augroup then
		pcall(vim.api.nvim_del_augroup_by_id, M._augroup)
	end
	M._augroup = vim.api.nvim_create_augroup("MarkdownPreviewAuto", { clear = true })

    for _, ev in ipairs(refresh_events) do
        vim.api.nvim_create_autocmd(ev, {
            group = M._augroup,
            buffer = bufnr,
            callback = function()
                debounced_refresh(bufnr)
            end,
            desc = "Live Preview auto-refresh (debounced)",
        })
    end

	for _, ev in ipairs({ "CursorMoved", "CursorMovedI", "TextChangedP" }) do
		vim.api.nvim_create_autocmd(ev, {
			group = M._augroup,
			buffer = bufnr,
			callback = function() send_cursor_sync(bufnr) end,
			desc = "Live Preview cursor sync",
		})
	end

	-- Not buffer-local on purpose: ModeChanged's pattern is matched against
    -- "old:new" modes, so buffer-local registration is unreliable. The
    -- callback checks the buffer itself.
	vim.api.nvim_create_autocmd("ModeChanged", {
		group = M._augroup,
		callback = function()
			if vim.api.nvim_get_current_buf() == bufnr then send_cursor_sync(bufnr) end
		end,
		desc = "Live Preview cursor shape sync",
	})

	track_changes(bufnr)
end

local function set_follow_autocmd()
	if M._follow_augroup then
		pcall(vim.api.nvim_del_augroup_by_id, M._follow_augroup)
	end
	M._follow_augroup = vim.api.nvim_create_augroup("MarkdownPreviewFollow", { clear = true })

	vim.api.nvim_create_autocmd("BufEnter", {
		group = M._follow_augroup,
		callback = function(args)
			local bufnr = args.buf
			if bufnr == M._active_bufnr then return end
			if vim.bo[bufnr].buftype ~= "" then return end   -- skip help, terminals, etc.
			if content_line_offset(bufnr) == nil then return end -- only markdown / .mmd / .mermaid
			-- Run after the buffer switch settles; start() reads the current buffer.
			vim.schedule(function()
				if vim.api.nvim_get_current_buf() == bufnr then
					M.start()
				end
			end)
		end,
		desc = "Live Preview: follow the current markdown buffer",
	})
end

---------------------------------------------------------------------------
-- CDN
---------------------------------------------------------------------------

local function cdn_map(p, ...)
    local params = {...}

    if #params == 0 then
        if "github-dark.min.css" == p then
            return "https://cdn.jsdelivr.net/gh/highlightjs/cdn-release@11/build/styles/github-dark.min.css"
        end
        if "github.min.css" == p then
            return "https://cdn.jsdelivr.net/gh/highlightjs/cdn-release@11/build/styles/github.min.css"
        end
        if "katex.min.css" == p then
            return "https://cdn.jsdelivr.net/npm/katex@0.16.28/dist/katex.min.css"
        end
        if "texmath.css" == p then
            return "https://cdn.jsdelivr.net/npm/markdown-it-texmath@1.0.0/css/texmath.css"
        end
        if "markdown-it.min.js" == p then
            return "https://cdn.jsdelivr.net/npm/markdown-it@14/dist/markdown-it.min.js"
        end
        if "morphdom-umd.min.js" == p then
            return "https://cdn.jsdelivr.net/npm/morphdom@2/dist/morphdom-umd.min.js"
        end
        if "highlight.min.js" == p then
            return "https://cdn.jsdelivr.net/gh/highlightjs/cdn-release@11/build/highlight.min.js"
        end
        if "markdown-it-emoji.min.js" == p then
            return "https://cdn.jsdelivr.net/npm/markdown-it-emoji@3.0.0/dist/markdown-it-emoji.min.js"
        end
        if "markdown-it-footnote.min.js" == p then
            return "https://cdn.jsdelivr.net/npm/markdown-it-footnote@4.0.0/dist/markdown-it-footnote.min.js"
        end
        if "markdown-it-task-lists.min.js" == p then
            return "https://cdn.jsdelivr.net/npm/markdown-it-task-lists@2.1.1/dist/markdown-it-task-lists.min.js"
        end
        if "katex.min.js" == p then
            return "https://cdn.jsdelivr.net/npm/katex@0.16.28/dist/katex.min.js"
        end
        if "markdownItAnchor.umd.js" == p then
            return "https://unpkg.com/markdown-it-anchor@9.2.0/dist/markdownItAnchor.umd.js"
        end
        if "texmath.js" == p then
            return "https://cdn.jsdelivr.net/npm/markdown-it-texmath@1.0.0/texmath.js"
        end
        if "markdown-it-github-alerts.mjs" == p then
            return "https://unpkg.com/markdown-it-github-alerts@1.0.1/dist/index.mjs"
        end
        if "mermaid.min.js" == p then
            return "https://cdn.jsdelivr.net/npm/mermaid@12/dist/mermaid.min.js"
        end

    elseif #params == 1 then
        local p1 = params[1]
        if "iconify-json" == p then
            return "https://unpkg.com/@iconify-json/"..p1.."@1/icons.json"
        end
    else
        vim.schedule(function()
		    vim.notify("Live Preview: no cdn mapping: " .. tostring(p), vim.log.levels.ERROR)
        end)
    end
end

---------------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------------

-- When bound to 0.0.0.0 detect the outbound LAN IP via a UDP connect trick
-- (no packets are sent; it just lets the kernel pick the right interface).
local function lan_ip()
	local udp = vim.loop.new_udp()
	if not udp then return "127.0.0.1" end
	local ok = pcall(function() udp:connect("8.8.8.8", 80) end)
	local addr = ok and udp:getsockname()
	pcall(function() udp:close() end)
	return (addr and addr.ip) or "127.0.0.1"
end


-- Build the URL the browser opens to. Embeds the auth token when one exists
-- so the first request includes it (the page then stashes it in
-- sessionStorage for refreshes).
local function browser_url(port)
	local display_host = (M.config.host == "0.0.0.0") and lan_ip() or M.config.host
	local base = ("http://%s:%d/"):format(display_host, port)
    local url = M._token and M._token ~= "" and base .. "?t=" .. M._token or base
	return url
end

function M.start()
	local bufnr = vim.api.nvim_get_current_buf()
	M._active_bufnr = bufnr
	M._last_cursor = nil -- force the first cursor message after (re)start
    local tick = vim.api.nvim_buf_get_changedtick(bufnr)

	local ok_content, text = pcall(get_content, bufnr)
	if not ok_content then
		vim.notify("Live Preview: " .. tostring(text), vim.log.levels.ERROR)
		return
	end

    -- Ensure workspace
	local dir = ensure_workspace(bufnr)
	M._workspace_dir = dir

    local shared_dir = util.shared_workspace()

	-- One token per server lifetime, reused across retargets. Must exist
    -- before writing index.html because it is baked in via __LIVE_TOKEN__.
	if not M._token or M._token == "" then
		M._token = ls_util.random_token(16)
	end

    -- Shared content. It overwrites old ones.
    write_js(shared_dir)
	write_index(shared_dir)

	write_content(dir, text, bufnr)
	M._last_text_by_buf[bufnr] = text
    M._written_tick[bufnr] = tick

	set_autocmds_for_buffer(bufnr)
    set_follow_autocmd()

    local protected = {
        "^/" .. vim.pesc(content_name) .. "$",
        "^/asset_root$",
        "^/$",
        "^/" .. vim.pesc(index_name) .. "$",
    }

	if not M._server_instance then
		local ok, inst = pcall(ls_server.start, {
			host = M.config.host,
            -- Makesure shared_workspace is first because index.html serves
            -- from here. The HTTP sersver supports multiple workspaces but
            -- only resolve / to index.html for the first workspace.
			roots = { shared_dir, dir },
			headers = { ["cache-control"] = "no-cache" },
			-- The browser sends {type="hello"} when its websocket opens; reply
			-- with the current cursor so a fresh/reconnected tab is in sync.
			on_message = on_browser_message,
			token = M._token,
			protected_paths = protected,
            -- Resolve relative image paths against the source file's dir. Read
            -- per request so buffer switches retarget it via the sidecar.
			asset_root = function()
				local ws = M._workspace_dir
				if not ws then return nil end
				local ok_read, data = pcall(file.read_text, vim.fs.joinpath(ws, "asset_root"))
				if not ok_read or not data or data == "" then return nil end
				return (data:gsub("%s+$", ""))
			end,
			extra_asset_roots = M.config.extra_asset_roots,
            cdn_map = cdn_map,
            cdn_root = vim.fs.joinpath(shared_dir, "cdn")
		})
		if not ok then
			vim.notify(
				("Live Preview: failed to start server %s"):format(tostring(inst)),
				vim.log.levels.ERROR
			)
			return
        end

        vim.notify(
            ("Live Preview: runs on %s"):format(browser_url(inst.port)),
            vim.log.levels.INFO
        )

        M._server_instance = inst

		if M.config.open_browser then
			vim.defer_fn(function()
				util.open_in_browser(browser_url(inst.port))
			end, 200)
		end
	else
		-- Server already running in this nvim: retarget to this buffer's workspace
		pcall(ls_server.update_target, M._server_instance, { shared_dir, dir })
		pcall(ls_server.reload, M._server_instance, content_name, tick)

		-- No browser tab connected: reopen.
		if M.config.open_browser and ls_server.connected_client_count(M._server_instance) == 0 then
			vim.defer_fn(function()
				util.open_in_browser(browser_url(M._server_instance.port))
			end, 200)
		end
	end

	-- Push an initial cursor position. The browser may not have its websocket
	-- open yet; the "hello" handshake (see on_browser_message) covers that case.
	vim.defer_fn(function() send_cursor_sync(bufnr, true) end, 500)
end

function M.refresh()
	local bufnr = vim.api.nvim_get_current_buf()
	local changed = maybe_refresh(bufnr)
	if not changed and M.config.notify_on_refresh then
		vim.notify("Live Preview: no changes detected", vim.log.levels.INFO)
	end
end

function M.stop()
	if M._augroup then
		pcall(vim.api.nvim_del_augroup_by_id, M._augroup)
		M._augroup = nil
	end
	if M._server_instance then
		pcall(ls_server.stop, M._server_instance)
		M._server_instance = nil
	end
	if M._follow_augroup then
		pcall(vim.api.nvim_del_augroup_by_id, M._follow_augroup)
		M._follow_augroup = nil
	end
    if M._refresh_timer then
        M._refresh_timer:stop()
        M._refresh_timer:close()
        M._refresh_timer = nil
    end
    M._written_tick = {}
	M._workspace_dir = nil
	M._last_cursor = nil
	M._token = nil
    M._change_range = {}
    M._buf_attached = {}
end

return M
