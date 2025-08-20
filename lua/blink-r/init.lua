local blt = require("blink.cmp.types")

local send_to_nvimcom

local last_compl_item
local cb_cmp
local cb_rsv
local compl_id = 0
---@type lsp.Range
local ter = nil
local qcell_opts = nil
local chunk_opts = nil
local rhelp_keys = nil

local kindtbl = {
	["("] = blt.CompletionItemKind.Function, -- function
	["$"] = blt.CompletionItemKind.Struct, -- data.frame
	["%"] = blt.CompletionItemKind.Method, -- logical
	["~"] = blt.CompletionItemKind.Text, -- character
	["{"] = blt.CompletionItemKind.Value, -- numeric
	["!"] = blt.CompletionItemKind.Field, -- factor
	[";"] = blt.CompletionItemKind.Constructor, -- control
	["["] = blt.CompletionItemKind.Struct, -- list
	["<"] = blt.CompletionItemKind.Class, -- S4
	[":"] = blt.CompletionItemKind.Interface, -- environment
	["&"] = blt.CompletionItemKind.Event, -- promise
	["l"] = blt.CompletionItemKind.Module, -- library
	["a"] = blt.CompletionItemKind.Variable, -- function argument
	["c"] = blt.CompletionItemKind.Field, -- data.frame column
	["*"] = blt.CompletionItemKind.TypeParameter, -- other
}

local options = {
	filetypes = { "r", "rmd", "quarto", "rnoweb", "rhelp" },
	doc_width = 58,
	trigger_characters = { " ", ":", "(", '"', "@", "$" },
	fun_data_1 = { "select", "rename", "mutate", "filter" },
	fun_data_2 = { ggplot = { "aes" }, with = { "*" } },
	quarto_intel = nil,
}

local send_to_nrs = function(msg)
	if vim.g.R_Nvim_status and vim.g.R_Nvim_status > 2 then
		require("r.job").stdin("Server", msg)
	end
end

local fix_doc = function(txt)
	-- The rnvimserver replaces ' with \019 and \n with \020. We have to revert this:
	txt = string.gsub(txt, "\020", "\n")
	txt = string.gsub(txt, "\019", "'")
	txt = string.gsub(txt, "\018", "\\")
	return txt
end

---@param s string
local backtick = function(s)
	local t1 = {}
	for token in string.gmatch(s, "[^$]+") do
		table.insert(t1, token)
	end

	local t3 = {}
	for _, v in pairs(t1) do
		local t2 = {}
		for token in string.gmatch(v, "[^@]+") do
			if
				(not string.find(token, " = $"))
				and (string.find(token, " ") or string.find(token, "^_") or string.find(token, "^[0-9]"))
			then
				table.insert(t2, "`" .. token .. "`")
			else
				table.insert(t2, token)
			end
		end
		table.insert(t3, table.concat(t2, "@"))
	end
	return table.concat(t3, "$")
end

local get_piped_obj
---@param line string
---@param lnum number
get_piped_obj = function(line, lnum)
	local l
	l = vim.fn.getline(lnum - 1)
	if type(l) == "string" and string.find(l, "|>%s*$") then
		return get_piped_obj(l, lnum - 1)
	end
	if type(l) == "string" and string.find(l, "%%>%%%s*$") then
		return get_piped_obj(l, lnum - 1)
	end
	if string.find(line, "|>") then
		return string.match(line, ".-([%w%._]+)%s*|>")
	end
	if string.find(line, "%%>%%") then
		return string.match(line, ".-([%w%._]+)%s*%%>%%")
	end
	return nil
end
---@param line string
---@param lnum number
---@return string
---@return string
---@return string
---@return string
---@return number
---@return number
local get_first_obj = function(line, lnum)
	local no
	---@type string
	local piece
	---@type string
	local funname
	---@type string
	local firstobj
	---@type string
	local pkg
	no = 0
	local op
	op = string.byte("(")
	local cp
	cp = string.byte(")")
	local idx
	repeat
		idx = #line
		while idx > 0 do
			if line:byte(idx) == op then
				no = no + 1
			elseif line:byte(idx) == cp then
				no = no - 1
			end
			if no == 1 then
				-- The opening parenthesis is here. Now, get the function and
				-- its first object (if in the same line)
				piece = string.sub(line, 1, idx - 1)
				funname = string.match(piece, ".-([%w%._]+)%s*$")
				if funname then
					pkg = string.match(piece, ".-([%w%._]+)::" .. funname)
				end
				piece = string.sub(line, idx + 1)
				firstobj = string.match(piece, "%s-([%w%.%_]+)")
				if funname then
					idx = string.find(line, funname)
				end
				break
			end
			idx = idx - 1
		end
		if funname then
			break
		end
		lnum = lnum - 1
		line = vim.fn.getline(lnum)
	until type(line) == "string" and string.find(line, "^%S") or lnum == 0
	return pkg, funname, firstobj, line, lnum, idx
