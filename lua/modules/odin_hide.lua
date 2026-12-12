-- Requires Neovim >= 0.11 (uses extmark `conceal_lines`).
--
-- Hides every row of calls to chosen procedures in Odin buffers, including
-- calls that span several rows. Hidden rows are truly invisible (no fold
-- marker) and the cursor skips over them.
--
-- Usage in init.lua:   require("odin_hide").setup()
--
-- Layers, applied in this order for each active group:
--   1. setup() options            (global defaults)
--   2. .odin-hide.lua             (project-wide, found by walking up from the file)
--        return { logs = { "log.warn" }, other = { "+extra", "-profile_scope" } }
--   3. comment lines in the file  (per-file)
--        // odin-hide logs: log.debug, fmt.eprintln
--        // odin-hide: foo, bar          (no group: added to every active group)
--   The project file may also DEFINE new groups, optionally with a key:
--        return { prints = { key = "<leader>hp", procs = { "fmt.printfln" } },
--                 emits  = { "emit_event", "emit_mode" } }   -- no key: use :OdinHide emits
--   (keys are bound when the odin buffer is opened; list changes apply live)
--   Rule for layers 2 and 3: a list with plain names REPLACES that group;
--   if you mention a group, its defaults are gone. A group you don't mention is
--   untouched. Use "+name" / "-name" to add/remove without replacing.
--   Comments only take effect while their group is toggled on.
--
-- Keys (buffer-local, odin only):
--   <leader>hl  toggle group "logs"
--   <leader>ho  toggle group "other"
--   <leader>hc  edit EVERYTHING currently hidden (prefilled; comma / colon / space
--               separated). Add names or erase them; applies to all odin buffers.

local M = {}
local api = vim.api
local NS = api.nvim_create_namespace("odin_hide")

local cfg = {
	groups = {
		logs = {
			key = "<leader>hl",
			procs = {
				"log.debug",
				"log.info",
				"log.warn",
				"log.error",
				"log.debugf",
				"log.infof",
				"log.warnf",
				"log.errorf",
				"fmt.println",
				"fmt.printf",
				"fmt.eprintln",
				"fmt.eprintf",
			},
		},
		other = {
			key = "<leader>ho",
			procs = { "profile_scope" }, -- put your own here
		},
	},
	custom_key = "<leader>hc",
	project_file = ".odin-hide.lua",
	-- Also hide `name :: proc(...) { ... }` definitions of the listed names.
	hide_definitions = false,
}

local active = {} -- group name -> true while hidden
local custom = {} -- list of names from <leader>hc
local hidden_rows = {} -- bufnr -> { [row0] = true }
local last_row = {} -- bufnr -> previous cursor row (for skip direction)
local project_cache = {} -- path -> { stamp, data }

---------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------

