-- This module draws the discussion tree's indentation as inline virtual text, including
-- on the continuation of lines that Neovim soft-wraps.
--
-- Drawing the indentation virtually has these benefits:
-- 1. Comment bodies start in column 0 so they are copied without the tree's
--    indentation.
-- 2. Treesitter can parse column-sensitive markdown constructs (e.g., fenced code
--    blocks) correctly, enabling highligting and treesitter-text-objects
--
-- The cost is that 'breakindent' can no longer align wrapped lines (see
-- https://github.com/neovim/neovim/issues/35341). Instead, each screen row a line wraps
-- onto gets an extmark of its own at the character the row starts with. Neovim is asked
-- where that is, so tabs and wide characters are accounted for. Concealed text is not
-- (since Nvim 0.13 lines wrap at their concealed width, but virtual columns still count
-- it), which is why the discussion window keeps 'conceallevel' at 0.
--
-- Tabs in comment bodies are measured from the start of the screen line, including the
-- virtual indentation, so a tab can look narrower than 'tabstop' and tab-indented code
-- may not line up between nesting levels. Virtual text can only add columns, not take
-- them away from a tab, so this cannot be fixed here.

local state = require("gitlab.state")

local M = {}

local ns = vim.api.nvim_create_namespace("gitlab_discussion_tree_indent")
local strwidth = vim.api.nvim_strwidth

---What drawing a tree's indentation needs to know, gathered once per `apply`. Each level of
---nesting is drawn as a string of the same display width.
---@class IndentContext
---@field tree NuiTree
---@field winid integer The window that shows the tree
---@field text_width integer The display columns the window wraps lines at, 0 if it does not wrap them
---@field marker string The wrap marker
---@field blank string One level of padding
---@field expanded string The expander of a node whose children are shown
---@field collapsed string The expander of a node whose children are hidden
---@field vertical string The guide that carries a discussion down to its replies
---@field branch string The guide a reply branches off the discussion with
---@field last string The guide the last reply branches off with

---Draw `virt_text` in front of byte `col` of buffer line `lnum`, shifting the text right.
---@param ctx IndentContext
---@param lnum integer 1-based
---@param col integer 0-based
---@param virt_text [string, string][]
local function mark(ctx, lnum, col, virt_text)
  vim.api.nvim_buf_set_extmark(ctx.tree.bufnr, ns, lnum - 1, col, { virt_text = virt_text, virt_text_pos = "inline" })
end

---Gather what drawing the indentation of `tree`, which window `winid` shows, needs.
---@param tree NuiTree
---@param winid integer
---@return IndentContext
local function context(tree, winid)
  local settings = state.settings.discussion_tree
  local expanders, guides = settings.expanders, settings.indent_guides or {}
  -- A level of nesting is never narrower than the expanders drawn inside it.
  local width = math.max(settings.indent_width, strwidth(expanders.expanded), strwidth(expanders.collapsed))
  ---Return `text` cut or padded to exactly one level of nesting.
  local function fit(text)
    return vim.fn.printf("%-" .. width .. "." .. width .. "S", text)
  end
  ---Return a guide filled up with `fill`, or padding when the guide is turned off.
  local function guide(symbol, fill)
    return fit((symbol or "") == "" and "" or symbol .. (fill or ""):rep(width))
  end
  local wininfo = vim.fn.getwininfo(winid)[1]
  return {
    tree = tree,
    winid = winid,
    -- A window that does not wrap lines has no rows to indent.
    text_width = vim.wo[winid].wrap and wininfo.width - wininfo.textoff or 0,
    marker = settings.wrap_marker,
    blank = fit(""),
    expanded = fit(expanders.expanded),
    collapsed = fit(expanders.collapsed),
    vertical = guide(guides.vertical),
    branch = guide(guides.branch, guides.horizontal),
    last = guide(guides.last, guides.horizontal),
  }
end

---Indent every screen row that buffer line `lnum` wraps onto: by `below`, then by the node's
---own level and the line's leading whitespace, the way 'breakindent' would, ending in the wrap
---marker when it fits there.
---With 'linebreak' padding a row out to the window's edge, and the inline virtual text
---counted too, every row is exactly `text_width` virtual columns wide. Each mark pushes the
---text after it along, so the rows are indented one at a time, top to bottom, asking Neovim
---afresh each time.
---@param ctx IndentContext
---@param lnum integer 1-based
---@param below string What the levels above the line's node draw below its first line
local function indent_wrapped_rows(ctx, lnum, below)
  local lead = #vim.api.nvim_buf_get_lines(ctx.tree.bufnr, lnum - 1, lnum, true)[1]:match("^%s*")
  -- Where the line's text starts: past the node's own level and past its leading whitespace.
  local hanging =
    math.max(strwidth(below .. ctx.blank), vim.fn.virtcol({ lnum, lead }, false, ctx.winid) --[[@as integer]])
  if hanging >= ctx.text_width then
    return -- No rows to indent, or no room left for text on them.
  end
  local marker = strwidth(ctx.marker) <= hanging - strwidth(below) and ctx.marker or ""
  local indent = below .. (" "):rep(hanging - strwidth(below .. marker))
  -- `vcol` is the last virtual column of the row above the one to indent, 1-based.
  for vcol = ctx.text_width, math.huge, ctx.text_width do
    local col = vim.fn.virtcol2col(ctx.winid, lnum, vcol + 1)
    local first, last = unpack(vim.fn.virtcol({ lnum, col }, true, ctx.winid) --[[@as [integer, integer] ]])
    if last <= vcol then
      return -- The line ends on the row above.
    end
    -- A tab that crosses the window's edge leaves nothing to put the mark in front of: one in
    -- front of the tab would push the word before it down too.
    if first > vcol then
      -- Inline virtual text starts where the character before it ends: at the window's edge,
      -- or one column short of it in front of a wide character Neovim pushed down past a
      -- filler. Fill that gap, so that the indentation still starts this row.
      local gap = last > first and vcol - vim.fn.virtcol({ lnum, col - 1 }, false, ctx.winid) or 0
      mark(ctx, lnum, col - 1, { { (" "):rep(gap) .. indent, "GitlabIndentGuide" }, { marker, "GitlabWrapMarker" } })
    end
  end
end

---Draw the indentation of `node`, then recursively of everything under it.
---@param ctx IndentContext
---@param node NuiTree.Node
---@param first string What the levels above the node draw on the line its text starts on
---@param below string What they draw on the lines below that: its wrapped rows and descendants
local function draw(ctx, node, first, below)
  -- Nodes created by gitlab.nvim are always single-line, and every node drawn is visible.
  local _, lnum = ctx.tree:get_node(node:get_id())
  ---@cast lnum integer
  -- At its own level, a node with children draws its expander.
  local own = node:has_children() and (node:is_expanded() and ctx.expanded or ctx.collapsed) or ctx.blank
  mark(ctx, lnum, 0, { { first, "GitlabIndentGuide" }, { own, "GitlabExpander" } })
  indent_wrapped_rows(ctx, lnum, below)
  if node:is_expanded() then
    local children = ctx.tree:get_nodes(node:get_id())
    -- Only a discussion's root comment draws guides. Its body comes before its replies, so when
    -- it has any, the discussion carries on below every child but the last, and each reply
    -- branches off it.
    local replies = node.is_root and children[#children].type == "note"
    for i, child in ipairs(children) do
      local under = replies and i < #children and ctx.vertical or ctx.blank
      local on = replies and child.type == "note" and (i < #children and ctx.branch or ctx.last) or under
      draw(ctx, child, below .. on, below .. under)
    end
  end
end

---Draw the indentation of every visible node of `tree`, which must have been rendered: on the
---line its text starts on, and on each row that line wraps onto.
---Safe to call repeatedly; each call replaces the marks of the one before.
---@param tree? NuiTree
M.apply = function(tree)
  -- The window that shows the tree, in any tabpage.
  local winid = tree and vim.fn.win_findbuf(tree.bufnr)[1]
  if tree and winid then
    local ctx = context(tree, winid)
    vim.api.nvim_buf_clear_namespace(tree.bufnr, ns, 0, -1)
    -- The top-level nodes are the comments that start a discussion, or the files if the
    -- by_file_name tree type is selected.
    for _, node in ipairs(tree:get_nodes()) do
      draw(ctx, node, "", "")
    end
  end
end

return M
