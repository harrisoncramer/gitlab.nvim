-- Verifies M.browse_commits focuses an already-open commit browser instead of opening a
-- second one: Diffview does not dedupe FileHistory views, so a second DiffviewFileHistory
-- call would orphan the first tab.

local reviewer = require("gitlab.reviewer")

describe("reviewer.browse_commits", function()
  it("Switches to the existing tab instead of opening a new browser", function()
    vim.cmd("tabnew")
    local existing_tabid = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")

    reviewer.history_tabid = existing_tabid
    reviewer.browse_commits()

    assert.are.equal(existing_tabid, vim.api.nvim_get_current_tabpage())

    vim.cmd("silent! tabonly")
    reviewer.history_tabid = nil
  end)
end)

-- A rebase rewrites the MR's commits, but the browser was opened on fixed SHAs, so it
-- has to be reopened on the new range.
describe("reviewer.reload_history", function()
  local state = require("gitlab.state")

  it("Replaces the open browser and keeps focus on the current tab", function()
    local original_load_new_state = state.load_new_state
    local original_browse_commits = reviewer.browse_commits
    state.load_new_state = function(_, cb)
      cb()
    end
    reviewer.browse_commits = function()
      vim.cmd("tabnew")
      reviewer.history_tabid = vim.api.nvim_get_current_tabpage()
    end

    vim.cmd("tabnew")
    local old_history_tabid = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local current_tabid = vim.api.nvim_get_current_tabpage()
    reviewer.history_tabid = old_history_tabid

    reviewer.reload_history()

    assert.is_false(vim.api.nvim_tabpage_is_valid(old_history_tabid))
    assert.is_true(vim.api.nvim_tabpage_is_valid(reviewer.history_tabid))
    assert.are_not.equal(old_history_tabid, reviewer.history_tabid)
    assert.are.equal(current_tabid, vim.api.nvim_get_current_tabpage())

    state.load_new_state = original_load_new_state
    reviewer.browse_commits = original_browse_commits
    vim.cmd("silent! tabonly")
    reviewer.history_tabid = nil
  end)

  it("Keeps the old browser when the new one cannot open", function()
    local original_load_new_state = state.load_new_state
    local original_browse_commits = reviewer.browse_commits
    state.load_new_state = function(_, cb)
      cb()
    end
    reviewer.browse_commits = function() end

    vim.cmd("tabnew")
    local old_history_tabid = vim.api.nvim_get_current_tabpage()
    reviewer.history_tabid = old_history_tabid

    reviewer.reload_history()

    assert.are.equal(old_history_tabid, reviewer.history_tabid)
    assert.is_true(vim.api.nvim_tabpage_is_valid(old_history_tabid))

    state.load_new_state = original_load_new_state
    reviewer.browse_commits = original_browse_commits
    vim.cmd("silent! tabonly")
    reviewer.history_tabid = nil
  end)
end)