end
---@param line string
---@param lnum integer
local need_R_args = function(line, lnum)
	local funname = nil
	local firstobj = nil
	local funname2 = nil
	local firstobj2 = nil
	local listdf = nil
	local nline = nil
	local nlnum = nil
	local cnum = nil
	local lib = nil
	lib, funname, firstobj, nline, nlnum, cnum = get_first_obj(line, lnum)

	-- Check if this is function for which we expect to complete data frame column names
	if funname then
		-- Check if the data.frame is supposed to be the first argument:
		for _, v in pairs(options.fun_data_1) do
			if v == funname then
				listdf = 1
				break
			end
		end

		-- Check if the data.frame is supposed to be the first argument of the
		-- nesting function:
		if not listdf and cnum > 1 then
			nline = string.sub(nline, 1, cnum)
			for k, v in pairs(options.fun_data_2) do
				for _, a in pairs(v) do
					if a == "*" or funname == a then
						_, funname2, firstobj2, nline, nlnum, _ = get_first_obj(nline, nlnum)
						if funname2 == k then
							firstobj = firstobj2
							listdf = 2
							break
						end
					end
				end
			end
		end
	end

	-- Check if the first object was piped
	local pobj = get_piped_obj(nline, nlnum)
	if pobj then
		firstobj = pobj
	end
	local resp
	resp = {
		lib = lib,
		fnm = funname,
		fnm2 = funname2,
		firstobj = firstobj,
		listdf = listdf,
		firstobj2 = firstobj2,
		pobj = pobj,
	}
	return resp
end

---@module "blink.cmp"
---@type blink.cmp.Source
---@diagnostic disable-next-line: missing-fields
---@class source
local source = {}

function source.new(opts)
	local self = setmetatable({}, { __index = source })
	options = vim.tbl_extend("force", options, opts or {})
	if options.doc_width < 30 or options.doc_width > 160 then
		options.doc_width = 58
	end
	vim.env.CMPR_DOC_WIDTH = tostring(options.doc_width)
	if vim.g.R_Nvim_status and vim.g.R_Nvim_status > 2 then
		local job = require("r.job")
		job.stdin("Server", "45" .. tostring(options.doc_width) .. "\n")
	end
	self.opts = options
	return self
end

function source:get_trigger_characters()
	return options.trigger_characters
end

function source:enabled()
	for _, v in pairs(options.filetypes) do
		if vim.bo.filetype == v then
			return true
		end
	end
	return false
