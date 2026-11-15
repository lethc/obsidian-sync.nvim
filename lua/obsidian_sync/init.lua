-- obsidian_sync.nvim: hace que Obsidian siga el cursor de Neovim.
--
--   require('obsidian_sync').setup()   -- los valores por defecto sirven
--
-- Neovim avisa al plugin "Neovim Sync" de Obsidian de en qué línea está el cursor, y Obsidian desplaza
-- la nota abierta (en modo lectura, con imágenes) hasta esa línea. Solo se activa en archivos Markdown
-- que estén dentro de una bóveda de Obsidian (una carpeta con ".obsidian").

local client = require('obsidian_sync.client')
local vault = require('obsidian_sync.vault')

local uv = vim.uv or vim.loop

local M = {}

M.defaults = {
    enabled = true,
    -- Como mucho un mensaje cada tanto: aunque mantengas pulsada una tecla, Obsidian recibe pocos
    debounce_ms = 40,
    filetypes = { 'markdown' },
    -- Guarda el archivo solo, para que Obsidian muestre lo que escribes sin tener que ejecutar :w
    autosave = {
        enabled = true,
        -- Espera tras el último cambio antes de guardar
        debounce_ms = 600,
        -- También mientras escribes en modo insertar (si no, solo al salir o en modo normal)
        insert = true,
    },
    -- Integración con TickTick (atajo, selectores y opciones en obsidian_sync.ticktick). false para desactivarla.
    ticktick = {},
    -- Flashcards con IA (OpenRouter): atajo y opciones en obsidian_sync.flashcards. false para desactivarlas.
    flashcards = {},
    -- Al abrir una nota, avisa si otro dispositivo dejó en la bóveda un token o clave cifrados nuevos. false para desactivarlo.
    bundles = {},
}

M.config = vim.deepcopy(M.defaults)

local augroup = nil
local sync_timer = nil
local sync_dirty = false
local save_timer = nil
local save_buf = nil
local initialized = false

-- ---------------------------------------------------------------- utilidades

local function stop_timer(t)
    if t and not t:is_closing() then
        t:stop()
    end
end

--- Datos de la bóveda del buffer, o nil si no se debe sincronizar (no es Markdown, no tiene archivo, etc.).
local function info_for(buf)
    if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= '' then
        return nil
    end
    if not vim.tbl_contains(M.config.filetypes, vim.bo[buf].filetype) then
        return nil
    end
    local name = vim.api.nvim_buf_get_name(buf)
    if name == '' then
        return nil
    end
    local root, real = vault.find_root(name)
    if not root then
        return nil
    end
    return { root = root, file = real, socket = vault.socket_path(root) }
end

local function build_message(file)
    local win = vim.api.nvim_get_current_win()
    local cursor = vim.api.nvim_win_get_cursor(win)
    local info = vim.fn.getwininfo(win)[1]
    return {
        v = 1,
        type = 'cursor',
        file = file,
        line = cursor[1],
        col = cursor[2] + 1,
        top = info.topline,
        bottom = info.botline,
        winline = vim.fn.winline(),
        winheight = info.height,
        mode = vim.api.nvim_get_mode().mode,
    }
end

-- ---------------------------------------------------------------- sincronización del cursor

--- Envía ahora la posición del cursor de la ventana actual (si el buffer pertenece a una bóveda).
function M.sync_now()
    local info = info_for(vim.api.nvim_get_current_buf())
    if not info then
        return false
    end
    client.send(info.socket, build_message(info.file))
    return true
end

--- Limita la frecuencia: el primer evento arranca un temporizador y los demás solo marcan que hay algo nuevo.
local function schedule_sync()
    if not M.config.enabled then
        return
    end
    sync_dirty = true
    if not sync_timer then
        sync_timer = uv.new_timer()
    end
    if sync_timer:is_active() then
        return
    end
    sync_timer:start(
        M.config.debounce_ms,
        0,
        vim.schedule_wrap(function()
            if sync_dirty then
                sync_dirty = false
                M.sync_now()
            end
        end)
    )
end

-- ---------------------------------------------------------------- autoguardado

--- Guarda el buffer sin ejecutar autocomandos (así no se disparan formateadores ni otros plugins en
--- mitad de una frase) y avisa a Obsidian.
local function do_autosave(buf)
    if not vim.api.nvim_buf_is_valid(buf) or not vim.bo[buf].modified then
        return
    end
    if vim.bo[buf].readonly or not vim.bo[buf].modifiable or not info_for(buf) then
        return
    end
    vim.api.nvim_buf_call(buf, function()
        vim.cmd('silent! noautocmd lockmarks update')
    end)
    if buf == vim.api.nvim_get_current_buf() then
        schedule_sync()
    end
end

--- Guarda el buffer como lo haría el autoguardado (sin autocomandos de escritura).
function M.save(buf)
    do_autosave(buf)
end

local function schedule_autosave(buf)
    local cfg = M.config.autosave
    if not (M.config.enabled and cfg.enabled) then
        return
    end
    save_buf = buf
    if not save_timer then
        save_timer = uv.new_timer()
    end
    -- debounce real: cada cambio reinicia la espera
    save_timer:stop()
    save_timer:start(
        cfg.debounce_ms,
        0,
        vim.schedule_wrap(function()
            if save_buf then
                do_autosave(save_buf)
            end
        end)
    )
