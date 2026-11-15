-- Flashcards con IA desde Neovim: genera tarjetas de la nota abierta con un modelo de OpenRouter, te deja
-- elegir cuáles guardar y las escribe en la sección "## Flashcards" de la propia nota. Se invoca con un atajo
-- (por defecto <leader>nf) o con :Flashcards.
--
-- Esta capa solo conversa con el usuario y aplica al buffer la edición mínima que devuelve el CLI. La lógica
-- real vive en el núcleo compartido con Obsidian, así que las dos puntas generan, deduplican y escriben las
-- tarjetas igual. Los ajustes (modelo, máximo y tipos de tarjeta) se guardan en la bóveda y se comparten con
-- Obsidian; la clave de OpenRouter se guarda en el llavero del sistema.
--
-- Formato en la nota (importable a Anki sin cambios):
--
--   ## Flashcards
--
--   ¿Qué es la fotosíntesis?::Proceso por el que las plantas convierten luz en energía química.
--   La fotosíntesis ocurre en los {{c1::cloroplastos}}.

local cli = require('obsidian_sync.ticktick.cli')
local ui = require('obsidian_sync.ticktick.ui')
local pick = require('obsidian_sync.ticktick.pick')
local tt = require('obsidian_sync.ticktick')

local M = {}

M.defaults = {
    enabled = true,
    -- Atajo que abre el menú de flashcards. false para no definir ninguno.
    keymap = '<leader>nf',
    -- Opcionales: si no se indican, se usan los de la integración con TickTick ("picker" y "node").
    picker = nil,
    node = nil,
}

M.config = vim.deepcopy(M.defaults)

local ERROR = vim.log.levels.ERROR
local WARN = vim.log.levels.WARN

-- Un modelo grande puede tardar bastante más que una llamada a TickTick
local ESPERA_GENERAR = 150000

local function notify(mensaje, nivel)
    ui.notify(mensaje, nivel, 'Flashcards')
end

local function fail(err)
    notify((err and err.message) or tostring(err), ERROR)
end

local function etiqueta(item)
    return item.label
end

-- ---------------------------------------------------------------- llamadas al CLI

local key_set
local model_choose

--- Ejecuta un comando del CLI sobre la nota. Si falta la clave o el modelo, ofrece configurarlos y reintenta.
local function call(ctx, command, extra, cb, opts, hechos)
    hechos = hechos or {}
    local input = vim.tbl_extend('force', { file = ctx.file, text = ctx.text }, extra or {})
    cli.run(command, input, function(err, data)
        if err and err.kind == 'auth' and not hechos.clave and (err.message or ''):find('No hay clave', 1, true) then
            hechos.clave = true
            notify('Todavía no hay una clave de OpenRouter.', WARN)
            return key_set(function()
                call(ctx, command, extra, cb, opts, hechos)
            end)
        end
        if err and err.kind == 'no_model' and not hechos.modelo then
            hechos.modelo = true
            notify('Todavía no elegiste un modelo.', WARN)
            return model_choose(ctx, function()
                call(ctx, command, extra, cb, opts, hechos)
            end)
        end
        cb(err, data)
    end, opts)
end

-- ---------------------------------------------------------------- generar

--- Cómo se enseña un hueco cloze en la revisión: la respuesta entre corchetes.
local function ver_cloze(texto)
    return (texto:gsub('{{c%d+::([^{}]*)}}', '[%1]'))
end

local function item_de(carta)
    local item
    if carta.type == 'basic' then
        item = { title = carta.front, detail = carta.back }
    else
        item = { title = ver_cloze(carta.text), detail = 'Rellenar el hueco' }
    end
    if carta.duplicate then
        item.disabled = true
        item.disabled_note = 'Ya está en la nota'
    end
    return item
end