end
---@diagnostic disable: missing-return-value
---@return (fun():nil) | nil
function source:get_completions(ctx, callback)
	if not vim.g.R_Nvim_status or vim.g.R_Nvim_status < 3 then
		return
	end
	cb_cmp = callback

	if not send_to_nvimcom then
		send_to_nvimcom = require("r.run").send_to_nvimcom
	end

	local ft = vim.api.nvim_buf_get_option_value(ctx.bufnr, "filetype")

	if ft == "rmd" and string.find(ctx.line, "^```{r") then
		if not chunk_opts then
			chunk_opts = require("blink-r.chunk").get_opts()
		end
		callback({ items = chunk_opts, is_incomplete_backward = false, is_incomplete_forward = true })
		return
	end
	local lang = "r"
	if ft ~= "r" then
		lang = "other"
		local lines = vim.api.nvim_buf_get_lines(ctx.bufnr, 0, ctx.cursor[1], true)
		local lnum = ctx.cursor[1]
		if ft == "rmd" or ft == "quarto" then
			lang = require("r.utils").get_lang()
			if lang == "markdown_inline" then
				local wrd = string.sub(ctx.line, ctx.cursor[2])
				if #wrd == 0 then
					return
				end
				if wrd == "\\" then
					if not rhelp_keys then
						rhelp_keys = require("blink-r.rhelp").get_keys()
					end
					callback({ items = rhelp_keys, is_incomplete_backward = false, is_incomplete_forward = true })
					return
				end
			end
		end
	end
	if (lang == "r" or lang == "python") and string.find(ctx.line, "^#| ") then
		if string.find(ctx.line, "^#| .*:") and not string.find(ctx.line, "^#| .*: !expr ") then
			return
		end
		if not string.find(ctx.line, "^#| .*: !expr ") then
			if not qcell_opts then
				qcell_opts = require("blink-r.quarto").get_cell_opts(options.quarto_intel)
			end
			callback({ items = qcell_opts or {}, is_incomplete_forward = false, is_incomplete_backward = false })
			return
		end
	end

	if lang ~= "r" then
		return
	end

	local snm = ""
	local c = vim.treesitter.get_captures_at_pos(0, ctx.cursor[1] - 1, ctx.cursor[2] - 2)

	if #c > 0 then
		for _, v in pairs(c) do
			if v.capture == "string" then
				snm = "rString"
			elseif v.capture == "comment" then
				return nil
			end
		end
	else
		-- We still need to call synIDattr because there is no treesitter parser for rhelp
		snm = vim.fn.synIDattr(vim.fn.synID(ctx.cursor[1], ctx.cursor[2] - 1, 1), "name")
		if snm == "rComment" then
			return nil
		end
	end
	compl_id = compl_id + 1
	local wrd = string.sub(ctx.line, ctx.cursor[2])
	wrd = string.gsub(wrd, "`", "")
	ter = {
		start = {
			line = ctx.cursor[1],
			character = ctx.bounds.start_col - 1,
		},
		["end"] = {
			line = ctx.cursor[1],
			character = ctx.cursor[2] - 1,
		},
	}
	local nra
	nra = need_R_args(ctx.line, ctx.bounds.line_number)
	if nra.fnm then
		if (nra.fnm == "library" or nra.fnm == "require") and (not nra.firstobj or nra.firstobj == wrd) then
			send_to_nrs("5" .. compl_id .. "\003\004" .. wrd .. "\n")
			return nil
		end
		if snm == "rString" then
			return nil
		end
		if vim.g.R_Nvim_status < 7 then
			-- Get the arguments of the first function whose name matches nra.fnm
			if nra.lib then
				send_to_nrs("5" .. compl_id .. "\003\005" .. wrd .. "\005" .. nra.lib .. "::" .. nra.fnm .. "\n")
			else
				send_to_nrs("5" .. compl_id .. "\003\005" .. wrd .. "\005" .. nra.fnm .. "\n")
			end
			return nil
		else
			local msg
			msg = 'nvimcom:::nvim_complete_args("' .. compl_id .. '", "' .. nra.fnm .. '", "' .. wrd .. '"'
			if nra.firstobj then
				msg = msg .. ', firstobj = "' .. nra.firstobj .. '"'
			elseif nra.lib then
				msg = msg .. ', lib = "' .. nra.lib .. '"'
			end
			if nra.firstobj and nra.listdf then
				msg = msg .. ", ldf = TRUE"
			end
			msg = msg .. ")"

			-- Save documentation of arguments to be used by rnvimserver
			send_to_nvimcom("E", msg)
			return nil
		end
	end
	if snm == "rString" then
		return nil
	end

	if #wrd == 0 then
		return nil
	end

	send_to_nrs("5" .. compl_id .. "\003" .. wrd .. "\n")

	return function() end
end

---@param cid number The completion ID.
---@param compl table The completion data.
source.complete_cb = function(cid, compl)
	if cid ~= compl_id then
		return nil
	end

	local resp = {}
	for _, v in pairs(compl) do
		local lbl = string.gsub(v.label, "\019", "'")
		table.insert(resp, {
			label = lbl,
			kind = kindtbl[v.cls],
			sortText = v.cls == "a" and "0" or "9",
			textEdit = { newText = backtick(lbl), range = ter },
		} --[[@as lsp.CompletionItem]])
	end
	cb_cmp(resp)
end

return source