local function split_names(s)
	local t = {}
	for n in s:gmatch("[^,:;%s]+") do
		n = n:gsub("%(.*$", "") -- tolerate "log.info()"
		if n ~= "" and n ~= "+" and n ~= "-" then
			t[#t + 1] = n
		end
	end
	return t
end

-- Plain names add, "+name" adds, "-name" removes. Mutates and returns `set`.
local function mods(set, list)
	for _, n in ipairs(list or {}) do
		local c = n:sub(1, 1)
		if c == "-" then
			set[n:sub(2)] = nil
		elseif c == "+" then
			set[n:sub(2)] = true
		else
			set[n] = true
		end
	end
	return set
end

-- Like mods(), but if the list contains any plain name it REPLACES `set`.
-- A list made only of +/- entries modifies `set` instead.
local function layer(set, list)
	for _, n in ipairs(list or {}) do
		local c = n:sub(1, 1)
		if c ~= "+" and c ~= "-" then
			set = {}
			break
		end
	end
	return mods(set, list)
end

-- Blank out comments, strings and char literals (keeps offsets and newlines).
local function mask(text)
	local out, pos, n = {}, 1, #text
	local function blank(s)
		return (s:gsub("[^\n]", " "))
	end
	while pos <= n do
		local s = text:find("[/\"'`]", pos)
		if not s then
			out[#out + 1] = text:sub(pos)
			break
		end
		out[#out + 1] = text:sub(pos, s - 1)
		local c, e = text:sub(s, s), nil
		if c == "/" then
			local d = text:sub(s + 1, s + 1)
			if d == "/" then
				e = (text:find("\n", s, true) or (n + 1)) - 1
			elseif d == "*" then -- Odin block comments nest
				local depth, p = 1, s + 2
				e = n
				while true do
					local cl = text:find("*/", p, true)
					if not cl then
						break
					end
					local o = text:find("/*", p, true)
					if o and o < cl then
						depth, p = depth + 1, o + 2
					else
						depth, p = depth - 1, cl + 2
						if depth == 0 then
							e = cl + 1
							break
						end
					end
				end
			end
		elseif c == "`" then
			e = text:find("`", s + 1, true) or n
		else -- " or '
			local p = s + 1
			e = n
			while true do
				local q = text:find("[\\\n" .. c .. "]", p)
				if not q then
					break
				end
				local ch = text:sub(q, q)
				if ch == "\\" then
					p = q + 2
				elseif ch == "\n" then
					e = q - 1
					break
				else
					e = q
					break
				end
			end
		end
		if e then
			out[#out + 1] = blank(text:sub(s, e))
			pos = e + 1
		else
			out[#out + 1] = c
			pos = s + 1
		end
	end
	return table.concat(out)
end

-- Position of the bracket matching the one at `pos`.
local function match_close(masked, pos, open, close)
	local pat = "[%" .. open .. "%" .. close .. "]"
	local depth, p = 0, pos
	while true do
		local q = masked:find(pat, p)
		if not q then
			return nil
		end
		if masked:sub(q, q) == open then
			depth = depth + 1
		else
			depth = depth - 1
		end
		if depth == 0 then
			return q
		end
		p = q + 1
	end
end

-- Returns { [row0] = true } for every row touched by a call to one of `names`.
local function find_rows(lines, names)
	local masked = mask(table.concat(lines, "\n"))
	local starts = { 1 }
	for p in masked:gmatch("()\n") do
		starts[#starts + 1] = p + 1
	end
	local function row_of(pos)
		local lo, hi = 1, #starts
		while lo < hi do
			local mid = math.ceil((lo + hi) / 2)
			if starts[mid] <= pos then
				lo = mid
			else
				hi = mid - 1
			end
		end
		return lo - 1
	end

	local rows = {}
	local function mark(a, b)
		for r = row_of(a), row_of(b) do
			rows[r] = true
		end
	end

	for name in pairs(names) do
		local esc = (name:gsub("%p", "%%%0"))

		-- calls:  name ( ... )
		local init, pat = 1, "%f[%w_]" .. esc .. "%s*%("
		while true do
			local s, e = masked:find(pat, init)
			if not s then
				break
			end
			local close = match_close(masked, e, "(", ")") or #masked
			mark(s, close)
			init = close + 1
		end

		-- definitions:  name :: proc(...) { ... }
		if cfg.hide_definitions then
			init, pat = 1, "%f[%w_]" .. esc .. "%s*::%s*proc%f[^%w_]"
			while true do
				local s, e = masked:find(pat, init)
				if not s then
					break
				end
				local last = e
				local open = masked:find("(", e, true)
				if open then
					local pc = match_close(masked, open, "(", ")") or #masked
					local b = masked:find("{", pc, true)
					local f = masked:find("---", pc, true)
					local between = b and masked:sub(pc + 1, b - 1) or ""
					if
						b
						and (not f or b < f)
						and not between:find("::", 1, true)
						and not between:find(":=", 1, true)
						and not between:find(";", 1, true)
					then
						last = match_close(masked, b, "{", "}") or #masked
					elseif f then
						last = f + 2
					else
						last = pc
					end
				end
				mark(s, last)
				init = last + 1
			end
		end
	end
	return rows
end

---------------------------------------------------------------------------
-- config layers
---------------------------------------------------------------------------

local function project_config(buf)
	local name = api.nvim_buf_get_name(buf)
	if name == "" then
		return {}, {}
	end
	local found = vim.fs.find(cfg.project_file, {
		upward = true,
		path = vim.fs.dirname(name),
		type = "file",
	})[1]
	if not found then
		return {}, {}
	end
	local st = vim.uv.fs_stat(found)
	local stamp = st and (st.mtime.sec .. ":" .. st.mtime.nsec) or "?"
	local c = project_cache[found]
	if c and c.stamp == stamp then
		return c.data, c.keys
	end

	local data, keys = {}, {}
	-- empty environment: the file can only be a table literal, nothing executes
	local fn, err = load(table.concat(vim.fn.readfile(found), "\n"), "@" .. found, "t", {})
	if fn then
		local ok, res = pcall(fn)
		if ok and type(res) == "table" then
			-- a group is either a plain list, or { key = "<leader>he", procs = { ... } }
			for g, v in pairs(res) do
				if type(v) == "table" and (v.key or v.procs) then
					keys[g], res[g] = v.key, v.procs or {}
				end
			end
			data = res
		else
			vim.notify("odin-hide: bad " .. found .. ": " .. tostring(res), vim.log.levels.WARN)
		end
	else
		vim.notify("odin-hide: " .. tostring(err), vim.log.levels.WARN)
	end
	project_cache[found] = { stamp = stamp, data = data, keys = keys }
	return data, keys
end

local function file_comments(lines)
	local out = {}
	for _, l in ipairs(lines) do
		-- "// odin-hide logs: a, b"  (group)   |   "// odin-hide: a, b"  (all groups)
		local g, rest = l:match("^%s*//%s*odin[%-_]hide%s*([%w_]*)%s*:%s*(.*)$")
		if g then
			out[g] = out[g] or {}
			vim.list_extend(out[g], split_names(rest))
		end
	end
	return out
end

-- Names hidden by the currently active groups (global + project + file layers).
local function group_names(buf, lines)
	local names = {}
	if not next(active) then
		return names
	end
	local proj, filec = project_config(buf), file_comments(lines)
	for g in pairs(active) do
		local set = layer({}, cfg.groups[g] and cfg.groups[g].procs)
		set = layer(set, proj[g])
		set = layer(set, filec[g])
		mods(set, filec[""])
		for n in pairs(set) do
			names[n] = true
		end
	end
	return names
end

local function effective_names(buf, lines)
	return mods(group_names(buf, lines), custom)
end

---------------------------------------------------------------------------
-- rendering
---------------------------------------------------------------------------

local function render(buf)
	if not api.nvim_buf_is_loaded(buf) then
		return
	end
	api.nvim_buf_clear_namespace(buf, NS, 0, -1)
	hidden_rows[buf] = nil
	if not next(active) and #custom == 0 then
		return
	end

	local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
	local names = effective_names(buf, lines)
	if not next(names) then
		return
	end

	local rows = find_rows(lines, names)
	for row in pairs(rows) do
		api.nvim_buf_set_extmark(buf, NS, row, 0, { conceal_lines = "" })
	end
	hidden_rows[buf] = rows
end

local function refresh_all()
	for _, b in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_loaded(b) and vim.bo[b].filetype == "odin" then
			render(b)
		end
	end
end

-- Cursor may land on an invisible row; push it to the nearest visible one.
local function skip_hidden(buf)
	local h = hidden_rows[buf]
	if not h then
		return
	end
	local cur = api.nvim_win_get_cursor(0)
	local row = cur[1] - 1
	if not h[row] then
		last_row[buf] = row
		return
	end

	local n = api.nvim_buf_line_count(buf)
	local dir = row >= (last_row[buf] or row) and 1 or -1
	local function scan(d)
		local r = row
		while r >= 0 and r < n and h[r] do
			r = r + d
		end
		if r >= 0 and r < n then
			return r
		end
	end
	local target = scan(dir) or scan(-dir)
	if target then
		pcall(api.nvim_win_set_cursor, 0, { target + 1, cur[2] })
		last_row[buf] = target
	end
end

---------------------------------------------------------------------------
-- public api
---------------------------------------------------------------------------

local function known_groups(buf)
	local t = vim.tbl_keys(cfg.groups)
	for g in pairs((project_config(buf))) do
		if not cfg.groups[g] then
			t[#t + 1] = g
		end
	end
	table.sort(t)
	return t
end

function M.toggle(group)
	if not vim.tbl_contains(known_groups(api.nvim_get_current_buf()), group) then
		vim.notify("odin-hide: unknown group '" .. group .. "'", vim.log.levels.WARN)
		return
	end
	active[group] = (not active[group]) or nil
	refresh_all()
	vim.notify(("odin-hide: %s %s"):format(group, active[group] and "hidden" or "shown"))
end

function M.prompt_custom()
	local buf = api.nvim_get_current_buf()
	local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
	local base = group_names(buf, lines)
	local list = vim.tbl_keys(effective_names(buf, lines))
	table.sort(list)

	vim.ui.input({
		prompt = "Hidden procs (comma / colon / space separated): ",
		default = table.concat(list, ", "),
	}, function(input)
		if input == nil then
			return
		end -- cancelled: keep what we had
		local entered = mods({}, split_names(input))
		-- store only the difference to what the active groups already hide
		custom = {}
		for n in pairs(entered) do
			if not base[n] then
				custom[#custom + 1] = n
			end
		end
		for n in pairs(base) do
			if not entered[n] then
				custom[#custom + 1] = "-" .. n
			end
		end
		table.sort(custom)
		vim.schedule(function()
			refresh_all()
			vim.notify("odin-hide: " .. "updated (" .. vim.tbl_count(entered) .. " procs)")
		end)
	end)
end

function M.setup(opts)
	cfg = vim.tbl_deep_extend("force", cfg, opts or {})

	if vim.fn.has("nvim-0.11") == 0 then
		vim.notify("odin-hide needs Neovim >= 0.11", vim.log.levels.ERROR)
		return
	end

	api.nvim_create_user_command("OdinHide", function(o)
		M.toggle(o.args)
	end, {
		nargs = 1,
		complete = function()
			return known_groups(api.nvim_get_current_buf())
		end,
	})

	local grp = api.nvim_create_augroup("odin_hide", { clear = true })
	api.nvim_create_autocmd("FileType", {
		group = grp,
		pattern = "odin",
		callback = function(ev)
			local buf = ev.buf
			vim.opt_local.conceallevel = 2
			vim.opt_local.concealcursor = "nvic"

			for name, g in pairs(cfg.groups) do
				if g.key then
					vim.keymap.set("n", g.key, function()
						M.toggle(name)
					end, { buffer = buf, desc = "Odin: toggle hide '" .. name .. "'" })
				end
			end
			local _, pkeys = project_config(buf)
			for name, key in pairs(pkeys) do
				vim.keymap.set("n", key, function()
					M.toggle(name)
				end, { buffer = buf, desc = "Odin: toggle hide '" .. name .. "'" })
			end
			if cfg.custom_key then
				vim.keymap.set(
					"n",
					cfg.custom_key,
					M.prompt_custom,
					{ buffer = buf, desc = "Odin: edit custom hidden procs" }
				)
			end

			local timer
			local function later()
				if timer then
					timer:stop()
				end
				timer = vim.defer_fn(function()
					render(buf)
				end, 150)
			end
			api.nvim_create_autocmd(
				{ "TextChanged", "InsertLeave", "BufWritePost" },
				{ group = grp, buffer = buf, callback = later }
			)
			api.nvim_create_autocmd("CursorMoved", {
				group = grp,
				buffer = buf,
				callback = function()
					skip_hidden(buf)
				end,
			})
			api.nvim_create_autocmd("BufDelete", {
				group = grp,
				buffer = buf,
				callback = function()
					hidden_rows[buf], last_row[buf] = nil, nil
				end,
			})

			render(buf)
		end,
	})
end

return M