end

-- ---------------------------------------------------------------- activación

local function create_autocmds()
    augroup = vim.api.nvim_create_augroup('ObsidianSync', { clear = true })

    vim.api.nvim_create_autocmd(
        { 'CursorMoved', 'CursorMovedI', 'WinScrolled', 'BufEnter', 'BufWinEnter', 'FocusGained', 'BufWritePost', 'ModeChanged' },
        { group = augroup, callback = schedule_sync }
    )

    vim.api.nvim_create_autocmd('TextChanged', {
        group = augroup,
        callback = function(ev)
            schedule_autosave(ev.buf)
        end,
    })
    vim.api.nvim_create_autocmd('TextChangedI', {
        group = augroup,
        callback = function(ev)
            if M.config.autosave.insert then
                schedule_autosave(ev.buf)
            end
        end,
    })
    vim.api.nvim_create_autocmd('InsertLeave', {
        group = augroup,
        callback = function(ev)
            if M.config.autosave.enabled and M.config.enabled then
                do_autosave(ev.buf)
            end
        end,
    })

    vim.api.nvim_create_autocmd('VimLeavePre', {
        group = augroup,
        callback = function()
            stop_timer(sync_timer)
            stop_timer(save_timer)
            client.close_all()
        end,
    })
end

function M.enable()
    M.config.enabled = true
    if not augroup then
        create_autocmds()
    end
    schedule_sync()
end

function M.disable()
    M.config.enabled = false
    if augroup then
        vim.api.nvim_del_augroup_by_id(augroup)
        augroup = nil
    end
    stop_timer(sync_timer)
    stop_timer(save_timer)
end

function M.setup(opts)
    M.config = vim.tbl_deep_extend('force', vim.deepcopy(M.defaults), opts or {})
    initialized = true
    if M.config.ticktick ~= false then
        require('obsidian_sync.ticktick').setup(M.config.ticktick)
    end
    if M.config.flashcards ~= false then
        require('obsidian_sync.flashcards').setup(M.config.flashcards)
    end
    -- Aviso de paquetes cifrados nuevos (token o clave de otro dispositivo). { enabled = false } o false para desactivarlo.
    if M.config.bundles ~= false then
        require('obsidian_sync.bundles').setup(M.config.bundles)
    end
    if M.config.enabled then
        M.enable()
    end
end

-- ---------------------------------------------------------------- comando :ObsidianSync

local function status_lines()
    local info = info_for(vim.api.nvim_get_current_buf())
    local lines = {
        'obsidian-sync: ' .. (M.config.enabled and 'activo' or 'desactivado'),
        'autoguardado: ' .. ((M.config.autosave.enabled and 'sí') or 'no'),
    }
    if not info then
        table.insert(lines, 'este buffer no se sincroniza (no es Markdown dentro de una bóveda de Obsidian)')
        return lines
    end
    local st = client.status(info.socket)
    table.insert(lines, 'bóveda: ' .. info.root)
    table.insert(lines, 'socket: ' .. info.socket)
    table.insert(lines, 'conexión: ' .. st.state .. (st.last_error and (' (' .. st.last_error .. ')') or ''))
    if st.last_reply then
        local r = st.last_reply
        table.insert(
            lines,
            string.format('último acuse de Obsidian: %s%s hace %d ms', r.status or '?', r.reason and (' - ' .. r.reason) or '', st.last_reply_ago_ms or 0)
        )
    end
    if st.state ~= 'connected' and uv.fs_stat(info.socket) == nil then
        table.insert(lines, 'Obsidian no está escuchando: ¿está abierto y con el plugin "Neovim Sync" activado en esta bóveda?')
    end
    return lines
end

function M.command(opts)
    local arg = (opts.fargs[1] or 'status'):lower()
    if arg == 'on' then
        M.enable()
    elseif arg == 'off' then
        M.disable()
    elseif arg == 'toggle' then
        if M.config.enabled then
            M.disable()
        else
            M.enable()
        end
    elseif arg == 'now' then
        if not M.sync_now() then
            vim.notify('obsidian-sync: este buffer no está en una bóveda de Obsidian', vim.log.levels.WARN)
        end
    elseif arg == 'autosave' then
        local v = (opts.fargs[2] or 'toggle'):lower()
        if v == 'on' then
            M.config.autosave.enabled = true
        elseif v == 'off' then
            M.config.autosave.enabled = false
        else
            M.config.autosave.enabled = not M.config.autosave.enabled
        end
        vim.notify('obsidian-sync: autoguardado ' .. (M.config.autosave.enabled and 'activado' or 'desactivado'))
        return
    elseif arg == 'status' then
        vim.notify(table.concat(status_lines(), '\n'))
        return
    else
        vim.notify('uso: :ObsidianSync [on|off|toggle|now|status|autosave [on|off]]', vim.log.levels.ERROR)
        return
    end
    vim.notify('obsidian-sync: ' .. (M.config.enabled and 'activado' or 'desactivado'))
end

--- Estado accesible para las pruebas.
function M._status_lines()
    return status_lines()
end

function M._initialized()
    return initialized
end

return M
