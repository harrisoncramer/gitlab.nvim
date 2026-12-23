-- The discussion tree's indentation is drawn as inline virtual text, so that comment bodies
-- start in column 0. These tests check what each line of the tree is indented with (the
-- levels above it, its expander and the guides that tie a discussion's replies to the comment
-- that started it) and that every row Neovim soft-wraps a line onto is indented as well.
--
-- `rows()` rebuilds what Neovim draws from the extmarks: each mark's virtual text followed by
-- the text up to the next mark, every mark after the start of a line beginning a new row.

local virtual_indent = require("gitlab.actions.discussions.virtual_indent")
local state = require("gitlab.state")
local NuiTree = require("nui.tree")

local ns = vim.api.nvim_create_namespace("gitlab_discussion_tree_indent")

local LOREM = "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor."

---Settings whose symbols are all one column wide and easy to tell apart in the expected rows.
local function ascii_settings()
  return {
    expanders = { expanded = "v", collapsed = ">" },
    indent_width = 2,
    indent_guides = { vertical = "|", branch = "+", last = "`", horizontal = "-" },
    wrap_marker = "~ ",
  }
end

local last_id = 0

---@param data table
---@param children? NuiTree.Node[]
---@return NuiTree.Node
local function node(data, children)
  last_id = last_id + 1
  return NuiTree.Node(vim.tbl_extend("force", { id = last_id }, data), children)
end

---A comment that starts a discussion: its body lines come before its replies, as in tree.lua.
local function comment(text, children)
  return node({ text = text, type = "note", is_root = true }, children)
end

local function reply(text, children)
  return node({ text = text, type = "note" }, children)
end

local function body(text)
  return node({ text = text, type = "note_body" })
end

local function file(text, children)
  return node({ text = text, type = "file_name" }, children)
end

---@class ShowOpts
---@field width? integer Columns of the window, 40 by default
---@field collapsed? NuiTree.Node[] Nodes to leave collapsed; every other node is expanded
---@field wrap? boolean Whether the window wraps lines, true by default
---@field number? boolean Whether the window shows line numbers
---@field tabstop? integer The buffer's 'tabstop', 4 by default

---Render `nodes` in a floating window with the options the discussion tree sets, then indent them.
---@param nodes NuiTree.Node[]
---@param opts? ShowOpts
---@return NuiTree tree
---@return integer winid
local function show(nodes, opts)
  opts = opts or {}
  local bufnr = vim.api.nvim_create_buf(false, true)
  local tree = NuiTree({
    bufnr = bufnr,
    nodes = nodes,
    prepare_node = function(n)
      return n.text
    end,
  })
  local function expand(list)
    for _, n in ipairs(list) do
      if not vim.tbl_contains(opts.collapsed or {}, n) then
        n:expand()
      end
      expand(tree:get_nodes(n:get_id()))
    end
  end
  expand(tree:get_nodes())
  tree:render()
  vim.bo[bufnr].tabstop = opts.tabstop or 4
  local winid = vim.api.nvim_open_win(bufnr, false, {
    relative = "editor",
    row = 0,
    col = 0,
    width = opts.width or 40,
    height = 20,
    style = "minimal",
  })
  vim.wo[winid].wrap = opts.wrap ~= false
  vim.wo[winid].linebreak = true
  vim.wo[winid].breakindent = false
  vim.wo[winid].showbreak = "NONE"
  vim.wo[winid].conceallevel = 0
  vim.wo[winid].number = opts.number or false
  virtual_indent.apply(tree)
  return tree, winid
end

---The indentation extmarks on buffer line `lnum`: their column and their virtual text.
---@param bufnr integer
---@param lnum integer 1-based
---@return {col: integer, text: string}[]
local function marks(bufnr, lnum)
  local result = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, { lnum - 1, 0 }, { lnum - 1, -1 }, { details = true })) do
    local details = mark[4] --[[@as vim.api.keyset.extmark_details]]
    local chunks = vim.tbl_map(function(chunk)
      return chunk[1]
    end, details.virt_text or {})
    table.insert(result, { col = mark[3], text = table.concat(chunks) })
  end
  table.sort(result, function(a, b)
    return a.col < b.col
  end)
  return result
