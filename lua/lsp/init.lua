local servers = {
  lua_ls = "lua-language-server",
  clangd = "clangd",
  marksman = "marksman",
  superhtml = "superhtml",
  tinymist = "tinymist",
  ols = "ols",
  roslyn_ls = "roslyn-language-server",
  ruff = "ruff",
  basedpyright = "basedpyright",
}
local tools = { "stylua" }

require("mason").setup()

require("mason-lspconfig").setup({
  ensure_installed = vim.tbl_keys(servers),
})

require("mason-tool-installer").setup({
  ensure_installed = vim.list_extend(vim.deepcopy(vim.tbl_values(servers)), tools),
})

require("mason-cleanup").want(vim.tbl_values(servers))
require("mason-cleanup").want(tools)

require("lsp.diagnostics")
require("lsp.keymaps")
