-- TickTick desde Neovim: convierte la nota abierta en una tarea (o la vincula con una existente), la
-- completa y trae sus cambios. Se invoca con un atajo (por defecto <leader>nt) o con :TickTick.
--
-- Esta capa solo conversa con el usuario (selectores y entradas) y aplica al buffer la edición mínima que
-- devuelve el CLI. La lógica real vive en el núcleo compartido con Obsidian, así que las dos puntas se
-- comportan igual y entienden el mismo vínculo en el frontmatter de la nota:
--
--   task:
--     provider: ticktick
--     id: "..."
--     project_id: "..."

local cli = require('obsidian_sync.ticktick.cli')
local ui = require('obsidian_sync.ticktick.ui')
local pick = require('obsidian_sync.ticktick.pick')

local M = {}

M.defaults = {
    enabled = true,
    -- Atajo que abre el menú de TickTick. false para no definir ninguno.
    keymap = '<leader>nt',
    -- "auto" usa Snacks, si no Telescope, si no vim.ui.select. También: "snacks", "telescope", "builtin".
    picker = 'auto',
    -- Ejecutable de Node.js
    node = 'node',
    -- Preguntar por la fecha límite y por las etiquetas al crear una tarea
    ask_due = true,
    ask_tags = true,
}

M.config = vim.deepcopy(M.defaults)

local ERROR = vim.log.levels.ERROR
local WARN = vim.log.levels.WARN

-- ---------------------------------------------------------------- contexto de la nota

--- Instantánea de la nota: el texto del buffer (con los cambios sin guardar) y sus líneas.
local function note_context(buf)
    buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
    local name = vim.api.nvim_buf_get_name(buf)
    if name == '' or vim.bo[buf].buftype ~= '' then
        return nil, 'esta ventana no es un archivo'
    end
    if vim.bo[buf].filetype ~= 'markdown' then
        return nil, 'esta no es una nota Markdown'
    end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    return {
        buf = buf,
        file = vim.fn.fnamemodify(name, ':p'),
        lines = lines,
        text = table.concat(lines, '\n') .. (vim.bo[buf].eol and '\n' or ''),
    }
end

M.note_context = note_context

--- Aplica la edición del CLI al buffer, solo si las líneas que cambia siguen siendo las mismas que cuando
--- se pidió. Si el usuario tocó esas líneas mientras se esperaba (a TickTick o a otro servicio, que se indica
--- en `esperando`), no se pisa nada.
function M.apply_edit(ctx, edit, esperando)
    local buf = ctx.buf
    if not vim.api.nvim_buf_is_valid(buf) then
        return false, 'el buffer ya no existe'
    end
    local actual = vim.api.nvim_buf_get_lines(buf, edit.startLine, edit.endLine, false)
    local esperado = vim.list_slice(ctx.lines, edit.startLine + 1, edit.endLine)
    local ancla_actual = vim.api.nvim_buf_get_lines(buf, edit.startLine, edit.startLine + 1, false)[1]
    local ancla_previa = ctx.lines[edit.startLine + 1]
    if not vim.deep_equal(actual, esperado) or ancla_actual ~= ancla_previa then
        return false, 'la nota cambió mientras se esperaba a ' .. (esperando or 'TickTick')
    end
    vim.api.nvim_buf_set_lines(buf, edit.startLine, edit.endLine, false, edit.lines)
    return true
end

local function guardar_si_corresponde(buf)
    local ok, sync = pcall(require, 'obsidian_sync')
    if ok and sync.config.enabled and sync.config.autosave.enabled and type(sync.save) == 'function' then
        sync.save(buf)
        return true
    end
    return false
end

--- Guarda el buffer si el autoguardado está activo. Devuelve true si lo guardó.
M.save_buffer = guardar_si_corresponde

local function fail(err)
    ui.notify((err and err.message) or tostring(err), ERROR)
end

--- Aplica una edición (si hay) y avisa. `exito` es el mensaje cuando todo sale bien.
local function aplicar(ctx, edit, exito)
    if edit == nil or edit == vim.NIL then
        return ui.notify(exito)
    end
    local ok, why = M.apply_edit(ctx, edit)
    if not ok then
        return ui.notify(exito .. ' Pero no se pudo actualizar el frontmatter: ' .. why .. '. Ejecuta "Traer cambios" o vincúlala de nuevo.', WARN)
    end
    local guardada = guardar_si_corresponde(ctx.buf)
    ui.notify(exito .. (guardada and '' or ' Guarda la nota (:w) para conservar el vínculo.'))
end

-- ---------------------------------------------------------------- llamadas al CLI

local token_set

