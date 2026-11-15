-- Avisa de que otro dispositivo dejó en la bóveda un paquete cifrado nuevo (token de TickTick o clave de un proveedor de IA)
-- y ofrece importarlo. El CLI decide si hay algo que ofrecer (`bundle-check`): un paquete que este equipo ya importó,
-- exportó o decidió ignorar no se vuelve a ofrecer. Al importar se pide la contraseña (con ojito) y se hace lo de siempre.

local cli = require('obsidian_sync.ticktick.cli')
local ui = require('obsidian_sync.ticktick.ui')
local vault = require('obsidian_sync.vault')

local M = {}

--- Bóvedas ya revisadas en esta sesión de Neovim (para no preguntar en cada nota que se abre).
local revisadas = {}

--- Importar según el tipo de paquete: las funciones de siempre del token y de la clave.
local function importar(oferta, buf)
    if oferta.kind == 'ticktick' then
        require('obsidian_sync.ticktick').token_import(buf)
    else
        require('obsidian_sync.flashcards').key_import(buf, oferta.provider or oferta.kind)
    end
end

local function ofrecer(ofertas, i, ctx)
    local o = ofertas[i]
    if not o then
        return
    end
    local items = {
        { id = 'import', label = 'Importarlo ahora (te pido la contraseña)' },
        { id = 'later', label = 'Más tarde (volveré a preguntar al abrir Neovim)' },
        { id = 'ignore', label = 'No importar este paquete' },
    }
    local prompt = 'Hay un paquete cifrado nuevo en la bóveda con ' .. o.label .. (o.hasSecret and ' (este equipo ya tiene uno)' or '')
    ui.select(items, { prompt = prompt, format_item = function(it) return it.label end }, function(item)
        if item and item.id == 'import' then
            importar(o, ctx.buf)
        elseif item and item.id == 'ignore' then
            cli.run('bundle-ignore', { file = ctx.file, kind = o.kind }, function() end)
        end
        ofrecer(ofertas, i + 1, ctx)
    end)
end

--- Revisa la bóveda de la nota del buffer. `forzar` ignora que ya se revisó en esta sesión.
function M.check(buf, forzar)
    buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
    local ctx = require('obsidian_sync.ticktick').note_context(buf)
    if not ctx then
        return
    end
    local raiz = vault.find_root(ctx.file)
    if not raiz or (revisadas[raiz] and not forzar) then
        return
    end
    revisadas[raiz] = true
    cli.run('bundle-check', { file = ctx.file }, function(err, data)
        if err or not data or not data.offers or #data.offers == 0 then
            return
        end
        ofrecer(data.offers, 1, ctx)
    end)
end

--- Revisa al abrir una nota de una bóveda (una vez por bóveda y sesión).
function M.setup(opts)
    if opts == false or (opts and opts.enabled == false) then
        return
    end
    local grupo = vim.api.nvim_create_augroup('ObsidianSyncBundles', { clear = true })
    vim.api.nvim_create_autocmd({ 'BufReadPost', 'BufEnter' }, {
        group = grupo,
        pattern = '*.md',
        callback = function(a)
            vim.defer_fn(function()
                if vim.api.nvim_buf_is_valid(a.buf) then
                    M.check(a.buf)
                end
            end, 1500)
        end,
    })
    -- Neovim ya puede tener una nota abierta cuando el plugin se carga (carga perezosa por tipo de archivo)
    vim.defer_fn(function()
        local b = vim.api.nvim_get_current_buf()
        if vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == 'markdown' then
            M.check(b)
        end
    end, 1500)
end

return M