--- Escribe las tarjetas elegidas sobre el contenido MÁS RECIENTE del buffer: generar puede tardar y mientras
--- tanto se pudo seguir escribiendo.
function M.write(buf, tarjetas)
    local ctx, why = tt.note_context(buf)
    if not ctx then
        return notify(why, WARN)
    end
    cli.run('flashcards-apply', { file = ctx.file, text = ctx.text, cards = tarjetas }, function(err, r)
        if err then
            return fail(err)
        end
        if r.edit == nil then
            return notify('esas tarjetas ya estaban en la nota.')
        end
        local ok, motivo = tt.apply_edit(ctx, r.edit, 'la IA')
        if not ok then
            return notify('no se pudo escribir en la nota: ' .. motivo .. '. Vuelve a intentarlo.', WARN)
        end
        local guardada = tt.save_buffer(ctx.buf)
        notify(
            string.format(
                '%d tarjeta%s añadida%s a la sección «Flashcards»%s.%s',
                r.added,
                r.added == 1 and '' or 's',
                r.added == 1 and '' or 's',
                (r.skipped or 0) > 0 and string.format(' (%d ya existían)', r.skipped) or '',
                guardada and '' or ' Guarda la nota (:w) para conservarlas.'
            )
        )
    end)
end

--- Cómo se describe la nota en los diálogos: tipo detectado e imágenes.
local function describir(kind, lenguajes, imagenes)
    local tipo = kind == 'code' and 'nota de programación' or 'nota de texto'
    if kind == 'code' and lenguajes and #lenguajes > 0 then
        tipo = tipo .. ' (' .. table.concat(lenguajes, ', ') .. ')'
    end
    if (imagenes or 0) > 0 then
        tipo = tipo .. (imagenes == 1 and ' · 1 imagen' or (' · ' .. imagenes .. ' imágenes'))
    end
    return tipo
end