--- Ejecuta un comando del CLI sobre la nota. Si falta el token ofrece configurarlo y reintenta una vez.
local function call(ctx, command, extra, cb, reintento)
    local input = vim.tbl_extend('force', { file = ctx.file, text = ctx.text }, extra or {})
    cli.run(command, input, function(err, data)
        if err and err.kind == 'auth' and not reintento and (err.message or ''):find('No hay token', 1, true) then
            ui.notify('Todavía no hay un token de TickTick.', WARN)
            return token_set(ctx, function()
                call(ctx, command, extra, cb, true)
            end)
        end
        cb(err, data)
    end)
end

local function etiqueta(item)
    return item.label
end

-- ---------------------------------------------------------------- crear

local function preguntar_fecha(cb)
    if not M.config.ask_due then
        return cb(nil)
    end
    ui.input({ prompt = 'Fecha límite AAAA-MM-DD (vacío = sin fecha): ' }, function(v)
        v = vim.trim(v)
        if v == '' then
            return cb(nil)
        end
        if v:match('^%d%d%d%d%-%d%d%-%d%d$') then
            return cb(v)
        end
        ui.notify('Fecha no válida: usa AAAA-MM-DD', WARN)
        preguntar_fecha(cb)
    end)
end

local function preguntar_etiquetas(cb)
    if not M.config.ask_tags then
        return cb(nil)
    end
    ui.input({ prompt = 'Etiquetas separadas por comas (vacío = ninguna): ' }, function(v)
        local tags = {}
        for t in vim.trim(v):gmatch('[^,]+') do
            t = vim.trim(t)
            if t ~= '' then
                table.insert(tags, t)
            end
        end
        cb(#tags > 0 and tags or nil)
    end)
end

local function elegir_lista(ctx, cb)
    call(ctx, 'projects', {}, function(err, data)
        if err then
            return fail(err)
        end
        if #data.projects == 0 then
            return ui.notify('No hay listas de tareas en tu cuenta', WARN)
        end
        local def = data.defaultProjectId
        local items = vim.deepcopy(data.projects)
        table.sort(items, function(a, b)
            if (a.id == def) ~= (b.id == def) then
                return a.id == def
            end
            return a.name:lower() < b.name:lower()
        end)
        ui.select(items, {
            prompt = 'Lista de TickTick',
            format_item = function(p)
                return (p.id == def and '★ ' or '  ') .. p.name
            end,
        }, cb)
    end)
end

function M.create(buf)
    local ctx, why = note_context(buf)
    if not ctx then
        return ui.notify(why, WARN)
    end
    call(ctx, 'inspect', {}, function(err, info)
        if err then
            return fail(err)
        end
        if info.error then
            return ui.notify('La nota tiene un frontmatter que no se puede leer: ' .. info.error, ERROR)
        end
        if info.link then
            return ui.notify('Esta nota ya está vinculada con una tarea. Usa "Completar" o "Traer cambios".', WARN)
        end

        local titulos = vim.deepcopy(info.titles)
        table.insert(titulos, { custom = true, label = 'Escribir otro título…' })

        local function con_titulo(titulo)
            elegir_lista(ctx, function(proyecto)
                preguntar_fecha(function(fecha)
                    preguntar_etiquetas(function(tags)
                        ui.notify('creando la tarea…')
                        call(ctx, 'create', { title = titulo, projectId = proyecto.id, due = fecha, tags = tags }, function(e, data)
                            if e then
                                return fail(e)
                            end
                            aplicar(ctx, data.edit, string.format('Tarea «%s» creada en «%s».', data.task.title, proyecto.name))
                        end)
                    end)
                end)
            end)
        end

        ui.select(titulos, { prompt = 'Título de la tarea', format_item = etiqueta }, function(t)
            if t.custom then
                ui.input({ prompt = 'Título de la tarea: ' }, function(v)
                    v = vim.trim(v)
                    if v ~= '' then
                        con_titulo(v)
                    end
                end)
            else
                con_titulo(t.value)
            end
        end)
    end)
end

-- ---------------------------------------------------------------- vincular con una tarea existente

function M.bind(buf)
    local ctx, why = note_context(buf)
    if not ctx then
        return ui.notify(why, WARN)
    end
    elegir_lista(ctx, function(proyecto)
        call(ctx, 'tasks', { projectId = proyecto.id }, function(err, data)
            if err then
                return fail(err)
            end
            if #data.tasks == 0 then
                return ui.notify('La lista «' .. proyecto.name .. '» no tiene tareas pendientes', WARN)
            end
            ui.select(data.tasks, { prompt = 'Tarea de «' .. proyecto.name .. '»', format_item = function(t) return t.title end }, function(t)
                call(ctx, 'bind', { projectId = proyecto.id, taskId = t.id }, function(e, r)
                    if e then
                        return fail(e)
                    end
                    local limpieza = ''
                    if r.cleanup and r.cleanup.state == 'updated' then
                        limpieza = ' Se dejó el texto de la tarea solo con la nota y su enlace.'
                    elseif r.cleanup and r.cleanup.state == 'failed' then
                        limpieza = string.format(' No se pudo limpiar el texto de la tarea (%s): puedes hacerlo luego con «Limpiar el texto de la tarea».', r.cleanup.message or 'error')
                    end
                    aplicar(ctx, r.edit, string.format('Nota vinculada con la tarea «%s».%s', r.task.title, limpieza))
                end)
            end)
        end)
    end)
end

-- ---------------------------------------------------------------- completar, traer cambios, abrir

local function con_vinculo(buf, fn)
    local ctx, why = note_context(buf)
    if not ctx then
        return ui.notify(why, WARN)
    end
    call(ctx, 'inspect', {}, function(err, info)
        if err then
            return fail(err)
        end
        if not info.link then
            return ui.notify('Esta nota no está vinculada con ninguna tarea. Usa "Crear tarea" o "Vincular".', WARN)
        end
        fn(ctx, info)
    end)
end

function M.complete(buf)
    con_vinculo(buf, function(ctx, info)
        local titulo = info.link.title or 'esta tarea'
        ui.select({ { ok = true, label = 'Sí, completar «' .. titulo .. '»' }, { ok = false, label = 'Cancelar' } }, { prompt = 'Completar en TickTick', format_item = etiqueta }, function(r)
            if not r.ok then
                return
            end
            call(ctx, 'complete', {}, function(err, data)
                if err then
                    return fail(err)
                end
                aplicar(ctx, data.edit, 'Tarea completada en TickTick.')
            end)
        end)
    end)
end

function M.pull(buf)
    con_vinculo(buf, function(ctx)
        call(ctx, 'pull', {}, function(err, data)
            if err then
                return fail(err)
            end
            if not data.changed then
                return ui.notify('La nota ya está al día con TickTick.')
            end
            aplicar(ctx, data.edit, 'Nota actualizada con los cambios de TickTick.')
        end)
    end)
end

--- Deja el texto de la tarea vinculada con solo la mención a la nota y su enlace de Obsidian (sin restos de Tintero).
function M.clean(buf)
    con_vinculo(buf, function(ctx)
        call(ctx, 'clean', {}, function(err, data)
            if err then
                return fail(err)
            end
            ui.notify(data.changed and 'Texto de la tarea limpio (solo la nota y su enlace).' or 'El texto de la tarea ya estaba limpio.')
        end)
    end)
end

function M.open(buf)
    con_vinculo(buf, function(_, info)
        if info.webUrl and info.webUrl ~= vim.NIL then
            local ok = pcall(vim.ui.open, info.webUrl)
            ui.notify(ok and 'abriendo la tarea en el navegador…' or ('abre esta dirección: ' .. info.webUrl))
        end
    end)
end

-- ---------------------------------------------------------------- token

local function terminar_guardado(err, data, cb)
    if err then
        return fail(err)
    end
    ui.notify('Token guardado en ' .. (data.stored == 'keyring' and 'el llavero del sistema.' or 'un archivo con permisos 0600.'))
    if cb then
        cb(true)
    end
end

--- Guarda un token (nuevo o importado) y, si no hay llavero, pide confirmar el archivo sin cifrar.
local function guardar_token(comando, input, cb)
    cli.run(comando, input, function(err, data)
        if err and err.kind == 'invalid' and (err.message or ''):find('llavero', 1, true) and not input.insecure_file then
            return ui.select({
                { id = 'file', label = 'Guardarlo en un archivo con permisos 0600 (sin cifrar)' },
                { id = 'cancel', label = 'Cancelar' },
            }, { prompt = 'No hay llavero del sistema disponible', format_item = etiqueta }, function(c)
                if c.id == 'file' then
                    cli.run(comando, vim.tbl_extend('force', input, { insecure_file = true }), function(e, d)
                        terminar_guardado(e, d, cb)
                    end)
                end
            end)
        end
        terminar_guardado(err, data, cb)
    end)
end

function token_set(ctx, cb)
    local token = ui.secret('Token de API de TickTick (Ajustes > Cuenta > API Token): ')
    if not token then
        return
    end
    guardar_token('token-set', { token = token }, cb)
    token = nil
end

function M.token_set(buf)
    token_set(note_context(buf) or {}, nil)
end

local function con_archivo(buf, fn)
    local ctx, why = note_context(buf)
    if not ctx then
        return ui.notify(why, WARN)
    end
    fn(ctx)
end

function M.token_export(buf)
    con_archivo(buf, function(ctx)
        local clave = ui.secret('Contraseña del paquete (mínimo 12 caracteres): ')
        if not clave then
            return
        end
        local repetida = ui.secret('Repite la contraseña: ')
        if clave ~= repetida then
            return ui.notify('Las contraseñas no coinciden', ERROR)
        end
        cli.run('token-export', { file = ctx.file, passphrase = clave }, function(err, data)
            if err then
                return fail(err)
            end
            ui.notify('Paquete cifrado guardado en ' .. data.path .. '. Se sincroniza con la bóveda; la contraseña no.')
        end)
    end)
end

function M.token_import(buf)
    con_archivo(buf, function(ctx)
        local clave = ui.secret('Contraseña del paquete: ')
        if not clave then
            return
        end
        guardar_token('token-import', { file = ctx.file, passphrase = clave }, nil)
    end)
end

function M.token_status()
    cli.run('token-status', {}, function(err, d)
        if err then
            return fail(err)
        end
        local donde = { env = 'la variable TICKTICK_TOKEN', keyring = 'el llavero del sistema', file = 'un archivo sin cifrar (0600)' }
        if d.configured then
            ui.notify('token configurado en ' .. (donde[d.source] or d.source) .. '.')
        else
            ui.notify('no hay token configurado.' .. (d.keyringAvailable and '' or ' Tampoco hay llavero del sistema disponible (secret-tool).'), WARN)
        end
    end)
end

function M.token_clear()
    ui.select({ { ok = true, label = 'Sí, borrar el token de este equipo' }, { ok = false, label = 'Cancelar' } }, { prompt = 'Borrar el token', format_item = etiqueta }, function(r)
        if r.ok then
            cli.run('token-clear', {}, function(err, d)
                if err then
                    return fail(err)
                end
                ui.notify(d.remaining and ('el token sigue disponible en ' .. d.remaining .. '.') or 'token borrado de este equipo.')
            end)
        end
    end)
end

function M.token(buf)
    local items = {
        { id = 'token_set', label = 'Pegar un token nuevo…' },
        { id = 'token_export', label = 'Exportar paquete cifrado (para otro dispositivo)…' },
        { id = 'token_import', label = 'Importar paquete cifrado de la bóveda…' },
        { id = 'token_status', label = 'Ver dónde está guardado' },
        { id = 'token_clear', label = 'Borrar el token de este equipo' },
    }
    ui.select(items, { prompt = 'Token de TickTick', format_item = etiqueta }, function(item)
        M[item.id](buf)
    end)
end

-- ---------------------------------------------------------------- menú y comandos

function M.menu(buf)
    local ctx, why = note_context(buf)
    if not ctx then
        return ui.notify(why, WARN)
    end
    call(ctx, 'inspect', {}, function(err, info)
        if err then
            return fail(err)
        end
        local items, prompt
        if info.link then
            prompt = string.format('TickTick — vinculada: «%s» (%s)', info.link.title or info.link.id, info.link.status or 'pending')
            items = {
                { id = 'complete', label = 'Completar la tarea' },
                { id = 'pull', label = 'Traer cambios de TickTick' },
                { id = 'open', label = 'Abrir en TickTick' },
                { id = 'clean', label = 'Limpiar el texto de la tarea (solo la nota y su enlace)' },
            }
        else
            prompt = 'TickTick — esta nota no tiene tarea'
            items = {
                { id = 'create', label = 'Crear una tarea desde esta nota' },
                { id = 'bind', label = 'Vincular con una tarea existente' },
            }
        end
        table.insert(items, { id = 'token', label = 'Token de TickTick…' })
        ui.select(items, { prompt = prompt, format_item = etiqueta }, function(item)
            M[item.id](ctx.buf)
        end)
    end)
end

local SUBCOMANDOS = { 'create', 'bind', 'complete', 'pull', 'open', 'clean', 'token', 'status' }

function M.command(opts)
    local sub = (opts.fargs[1] or ''):lower()
    if sub == '' then
        return M.menu()
    elseif sub == 'status' then
        return M.token_status()
    elseif vim.tbl_contains(SUBCOMANDOS, sub) then
        return M[sub]()
    end
    ui.notify('uso: :TickTick [' .. table.concat(SUBCOMANDOS, '|') .. ']', ERROR)
end

M.subcommands = SUBCOMANDOS

function M.setup(opts)
    M.config = vim.tbl_deep_extend('force', vim.deepcopy(M.defaults), opts or {})
    pick.preferred = M.config.picker
    cli.node = M.config.node
    if M.config.enabled and M.config.keymap then
        vim.keymap.set('n', M.config.keymap, function()
            M.menu()
        end, { desc = 'TickTick: menú de la nota', silent = true })
    end
end

return M
