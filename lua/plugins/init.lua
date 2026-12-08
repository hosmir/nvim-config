return {
  {
    "stevearc/conform.nvim",
    -- event = 'BufWritePre', -- uncomment for format on save
    opts = require "configs.conform",
  },

  {
    "neovim/nvim-lspconfig",
    config = function()
      require "configs.lspconfig"
    end,
  },
  {
    "williamboman/mason.nvim",
    dependencies = {
      "williamboman/mason-lspconfig.nvim",
    },
    config = function()
      require("mason").setup {
        ui = {
          icons = {
            package_installed = "✓",
            package_pending = "➜",
            package_uninstalled = "✗",
          },
        },
      }
      require("mason-lspconfig").setup {
        ensure_installed = require("configs.mason").ensure_installed,
        automatic_installation = true,
      }
      local mr = require "mason-registry"
      mr.refresh(function()
        for _, tool in ipairs(require("configs.mason").formatters) do
          local p = mr.get_package(tool)
          if not p:is_installed() then
            p:install()
          end
        end
      end)
    end,
  },

  {
    "folke/noice.nvim",
    event = "VeryLazy",
    dependencies = { "MunifTanjim/nui.nvim" },
    config = function()
      require("noice").setup(require("configs.noice").config)
    end,
  },

  {
    "iamcco/markdown-preview.nvim",
    cmd = { "MarkdownPreviewToggle", "MarkdownPreview", "MarkdownPreviewStop" },
    ft = { "markdown" },
    build = "cd app && npx --yes yarn install",
  },

  {
    "Wansmer/symbol-usage.nvim",
    event = "LspAttach",
    config = function()
      local SymbolKind = vim.lsp.protocol.SymbolKind
      require("symbol-usage").setup {
        symbol_request_pos = "start",
        kinds = { SymbolKind.Function, SymbolKind.Method, SymbolKind.Struct },
      }
    end,
  },

  {
    "ray-x/go.nvim",
    dependencies = {
      "ray-x/guihua.lua",
      "neovim/nvim-lspconfig",
      "nvim-treesitter/nvim-treesitter",
    },
    config = function()
      require("go").setup { lsp_codelens = false }
    end,
    event = { "CmdlineEnter" },
    ft = { "go", "gomod", "gosum", "gotmpl", "gohtmltmpl", "gotexttmpl" },
    build = ':lua require("go.install").update_all_sync()',
  },

  -- test new blink
  -- { import = "nvchad.blink.lazyspec" },

  {
    "kevinhwang91/nvim-ufo",
    dependencies = {
      { "kevinhwang91/promise-async" },
      {
        "luukvbaal/statuscol.nvim",
        config = function()
          local builtin = require "statuscol.builtin"
          require("statuscol").setup {
            setopt = true,
            relculright = true,
            segments = {
              { text = { builtin.foldfunc }, click = "v:lua.ScFa" },
              { text = { "%s" }, click = "v:lua.ScSa" },
              { text = { builtin.lnumfunc, " " }, click = "v:lua.ScLa" },
            },
          }
        end,
      },
    },
    lazy = false,
    config = function()
      vim.opt.fillchars = {
        eob = " ",
        fold = " ",
        foldopen = "▾",
        foldsep = " ",
        foldclose = "▸",
      }
      vim.o.foldcolumn = "2"
      vim.o.foldlevel = 99
      vim.o.foldlevelstart = 99
      vim.o.foldenable = true
      require("ufo").setup {
        provider_selector = function(_, _, _)
          return { "treesitter", "indent" }
        end,
      }
    end,
  },

  {
    "nvim-treesitter/nvim-treesitter",
    opts = {
      ensure_installed = {
        "go",
        "gomod",
        "gowork",
        "gosum",
        "python",
        "typescript",
        "javascript",
        "bash",
        "yaml",
        "html",
        "css",
        "markdown",
        "markdown_inline",
      },
    },
  },

  {
    "0xKitsune/pr.nvim",
    dependencies = { "nvim-telescope/telescope.nvim" },
    cmd = "PR",
    keys = {
      { "<leader>gp", "<cmd>PR<CR>", desc = "PR list open pull requests" },
      {
        "<leader>gP",
        function()
          vim.ui.input({ prompt = "PR (number, owner/repo#N, @user): " }, function(input)
            if input and input ~= "" then
              vim.cmd("PR " .. input)
            end
          end)
        end,
        desc = "PR open by number/user",
      },
      {
        "<leader>gc",
        function()
          require("configs.pr_comments").open()
        end,
        desc = "PR all comments & reviews",
      },
    },
    config = function()
      require("pr").setup()
      require("configs.pr_comments").setup_markers()
      require("configs.pr_comments").patch_date_format()
    end,
  },
}