--- Avisa de las imágenes que no se enviaron al modelo (no hace nada si no hubo ninguna que avisar).
local function avisar_imagenes(im)
    if not im or (im.found or 0) == 0 or #(im.skipped or {}) == 0 then
        return
    end
    if im.sent == 0 and im.supported == false then
        return notify(
            string.format('la nota tiene %s, pero el modelo elegido no las admite. Elige otro con imágenes (o uno gratuito al azar) para que las use.', im.found == 1 and 'una imagen' or (im.found .. ' imágenes')),
            WARN
        )
    end
    local partes = {}
    for i, s in ipairs(im.skipped) do
        if i > 3 then
            break
        end
        table.insert(partes, s.name .. ' (' .. s.reason .. ')')
    end
    notify(
        string.format('%s. Sin enviar: %s%s.', im.sent == 0 and 'no se envió ninguna imagen' or string.format('se enviaron %d de %d imágenes', im.sent, im.found), table.concat(partes, '; '), #im.skipped > 3 and '…' or ''),
        WARN
    )
end

--- Pide las tarjetas con la cantidad y el tema ya decididos (opts.max / opts.topic pueden faltar).
local function generar(buf, opts)
    local ctx, why = tt.note_context(buf) -- el texto MÁS reciente: los diálogos pudieron tardar
    if not ctx then
        return notify(why, WARN)
    end
    notify('generando tarjetas…')
    local extra = {}
    if opts.max then
        extra.max = opts.max
    end
    if opts.topic and opts.topic ~= '' then
        extra.topic = opts.topic
    end
    call(ctx, 'flashcards-generate', extra, function(err, data)
        if err then
            return fail(err)
        end
        if data.truncated then
            notify('la nota es muy larga; solo se usó el principio.', WARN)
        end
        avisar_imagenes(data.images)
        local tarjetas = data.cards or {}
        if #tarjetas == 0 then
            if opts.topic and opts.topic ~= '' then
                return notify('el modelo no encontró nada sobre «' .. opts.topic .. '» en esta nota.', WARN)
            end
            return notify('el modelo no propuso ninguna tarjeta para esta nota.', WARN)
        end
        local nuevas = vim.tbl_filter(function(c)
            return not c.duplicate
        end, tarjetas)
        if #nuevas == 0 then
            return notify('todas las tarjetas propuestas ya están en la nota.')
        end
        local titulo = 'Flashcards propuestas · ' .. (data.model or '') .. ' · ' .. describir(data.kind, data.languages, data.images and data.images.found)
        ui.review(vim.tbl_map(item_de, tarjetas), { title = titulo }, function(indices)
            local elegidas = {}
            for _, i in ipairs(indices) do
                local c = tarjetas[i]
                if c and not c.duplicate then
                    table.insert(elegidas, c)
                end
            end
            if #elegidas > 0 then
                M.write(ctx.buf, elegidas)
            end
        end)
    end, { timeout = ESPERA_GENERAR })
end

--- Genera las tarjetas de la nota. Salvo que se haya desactivado en los ajustes, pregunta antes cuántas quieres
--- y, si lo deseas, sobre qué tema de la nota. `opts` ({ max, topic }) permite saltarse las preguntas.
function M.generate(buf, opts)
    local ctx, why = tt.note_context(buf)
    if not ctx then
        return notify(why, WARN)
    end
    if opts and (opts.max or opts.topic) then
        return generar(ctx.buf, opts)
    end
    cli.run('config-get', { file = ctx.file }, function(err, cfg)
        if err then
            return fail(err)
        end
        if cfg.askOptions == false then
            return generar(ctx.buf, {})
        end
        cli.run('flashcards-inspect', { file = ctx.file, text = ctx.text }, function(e2, info)
            if e2 then
                return fail(e2)
            end
            local por_defecto = cfg.maxCards or 10
            local prompt = string.format('¿Cuántas tarjetas? (1-40) · %s · [%d]: ', describir(info.kind, info.languages, info.images), por_defecto)
            ui.input({ prompt = prompt, default = tostring(por_defecto) }, function(v)
                local texto = vim.trim(v)
                local n = texto == '' and por_defecto or tonumber(texto)
                if not n or n % 1 ~= 0 or n < 1 or n > 40 then
                    return notify('escribe un número entero entre 1 y 40.', WARN)
                end
                ui.input({ prompt = 'Tema o instrucciones (opcional, Enter = toda la nota): ' }, function(tema)
                    generar(ctx.buf, { max = n, topic = vim.trim(tema) })
                end)
            end)
        end)
    end)
end

-- ---------------------------------------------------------------- modelo y ajustes

--- Elige al azar un modelo gratuito (con imágenes, si hay) y lo deja como modelo de la bóveda.
local function model_random(ctx, cb)
    cli.run('ai-model-random', { file = ctx.file }, function(err, m)
        if err then
            return fail(err)
        end
        notify('modelo gratuito elegido al azar: «' .. m.name .. '»' .. (m.images and ' (admite imágenes).' or ' (solo texto).'))
        if cb then
            cb()
        end
    end)
end

function model_choose(ctx, cb)
    cli.run('ai-models', { file = ctx.file }, function(err, data)
        if err then
            return fail(err)
        end
        if #data.models == 0 then
            return notify('OpenRouter no devolvió ningún modelo.', WARN)
        end
        local actual = data.current
        local modelos = vim.deepcopy(data.models)
        table.sort(modelos, function(a, b)
            if (a.id == actual) ~= (b.id == actual) then
                return a.id == actual
            end
            return a.name:lower() < b.name:lower()
        end)
        table.insert(modelos, 1, { random = true, name = '🎲 Elegir al azar un modelo gratuito (con imágenes)' })
        ui.select(modelos, {
            prompt = 'Modelo de OpenRouter',
            format_item = function(m)
                if m.random then
                    return m.name
                end
                return (m.id == actual and '★ ' or '  ') .. m.name .. ' · ' .. m.id .. (m.free and ' · gratis' or '') .. (m.images and ' · imágenes' or '')
            end,
        }, function(m)
            if m.random then
                return model_random(ctx, cb)
            end
            cli.run('config-set', { file = ctx.file, aiModel = m.id }, function(e)
                if e then
                    return fail(e)
                end
                notify('modelo «' .. m.name .. '».')
                if cb then
                    cb()
                end
            end)
        end)
    end)
end

local function con_nota(buf, fn)
    local ctx, why = tt.note_context(buf)
    if not ctx then
        return notify(why, WARN)
    end
    fn(ctx)
end

function M.model(buf)
    con_nota(buf, function(ctx)
        model_choose(ctx, nil)
    end)
end

function M.random(buf)
    con_nota(buf, function(ctx)
        model_random(ctx, nil)
    end)
end

local TIPOS = {
    { id = 'ambos', label = 'Preguntas y cloze', value = { 'basic', 'cloze' } },
    { id = 'basic', label = 'Solo preguntas («Pregunta::Respuesta»)', value = { 'basic' } },
    { id = 'cloze', label = 'Solo cloze (frases con huecos)', value = { 'cloze' } },
}

function M.settings(buf)
    con_nota(buf, function(ctx)
        local function guardar(campos, mensaje)
            cli.run('config-set', vim.tbl_extend('force', { file = ctx.file }, campos), function(err)
                if err then
                    return fail(err)
                end
                notify(mensaje)
            end)
        end
        cli.run('config-get', { file = ctx.file }, function(err, cfg)
            if err then
                return fail(err)
            end
            local pregunta = cfg.askOptions ~= false
            local items = {
                { id = 'ask', label = 'Preguntar cantidad y tema antes de generar: ' .. (pregunta and 'sí' or 'no') .. ' (cambiar)' },
                { id = 'max', label = 'Cantidad de tarjetas por defecto (ahora ' .. (cfg.maxCards or 10) .. ')…' },
                { id = 'types', label = 'Tipos de tarjeta…' },
            }
            ui.select(items, { prompt = 'Flashcards — ajustes', format_item = etiqueta }, function(item)
                if item.id == 'ask' then
                    guardar({ askOptions = not pregunta }, pregunta and 'ya no se pregunta: se usa la cantidad por defecto y toda la nota.' or 'se preguntará la cantidad y el tema al generar.')
                elseif item.id == 'max' then
                    ui.input({ prompt = 'Cantidad por defecto (1-40): ' }, function(v)
                        local n = tonumber(vim.trim(v))
                        if not n or n % 1 ~= 0 or n < 1 or n > 40 then
                            return notify('escribe un número entero entre 1 y 40.', WARN)
                        end
                        guardar({ maxCards = n }, 'cantidad por defecto: ' .. n .. ' tarjetas.')
                    end)
                else
                    ui.select(TIPOS, { prompt = 'Tipos de tarjeta', format_item = etiqueta }, function(t)
                        guardar({ cardTypes = t.value }, 'tipos de tarjeta: ' .. t.label:lower() .. '.')
                    end)
                end
            end)
        end)
    end)
end

-- ---------------------------------------------------------------- clave de OpenRouter

local function terminar_guardado(err, data, cb)
    if err then
        return fail(err)
    end
    notify('clave guardada en ' .. (data.stored == 'keyring' and 'el llavero del sistema.' or 'un archivo con permisos 0600.'))
    if cb then
        cb(true)
    end
end

--- Guarda una clave (nueva o importada) y, si no hay llavero, pide confirmar el archivo sin cifrar.
local function guardar_clave(comando, input, cb)
    cli.run(comando, input, function(err, data)
        if err and err.kind == 'invalid' and (err.message or ''):find('llavero', 1, true) and not input.insecure_file then
            return ui.select({
                { id = 'file', label = 'Guardarla en un archivo con permisos 0600 (sin cifrar)' },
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

function key_set(cb)
    local clave = ui.secret('Clave de API de OpenRouter (openrouter.ai/keys): ')
    if not clave then
        return
    end
    guardar_clave('ai-token-set', { token = clave }, cb)
    clave = nil
end

function M.key_set()
    key_set(nil)
end

function M.key_export(buf)
    con_nota(buf, function(ctx)
        local pass = ui.secret('Contraseña del paquete (mínimo 12 caracteres): ')
        if not pass then
            return
        end
        if pass ~= ui.secret('Repite la contraseña: ') then
            return notify('las contraseñas no coinciden', ERROR)
        end
        cli.run('ai-token-export', { file = ctx.file, passphrase = pass }, function(err, data)
            if err then
                return fail(err)
            end
            notify('paquete cifrado guardado en ' .. data.path .. '. Se sincroniza con la bóveda; la contraseña no.')
        end)
    end)
end

function M.key_import(buf)
    con_nota(buf, function(ctx)
        local pass = ui.secret('Contraseña del paquete: ')
        if not pass then
            return
        end
        guardar_clave('ai-token-import', { file = ctx.file, passphrase = pass }, nil)
    end)
end

function M.key_status()
    cli.run('ai-token-status', {}, function(err, d)
        if err then
            return fail(err)
        end
        local donde = { env = 'la variable OPENROUTER_API_KEY', keyring = 'el llavero del sistema', file = 'un archivo sin cifrar (0600)' }
        if d.configured then
            notify('clave configurada en ' .. (donde[d.source] or d.source) .. '.')
        else
            notify('no hay clave configurada.' .. (d.keyringAvailable and '' or ' Tampoco hay llavero del sistema disponible (secret-tool).'), WARN)
        end
    end)
end

function M.key_clear()
    ui.select({ { ok = true, label = 'Sí, borrar la clave de este equipo' }, { ok = false, label = 'Cancelar' } }, { prompt = 'Borrar la clave de OpenRouter', format_item = etiqueta }, function(r)
        if r.ok then
            cli.run('ai-token-clear', {}, function(err, d)
                if err then
                    return fail(err)
                end
                notify(d.remaining and ('la clave sigue disponible en ' .. d.remaining .. '.') or 'clave borrada de este equipo.')
            end)
        end
    end)
end

function M.key(buf)
    local items = {
        { id = 'key_set', label = 'Pegar una clave nueva…' },
        { id = 'key_export', label = 'Exportar paquete cifrado (para otro dispositivo)…' },
        { id = 'key_import', label = 'Importar paquete cifrado de la bóveda…' },
        { id = 'key_status', label = 'Ver dónde está guardada' },
        { id = 'key_clear', label = 'Borrar la clave de este equipo' },
    }
    ui.select(items, { prompt = 'Clave de OpenRouter', format_item = etiqueta }, function(item)
        M[item.id](buf)
    end)
end

-- ---------------------------------------------------------------- menú y comandos

function M.menu(buf)
    con_nota(buf, function(ctx)
        cli.run('config-get', { file = ctx.file }, function(err, cfg)
            if err then
                return fail(err)
            end
            local items = {
                { id = 'generate', label = 'Generar flashcards de esta nota' },
                { id = 'model', label = 'Elegir el modelo de IA' .. (cfg.aiModel and (' (actual: ' .. cfg.aiModel .. ')') or ' (sin elegir)') },
                { id = 'random', label = 'Elegir un modelo gratuito al azar' },
                { id = 'settings', label = 'Ajustes: preguntar al generar, cantidad y tipos…' },
                { id = 'key', label = 'Clave de OpenRouter…' },
            }
            ui.select(items, { prompt = 'Flashcards con IA', format_item = etiqueta }, function(item)
                M[item.id](ctx.buf)
            end)
        end)
    end)
end

local SUBCOMANDOS = { 'generate', 'model', 'random', 'settings', 'key', 'status' }

function M.command(opts)
    local sub = (opts.fargs[1] or ''):lower()
    if sub == '' then
        return M.menu()
    elseif sub == 'status' then
        return M.key_status()
    elseif vim.tbl_contains(SUBCOMANDOS, sub) then
        return M[sub]()
    end
    notify('uso: :Flashcards [' .. table.concat(SUBCOMANDOS, '|') .. ']', ERROR)
end

M.subcommands = SUBCOMANDOS

function M.setup(opts)
    M.config = vim.tbl_deep_extend('force', vim.deepcopy(M.defaults), opts or {})
    if M.config.picker then
        pick.preferred = M.config.picker
    end
    if M.config.node then
        cli.node = M.config.node
    end
    if M.config.enabled and M.config.keymap then
        vim.keymap.set('n', M.config.keymap, function()
            M.menu()
        end, { desc = 'Flashcards: menú de la nota', silent = true })
    end
end

return M
