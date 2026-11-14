-- Selector de opciones: usa Snacks si está instalado, luego Telescope, y si no vim.ui.select.
--
-- Con picker = "auto" (por defecto) se elige el primero disponible. También se puede forzar:
-- "snacks", "telescope" o "builtin".

local M = {}

M.preferred = 'auto'

local function snacks()
    local ok, s = pcall(require, 'snacks')
    s = ok and s or rawget(_G, 'Snacks')
    if s and s.picker and type(s.picker.select) == 'function' then
        return s
    end
end

local function telescope_ok()
    return pcall(require, 'telescope.pickers') and pcall(require, 'telescope.finders') and pcall(require, 'telescope.config')
end

--- Qué selector se usaría ahora: "snacks", "telescope" o "builtin".
function M.backend()
    local pref = M.preferred
    if (pref == 'auto' or pref == 'snacks') and snacks() then
        return 'snacks'
    end
    if (pref == 'auto' or pref == 'telescope') and telescope_ok() then
        return 'telescope'
    end
    return 'builtin'
end

local function telescope_select(items, opts, on_choice)
    local pickers = require('telescope.pickers')
    local finders = require('telescope.finders')
    local conf = require('telescope.config').values
    local actions = require('telescope.actions')
    local action_state = require('telescope.actions.state')
    local format = opts.format_item or tostring
    pickers
        .new({}, {
            prompt_title = (opts.prompt or 'Elige'):gsub('[%s:]*$', ''),
            finder = finders.new_table({
                results = items,
                entry_maker = function(item)
                    local texto = format(item)
                    return { value = item, display = texto, ordinal = texto }
                end,
            }),
            sorter = conf.generic_sorter({}),
            attach_mappings = function(bufnr)
                actions.select_default:replace(function()
                    local sel = action_state.get_selected_entry()
                    actions.close(bufnr)
                    if sel then
                        on_choice(sel.value)
                    end
                end)
                return true
            end,
        })
        :find()
end

--- items: lista de elementos; opts: { prompt, format_item }; on_choice(item) solo se llama si se elige algo.
function M.select(items, opts, on_choice)
    opts = opts or {}
    local backend = M.backend()
    local function elegido(item)
        if item ~= nil then
            on_choice(item)
        end
    end
    if backend == 'snacks' then
        return snacks().picker.select(items, opts, elegido)
    elseif backend == 'telescope' then
        return telescope_select(items, opts, elegido)
    end
    return vim.ui.select(items, opts, elegido)
end

return M