end

---The rows Neovim draws for the tree, rebuilt from its extmarks, without trailing whitespace.
---@param tree NuiTree
---@return string[]
local function rows(tree)
  local result = {}
  for lnum, line in ipairs(vim.api.nvim_buf_get_lines(tree.bufnr, 0, -1, false)) do
    local row, from = "", 0
    for _, mark in ipairs(marks(tree.bufnr, lnum)) do
      row = row .. line:sub(from + 1, mark.col)
      if mark.col > 0 then
        table.insert(result, (row:gsub("%s+$", "")))
        row = ""
      end
      row, from = row .. mark.text, mark.col
    end
    table.insert(result, ((row .. line:sub(from + 1)):gsub("%s+$", "")))
  end
  return result
end

---The number of screen rows buffer line `lnum` takes up in `winid`, as Neovim lays it out.
---@param winid integer
---@param lnum integer 1-based
---@return integer
local function height(winid, lnum)
  return vim.api.nvim_win_text_height(winid, { start_row = lnum - 1, end_row = lnum - 1 }).all
end

describe("actions/discussions/virtual_indent.apply", function()
  local saved

  before_each(function()
    saved = {}
    for key, value in pairs(ascii_settings()) do
      saved[key] = state.settings.discussion_tree[key]
      state.settings.discussion_tree[key] = value
    end
  end)

  after_each(function()
    for key, value in pairs(saved) do
      state.settings.discussion_tree[key] = value
    end
    vim.cmd("silent! tabonly")
    for _, winid in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(winid).relative ~= "" then
        vim.api.nvim_win_close(winid, true)
      end
    end
  end)

  describe("indents each line", function()
    it("By the levels above it, with its expander", function()
      local carol = reply("@carol", { body("Hidden") })
      local tree = show({
        comment("@alice", { body("First line"), reply("@bob", { body("Reply line") }), carol }),
      }, { collapsed = { carol } })

      assert.are.same({
        "v @alice",
        "|   First line",
        "+-v @bob",
        "|     Reply line",
        "`-> @carol",
      }, rows(tree))
    end)

    it("Without guides for a comment without replies", function()
      local tree = show({ comment("@alice", { body("First line") }) })

      assert.are.same({ "v @alice", "    First line" }, rows(tree))
    end)

    it("Without guides for the levels above a discussion, like its file", function()
      local tree = show({
        file("file.lua", { comment("@alice", { body("First line"), reply("@bob", { body("Reply line") }) }) }),
      })

      assert.are.same({
        "v file.lua",
        "  v @alice",
        "  |   First line",
        "  `-v @bob",
        "        Reply line",
      }, rows(tree))
    end)

    it("By levels as wide as the widest expander", function()
      state.settings.discussion_tree.expanders = { expanded = "[-]", collapsed = "[+]" }
      state.settings.discussion_tree.indent_width = 1
      local tree = show({ comment("@alice", { body("First line"), reply("@bob", { body("Reply line") }) }) })

      assert.are.same({
        "[-]@alice",
        "|     First line",
        "`--[-]@bob",
        "         Reply line",
      }, rows(tree))
    end)

    it("With guides padded with spaces when there is no horizontal guide", function()
      state.settings.discussion_tree.indent_guides.horizontal = ""
      local tree = show({
        comment("@alice", { body("First line"), reply("@bob", { body("Reply line") }), reply("@carol", {}) }),
      })

      assert.are.same({
        "v @alice",
        "|   First line",
        "+ v @bob",
        "|     Reply line",
        "`   @carol",
      }, rows(tree))
    end)

    it("With padding in place of a guide that is turned off", function()
      state.settings.discussion_tree.indent_guides.branch = ""
      local tree = show({
        comment("@alice", { body("First line"), reply("@bob", { body("Reply line") }), reply("@carol", {}) }),
      })

      assert.are.same({
        "v @alice",
        "|   First line",
        "  v @bob",
        "|     Reply line",
        "`-  @carol",
      }, rows(tree))
    end)

    it("With padding only when guides are turned off", function()
      state.settings.discussion_tree.indent_guides = nil
      local tree = show({ comment("@alice", { body("First line"), reply("@bob", { body("Reply line") }) }) })

      assert.are.same({
        "v @alice",
        "    First line",
        "  v @bob",
        "      Reply line",
      }, rows(tree))
    end)

    it("By the display width of the symbols, not their bytes", function()
      state.settings.discussion_tree.expanders = { expanded = "▾", collapsed = "▸" }
      state.settings.discussion_tree.indent_guides =
        { vertical = "│", branch = "├", last = "╰", horizontal = "─" }
      state.settings.discussion_tree.wrap_marker = "↪ "
      local tree = show({ comment("@alice", { body(LOREM), reply("@bob", { body("Reply line") }) }) })

      assert.are.same({
        "▾ @alice",
        "│   Lorem ipsum dolor sit amet,",
        "│ ↪ consectetur adipiscing elit, sed do",
        "│ ↪ eiusmod tempor.",
        "╰─▾ @bob",
        "      Reply line",
      }, rows(tree))
    end)
  end)

  describe("indents every row a line wraps onto", function()
    it("By the levels above it, ending in the wrap marker", function()
      local tree = show({ comment("@alice", { body(LOREM), reply("@bob", { body(LOREM) }) }) })

      assert.are.same({
        "v @alice",
        "|   Lorem ipsum dolor sit amet,",
        "| ~ consectetur adipiscing elit, sed do",
        "| ~ eiusmod tempor.",
        "`-v @bob",
        "      Lorem ipsum dolor sit amet,",
        "    ~ consectetur adipiscing elit, sed",
        "    ~ do eiusmod tempor.",
      }, rows(tree))
    end)

    it("Under the line's own leading whitespace, spaces or tabs", function()
      local tree = show({ comment("@alice", { body("    " .. LOREM), body("\t" .. LOREM), reply("@bob", {}) }) })

      assert.are.same({
        "v @alice",
        "|       Lorem ipsum dolor sit amet,",
        "|     ~ consectetur adipiscing elit,",
        "|     ~ sed do eiusmod tempor.",
        "|   \tLorem ipsum dolor sit amet,",
        "|     ~ consectetur adipiscing elit,",
        "|     ~ sed do eiusmod tempor.",
        "`-  @bob",
      }, rows(tree))
    end)

    it("Without the wrap marker when it does not fit", function()
      state.settings.discussion_tree.wrap_marker = "~~~ "
      local tree = show({ comment("@alice", { body(LOREM), body("  " .. LOREM) }) })

      assert.are.same({
        "v @alice",
        "    Lorem ipsum dolor sit amet,",
        "    consectetur adipiscing elit, sed do",
        "    eiusmod tempor.",
        "      Lorem ipsum dolor sit amet,",
        "  ~~~ consectetur adipiscing elit, sed",
        "  ~~~ do eiusmod tempor.",
      }, rows(tree))
    end)

    it("Inside a word too long for one row", function()
      local tree = show({ comment("@alice", { body(("x"):rep(100)), reply("@bob", {}) }) })

      assert.are.same({
        "v @alice",
        "|   " .. ("x"):rep(36),
        "| ~ " .. ("x"):rep(36),
        "| ~ " .. ("x"):rep(28),
        "`-  @bob",
      }, rows(tree))
    end)

    it("Filling the column a wide character, like an emoji, leaves empty at the end of a row", function()
      local tree, winid = show(
        { comment("@alice", { body("LGTM " .. ("👍"):rep(12)), reply("@bob", {}) }) },
        { width = 15 }
      )

      -- Each emoji takes up two columns. The run of them moves down whole, then Neovim has to
      -- break it inside. Each row it breaks onto starts with a space, which is drawn in the last
      -- column of the row above: too narrow for the next emoji, Neovim would fill it with a ">".
      assert.are.same({
        "v @alice",
        "|   LGTM",
        "| ~ 👍👍👍👍👍",
        " | ~ 👍👍👍👍👍",
        " | ~ 👍👍",
        "`-  @bob",
      }, rows(tree))
      assert.are.equal(height(winid, 2), #marks(tree.bufnr, 2))
    end)

    it("Except a row that starts inside a tab", function()
      local tree, winid = show({ comment("@alice", { body("xxxxxxxxx\tyy zz"), reply("@bob", {}) }) }, { width = 14 })

      -- The tab crosses the window's edge. A mark in front of it would push the word before
      -- it down as well, so the row after it is left as Neovim draws it.
      assert.are.equal(2, height(winid, 2))
      assert.are.same({ { col = 0, text = "|   " } }, marks(tree.bufnr, 2))
    end)

    it("Of the window's width less its number column", function()
      local function nodes()
        return { comment("@alice", { body(LOREM), reply("@bob", { body(LOREM) }) }) }
      end

      assert.are.same(rows(show(nodes())), rows(show(nodes(), { width = 44, number = true })))
    end)

    it("Unless 'wrap' is off", function()
      local tree = show({ comment("@alice", { body(LOREM), reply("@bob", {}) }) }, { wrap = false })

      assert.are.same({ "v @alice", "|   " .. LOREM, "`-  @bob" }, rows(tree))
    end)

    it("Unless the indentation leaves no room for text", function()
      local tree = show({
        file("file.lua", { comment("@alice", { reply("@bob", { body(LOREM) }), reply("@carol", {}) }) }),
      }, { width = 8 })

      assert.are.same({ { col = 0, text = "  |     " } }, marks(tree.bufnr, 4))
    end)

    it("At any width of the window", function()
      local texts = {
        LOREM,
        "  " .. LOREM,
        ("x"):rep(90),
        "Thanks 🎉 the fix looks good 👍 merging once the pipeline passes " .. ("🚀"):rep(20),
      }
      for width = 16, 60 do
        local nodes = { comment("@alice", vim.tbl_map(body, texts)) }
        local tree, winid = show(nodes, { width = width })
        for lnum = 2, #texts + 1 do
          local message = ("line %d at width %d"):format(lnum, width)
          assert.are.equal(height(winid, lnum), #marks(tree.bufnr, lnum), message)
        end
        vim.api.nvim_win_close(winid, true)
      end
    end)
  end)

  describe("finds the tree's window", function()
    it("In another tabpage", function()
      local tree = show({ comment("@alice", { body(LOREM), reply("@bob", {}) }) })
      local expected = rows(tree)
      vim.api.nvim_buf_clear_namespace(tree.bufnr, ns, 0, -1)
      vim.cmd("tabnew")

      virtual_indent.apply(tree)

      assert.are.same(expected, rows(tree))
    end)

    it("Or leaves a tree alone that no window shows", function()
      local tree = NuiTree({
        bufnr = vim.api.nvim_create_buf(false, true),
        nodes = { comment("@alice", { body(LOREM) }) },
        prepare_node = function(n)
          return n.text
        end,
      })
      tree:render()

      virtual_indent.apply(tree)

      assert.are.same({}, vim.api.nvim_buf_get_extmarks(tree.bufnr, ns, 0, -1, {}))
    end)

    it("Or does nothing without a tree", function()
      assert.is_nil(virtual_indent.apply(nil))
    end)
  end)

  it("Highlights the guides, the expanders and the wrap marker", function()
    local tree = show({ comment("@alice", { body(LOREM), reply("@bob", {}) }) })
    local highlights = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(tree.bufnr, ns, 0, -1, { details = true })) do
      local details = mark[4] --[[@as vim.api.keyset.extmark_details]]
      for _, chunk in ipairs(details.virt_text or {}) do
        for symbol in chunk[1]:gmatch("%S+") do
          highlights[symbol] = chunk[2]
        end
      end
    end

    assert.are.same({
      v = "GitlabExpander",
      ["|"] = "GitlabIndentGuide",
      ["`-"] = "GitlabIndentGuide",
      ["~"] = "GitlabWrapMarker",
    }, highlights)
  end)

  it("Replaces the marks of the previous call", function()
    local tree = show({ comment("@alice", { body(LOREM), reply("@bob", { body(LOREM) }) }) })
    local count = #vim.api.nvim_buf_get_extmarks(tree.bufnr, ns, 0, -1, {})
    local expected = rows(tree)

    virtual_indent.apply(tree)

    assert.are.equal(count, #vim.api.nvim_buf_get_extmarks(tree.bufnr, ns, 0, -1, {}))
    assert.are.same(expected, rows(tree))
  end)
end)
