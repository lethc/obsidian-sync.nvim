-- Flashcards con IA desde Neovim: genera tarjetas de la nota abierta con un modelo del proveedor que elijas
-- (OpenRouter, OpenAI, Claude, DeepSeek, Kimi, Ollama, LM Studio u otro compatible), te deja
-- elegir cuáles guardar y las escribe en la sección "## Flashcards" de la propia nota. Se invoca con un atajo
-- (por defecto <leader>nf) o con :Flashcards.
--
-- Esta capa solo conversa con el usuario y aplica al buffer la edición mínima que devuelve el CLI. La lógica
-- real vive en el núcleo compartido con Obsidian, así que las dos puntas generan, deduplican y escriben las
-- tarjetas igual. Los ajustes (modelo, máximo y tipos de tarjeta) se guardan en la bóveda y se comparten con
-- Obsidian; la clave de cada proveedor se guarda en el llavero del sistema (y la dirección de su API, en este equipo).
--
-- Formato en la nota (importable a Anki sin cambios):
--
--   ## Flashcards
--
--   ¿Qué es la fotosíntesis?::Proceso por el que las plantas convierten luz en energía química.
--   La fotosíntesis ocurre en los {{c1::cloroplastos}}.
--   ![[mapa.png]] ¿Qué país está resaltado?::Perú
--   ![[esqueleto.png]]::oclusión: Húmero=612,330,700,356; Fémur=400,650,520,680
--
-- Las dos últimas son tarjetas con imagen (pregunta sobre una imagen y oclusión de imagen). Antes de generar se
-- elige el tipo de tarjeta; las de imagen solo se ofrecen si la nota tiene imágenes y el modelo las ve.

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

--- Abre una página en el navegador. Se puede sustituir (las pruebas lo hacen para no abrir nada).
function M.open_preview(ruta)
    local ok, err = vim.ui.open(ruta)
    if not ok then
        notify('no se pudo abrir la vista previa (' .. tostring(err) .. '). Ábrela a mano: ' .. ruta, vim.log.levels.WARN)
    end
end

local ERROR = vim.log.levels.ERROR
local WARN = vim.log.levels.WARN
local INFO = vim.log.levels.INFO

-- Un modelo grande puede tardar bastante más que una llamada a TickTick
local ESPERA_GENERAR = 150000
-- Enviar a Anki puede incluir una sincronización completa con imágenes
local ESPERA_ANKI = 600000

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
            notify('Todavía no hay una clave para el proveedor de IA elegido.', WARN)
            return key_set(ctx, function()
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
    elseif carta.type == 'cloze' then
        item = { title = ver_cloze(carta.text), detail = 'Rellenar el hueco' }
    elseif carta.type == 'image' then
        item = { title = '[imagen: ' .. carta.image .. '] ' .. carta.front, detail = 'Respuesta: ' .. carta.back }
    else
        local nombres = {}
        for i, b in ipairs(carta.boxes or {}) do
            table.insert(nombres, i .. ' ' .. b.label)
        end
        item = {
            title = string.format('[oclusión de imagen: %s] %d etiqueta%s', carta.image, #nombres, #nombres == 1 and '' or 's'),
            detail = table.concat(nombres, ' · '),
        }
    end
    if carta.duplicate then
        item.disabled = true
        item.disabled_note = 'Ya está en la nota'
    end
    return item
end

--- Escribe las tarjetas elegidas sobre el contenido MÁS RECIENTE del buffer: generar puede tardar y mientras
--- tanto se pudo seguir escribiendo.
--- Con `deck` la nota queda asociada a ese mazo de Anki (propiedad `anki-deck` del frontmatter).
function M.write(buf, tarjetas, deck)
    local ctx, why = tt.note_context(buf)
    if not ctx then
        return notify(why, WARN)
    end
    local input = { file = ctx.file, text = ctx.text, cards = tarjetas }
    if deck and deck ~= '' then
        input.deck = deck
    end
    cli.run('flashcards-apply', input, function(err, r)
        if err then
            return fail(err)
        end
        -- las ediciones vienen de abajo hacia arriba y se calcularon sobre el mismo texto: se aplican en ese orden
        local ediciones = r.edits
        if ediciones == nil or ediciones == vim.NIL then
            ediciones = (r.edit ~= nil and r.edit ~= vim.NIL) and { r.edit } or {}
        end
        local destino = (r.deck and r.deck ~= vim.NIL) and string.format(' Irán al mazo «%s» de Anki.', r.deck) or ''
        if #ediciones == 0 then
            return notify('esas tarjetas ya estaban en la nota.' .. destino)
        end
        for _, edicion in ipairs(ediciones) do
            local ok, motivo = tt.apply_edit(ctx, edicion, 'la IA')
            if not ok then
                return notify('no se pudo escribir en la nota: ' .. motivo .. '. Vuelve a intentarlo.', WARN)
            end
        end
        local guardada = tt.save_buffer(ctx.buf)
        if r.added == 0 then
            return notify('esas tarjetas ya estaban en la nota.' .. destino .. (guardada and '' or ' Guarda la nota (:w).'))
        end
        notify(
            string.format(
                '%d tarjeta%s añadida%s a la sección «Flashcards»%s.%s%s',
                r.added,
                r.added == 1 and '' or 's',
                r.added == 1 and '' or 's',
                (r.skipped or 0) > 0 and string.format(' (%d ya existían)', r.skipped) or '',
                destino,
                guardada and '' or ' Guarda la nota (:w) para conservarlas.'
            )
        )
    end)
end

-- ---------------------------------------------------------------- mazos de Anki

--- Elige el mazo de Anki: los que hay (de Anki si se puede abrir, los creados desde la interfaz y el del equipo) más
--- «Crear un mazo nuevo». `cb(nombre)` recibe el mazo elegido; con `quitar` también se ofrece quitar el de la nota (cb('')).
--- El mazo que se sugiere (el de la nota, el último elegido o el del equipo) va el primero de la lista.
local function elegir_mazo(ctx, cb, quitar)
    cli.run('anki-decks', { file = ctx.file, text = ctx.text }, function(err, d)
        if err then
            return fail(err)
        end
        if d.error and d.error ~= vim.NIL then
            notify('no se pudo leer Anki (' .. (d.error.message or d.error.kind) .. '): uso la última lista de mazos que se conoce.', INFO)
        end
        local items = {}
        local function agregar(o)
            local etiquetas = {}
            if o.current then
                table.insert(etiquetas, 'mazo actual de la nota')
            elseif o.name == d.preselected then
                table.insert(etiquetas, 'sugerido')
            end
            if d.known and not o.inAnki then
                table.insert(etiquetas, 'nuevo: se creará en Anki')
            end
            table.insert(items, { id = 'mazo', name = o.name, label = o.name .. (#etiquetas > 0 and ('  (' .. table.concat(etiquetas, ' · ') .. ')') or '') })
        end
        for _, o in ipairs(d.options) do
            if o.name == d.preselected then
                agregar(o)
            end
        end
        for _, o in ipairs(d.options) do
            if o.name ~= d.preselected then
                agregar(o)
            end
        end
        table.insert(items, { id = 'nuevo', label = '＋ Crear un mazo nuevo…' })
        if quitar then
            table.insert(items, { id = 'quitar', label = 'Quitar el mazo (las tarjetas irán al mazo del equipo)' })
        end
        ui.select(items, { prompt = 'Mazo de Anki para las flashcards de esta nota', format_item = etiqueta }, function(item)
            if item.id == 'mazo' then
                return cb(item.name)
            elseif item.id == 'quitar' then
                return cb('')
            end
            local function pedir()
                ui.input({ prompt = 'Nombre del mazo nuevo (con :: para un submazo, p. ej. Programación::Java): ' }, function(v)
                    cli.run('anki-deck-name', { file = ctx.file, name = v }, function(e2, r)
                        if e2 then
                            notify(e2.message or tostring(e2), WARN)
                            return pedir()
                        end
                        if r.exists then
                            notify('ese mazo ya existe: uso «' .. r.name .. '».')
                        end
                        cb(r.name)
                    end)
                end)
            end
            pedir()
        end)
    end)
end

--- ¿La nota ya tiene la propiedad `anki-deck` en su frontmatter?
local function tiene_mazo(texto)
    if texto:sub(1, 3) ~= '---' then
        return false
    end
    local fin = texto:find('\n%-%-%-', 4)
    return fin ~= nil and texto:sub(1, fin):find('\nanki%-deck:') ~= nil
end

--- Asocia la nota abierta a un mazo de Anki (elegir uno o crearlo) sin generar tarjetas.
function M.deck(buf)
    local ctx, why = tt.note_context(buf)
    if not ctx then
        return notify(why, WARN)
    end
    elegir_mazo(ctx, function(mazo)
        cli.run('flashcards-deck', { file = ctx.file, text = ctx.text, deck = mazo == '' and vim.NIL or mazo }, function(err, r)
            if err then
                return fail(err)
            end
            if r.edit ~= nil and r.edit ~= vim.NIL then
                local ok, motivo = tt.apply_edit(ctx, r.edit, 'la IA')
                if not ok then
                    return notify('no se pudo escribir en la nota: ' .. motivo .. '. Vuelve a intentarlo.', WARN)
                end
                tt.save_buffer(ctx.buf)
            end
            if mazo == '' then
                return notify('la nota ya no tiene mazo; sus tarjetas irán al mazo del equipo.')
            end
            notify(string.format('las tarjetas de esta nota irán al mazo «%s» de Anki.', r.deck))
        end)
    end, tiene_mazo(ctx.text))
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
    if opts.types and #opts.types > 0 then
        extra.types = opts.types
    end
    call(ctx, 'flashcards-generate', extra, function(err, data)
        if err then
            return fail(err)
        end
        if data.truncated then
            notify('la nota es muy larga; solo se usó el principio.', WARN)
        end
        avisar_imagenes(data.images)
        if data.dropped and #data.dropped > 0 then
            notify('no se crearon tarjetas con imagen: no se pudo enviar ninguna imagen al modelo.', WARN)
        end
        local tarjetas = data.cards or {}
        if #tarjetas == 0 then
            local existentes = data.existing or 0
            local ya = existentes > 0 and (' La nota ya tiene ' .. existentes .. (existentes == 1 and ' tarjeta' or ' tarjetas') .. ': puede que ya cubran todo.') or ''
            if opts.topic and opts.topic ~= '' then
                return notify('el modelo no encontró nada' .. (existentes > 0 and ' nuevo' or '') .. ' sobre «' .. opts.topic .. '» en esta nota.' .. ya, WARN)
            end
            return notify('el modelo no propuso ' .. (existentes > 0 and 'ninguna tarjeta nueva' or 'ninguna tarjeta') .. ' para esta nota.' .. ya, WARN)
        end
        local nuevas = vim.tbl_filter(function(c)
            return not c.duplicate
        end, tarjetas)
        if #nuevas == 0 then
            return notify('todas las tarjetas propuestas ya están en la nota.')
        end
        -- Neovim no muestra imágenes: las tarjetas con imagen se ven en una página del navegador, con los rectángulos encima
        local con_imagen = vim.tbl_filter(function(c)
            return c.type == 'image' or c.type == 'occlusion'
        end, tarjetas)
        if #con_imagen > 0 then
            cli.run('flashcards-preview', { file = ctx.file, text = ctx.text, cards = con_imagen }, function(e3, vista)
                if e3 then
                    return notify('no se pudo preparar la vista previa de las imágenes: ' .. ((e3 and e3.message) or ''), WARN)
                end
                M.open_preview(vista.path)
                notify('vista previa de las tarjetas con imagen abierta en el navegador: los rectángulos rojos son lo que taparía cada oclusión.')
            end)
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
                M.write(ctx.buf, elegidas, opts.deck)
            end
        end)
    end, { timeout = ESPERA_GENERAR })
end

--- Deja elegir el tipo de tarjeta: cada opción se marca o desmarca y «Continuar» termina. `tipos` es la lista de
--- `flashcards-inspect` (id, label, hint, images, unavailable) y `elegidos` los ids marcados al empezar.
--- Con `libre` se ignora si un tipo no se puede usar ahora (en los ajustes).
local function elegir_tipos(tipos, elegidos, libre, cb)
    local marcado = {}
    for _, id in ipairs(elegidos) do
        marcado[id] = true
    end
    local function mostrar()
        local items, n = {}, 0
        for _, t in ipairs(tipos) do
            local no = (not libre) and t.unavailable or nil
            if marcado[t.id] and not no then
                n = n + 1
            end
            local marca = no and '[-]' or (marcado[t.id] and '[x]' or '[ ]')
            local clase = t.images and 'con imagen' or 'solo texto'
            table.insert(items, { id = t.id, tipo = t, label = string.format('%s %s · %s — %s', marca, t.label, clase, no and ('no disponible: ' .. no) or t.hint) })
        end
        table.insert(items, { id = '__ok', label = string.format('▶ Continuar (%d tipo%s elegido%s)', n, n == 1 and '' or 's', n == 1 and '' or 's') })
        ui.select(items, { prompt = '¿Qué tipo de tarjetas? (elige uno para marcarlo o desmarcarlo)', format_item = etiqueta }, function(item)
            if item.id == '__ok' then
                if n == 0 then
                    notify('elige al menos un tipo de tarjeta.', WARN)
                    return mostrar()
                end
                local lista = {}
                for _, t in ipairs(tipos) do
                    if marcado[t.id] and (libre or not t.unavailable) then
                        table.insert(lista, t.id)
                    end
                end
                return cb(lista)
            end
            if (not libre) and item.tipo.unavailable then
                notify(item.tipo.label .. ': no disponible, ' .. item.tipo.unavailable .. '.', WARN)
            else
                marcado[item.id] = not marcado[item.id] or nil
            end
            mostrar()
        end)
    end
    mostrar()
end

--- Genera las tarjetas de la nota. Salvo que se haya desactivado en los ajustes, pregunta antes el tipo de
--- tarjeta, cuántas quieres y, si lo deseas, sobre qué tema de la nota. `opts` ({ types, max, topic }) permite
--- saltarse las preguntas.
function M.generate(buf, opts)
    local ctx, why = tt.note_context(buf)
    if not ctx then
        return notify(why, WARN)
    end
    if opts and (opts.max or opts.topic or opts.types) then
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
            local disponibles = vim.tbl_filter(function(id)
                for _, t in ipairs(info.types) do
                    if t.id == id then
                        return not t.unavailable
                    end
                end
                return false
            end, info.selected or { 'basic', 'cloze' })
            if #disponibles == 0 then
                disponibles = { 'basic' }
            end
            elegir_tipos(info.types, disponibles, false, function(tipos)
                -- el mazo de Anki se elige (o se crea) antes de generar las tarjetas
                elegir_mazo(ctx, function(mazo)
                    local prompt = string.format('¿Cuántas tarjetas? (1-40) · %s · mazo «%s» · [%d]: ', describir(info.kind, info.languages, info.images), mazo, por_defecto)
                    ui.input({ prompt = prompt, default = tostring(por_defecto) }, function(v)
                        local texto = vim.trim(v)
                        local n = texto == '' and por_defecto or tonumber(texto)
                        if not n or n % 1 ~= 0 or n < 1 or n > 40 then
                            return notify('escribe un número entero entre 1 y 40.', WARN)
                        end
                        ui.input({ prompt = 'Tema o instrucciones (opcional, Enter = toda la nota): ' }, function(tema)
                            generar(ctx.buf, { types = tipos, max = n, topic = vim.trim(tema), deck = mazo })
                        end)
                    end)
                end)
            end)
        end)
    end)
end

-- ---------------------------------------------------------------- modelo y ajustes

--- Elige al azar un modelo gratuito (con imágenes, si hay) y lo deja como modelo de la bóveda. Solo en OpenRouter.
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

--- Pide el nombre de un modelo a mano (servidores propios, modelos que no salen en la lista).
local function model_write(ctx, cb)
    ui.input({ prompt = 'Nombre del modelo (por ejemplo llama3.2:3b): ' }, function(v)
        local id = vim.trim(v or '')
        if id == '' then
            return
        end
        cli.run('config-set', { file = ctx.file, aiModel = id }, function(e)
            if e then
                return fail(e)
            end
            notify('modelo «' .. id .. '».')
            if cb then
                cb()
            end
        end)
    end)
end

function model_choose(ctx, cb)
    cli.run('ai-models', { file = ctx.file }, function(err, data)
        if err then
            -- un servidor propio apagado (o sin lista de modelos) no impide escribir el nombre a mano
            return cli.run('ai-providers', { file = ctx.file }, function(_, d)
                local actual
                for _, p in ipairs((d and d.providers) or {}) do
                    if p.id == d.current then
                        actual = p
                    end
                end
                if actual and (actual['local'] or actual.id == 'custom') and (err.kind == 'network' or err.kind == 'invalid' or err.kind == 'bad_response') then
                    notify('no se pudo leer la lista de modelos (' .. (err.message or '') .. '). Escribe el nombre a mano.', WARN)
                    return model_write(ctx, cb)
                end
                fail(err)
            end)
        end
        local actual = data.current
        local modelos = vim.deepcopy(data.models)
        table.sort(modelos, function(a, b)
            if (a.id == actual) ~= (b.id == actual) then
                return a.id == actual
            end
            return a.name:lower() < b.name:lower()
        end)
        table.insert(modelos, 1, { write = true, name = '✎ Escribir el nombre del modelo…' })
        if data.provider == 'openrouter' then
            table.insert(modelos, 1, { random = true, name = '🎲 Elegir al azar un modelo gratuito (con imágenes)' })
        end
        ui.select(modelos, {
            prompt = 'Modelo de ' .. (data.providerLabel or 'IA'),
            format_item = function(m)
                if m.random or m.write then
                    return m.name
                end
                return (m.id == actual and '★ ' or '  ') .. m.name .. (m.name == m.id and '' or (' · ' .. m.id)) .. (m.free and ' · gratis' or '') .. (m.images and ' · imágenes' or '')
            end,
        }, function(m)
            if m.random then
                return model_random(ctx, cb)
            elseif m.write then
                return model_write(ctx, cb)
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
                { id = 'provider', label = 'Proveedor de IA (actual: ' .. (cfg.aiProvider or 'openrouter') .. ')…' },
                { id = 'model', label = 'Modelo de IA' .. (cfg.aiModel and (' (actual: ' .. cfg.aiModel .. ')') or ' (sin elegir)') .. '…' },
            }
            if (cfg.aiProvider or 'openrouter') == 'openrouter' then
                table.insert(items, { id = 'random', label = 'Elegir un modelo gratuito al azar' })
            end
            vim.list_extend(items, {
                { id = 'ask', label = 'Preguntar cantidad y tema antes de generar: ' .. (pregunta and 'sí' or 'no') .. ' (cambiar)' },
                { id = 'max', label = 'Cantidad de tarjetas por defecto (ahora ' .. (cfg.maxCards or 10) .. ')…' },
                { id = 'types', label = 'Tipos de tarjeta preseleccionados…' },
            })
            ui.select(items, { prompt = 'Flashcards — ajustes', format_item = etiqueta }, function(item)
                if item.id == 'provider' or item.id == 'model' or item.id == 'random' then
                    M[item.id](ctx.buf)
                elseif item.id == 'ask' then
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
                    -- los tipos marcados son los que aparecen preseleccionados al generar
                    cli.run('flashcards-inspect', { file = ctx.file, text = ctx.text }, function(e2, info)
                        if e2 then
                            return fail(e2)
                        end
                        elegir_tipos(info.types, info.selected or {}, true, function(tipos)
                            guardar({ cardTypes = tipos }, 'tipos de tarjeta por defecto: ' .. table.concat(tipos, ', ') .. '.')
                        end)
                    end)
                end
            end)
        end)
    end)
end

-- ---------------------------------------------------------------- proveedor, dirección y clave

local function terminar_guardado(err, data, cb)
    if err then
        return fail(err)
    end
    notify('clave' .. (data.label and (' de ' .. data.label) or '') .. ' guardada en ' .. (data.stored == 'keyring' and 'el llavero del sistema.' or 'un archivo con permisos 0600.'))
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

--- El proveedor activo (y la lista, con sus claves y direcciones en este equipo).
local function proveedores(ctx, cb)
    cli.run('ai-providers', { file = ctx.file }, function(err, d)
        if err then
            return fail(err)
        end
        local actual
        for _, p in ipairs(d.providers) do
            if p.id == d.current then
                actual = p
            end
        end
        cb(d, actual)
    end)
end

function key_set(ctx, cb)
    proveedores(ctx, function(_, p)
        local ayuda = p.keyUrl and (' (' .. p.keyUrl .. ')') or ''
        local clave = ui.secret('Clave de API de ' .. p.label .. ayuda .. (p.key == 'optional' and ' [opcional]' or '') .. ': ')
        if not clave or clave == '' then
            return
        end
        guardar_clave('ai-token-set', { file = ctx.file, token = clave }, cb)
        clave = nil
    end)
end

function M.key_set(buf)
    con_nota(buf, function(ctx)
        key_set(ctx, nil)
    end)
end

function M.key_export(buf)
    con_nota(buf, function(ctx)
        local pass = ui.secret('Contraseña del paquete (mínimo 4 caracteres): ')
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
            notify('paquete cifrado de la clave de ' .. data.label .. ' guardado en ' .. data.path .. '. Se sincroniza con la bóveda; la contraseña no.')
        end)
    end)
end

--- `provider` (opcional): de qué proveedor es la clave. Sin él, el activo (lo usa el aviso de paquetes nuevos).
function M.key_import(buf, provider)
    con_nota(buf, function(ctx)
        local pass = ui.secret('Contraseña del paquete: ')
        if not pass then
            return
        end
        guardar_clave('ai-token-import', { file = ctx.file, passphrase = pass, provider = provider }, nil)
    end)
end

function M.key_status(buf)
    con_nota(buf, function(ctx)
        cli.run('ai-token-status', { file = ctx.file }, function(err, d)
            if err then
                return fail(err)
            end
            local donde = { env = 'la variable ' .. (d.keyEnv or ''), keyring = 'el llavero del sistema', file = 'un archivo sin cifrar (0600)' }
            if d.configured then
                notify('clave de ' .. d.label .. ' configurada en ' .. (donde[d.source] or d.source) .. '.')
            else
                notify('no hay clave de ' .. d.label .. ' configurada.' .. (d.keyringAvailable and '' or ' Tampoco hay llavero del sistema disponible (secret-tool).'), WARN)
            end
        end)
    end)
end

function M.key_clear(buf)
    con_nota(buf, function(ctx)
        ui.select({ { ok = true, label = 'Sí, borrar la clave de este equipo' }, { ok = false, label = 'Cancelar' } }, { prompt = 'Borrar la clave del proveedor de IA', format_item = etiqueta }, function(r)
            if r.ok then
                cli.run('ai-token-clear', { file = ctx.file }, function(err, d)
                    if err then
                        return fail(err)
                    end
                    notify(d.remaining and ('la clave de ' .. d.label .. ' sigue disponible en ' .. d.remaining .. '.') or ('clave de ' .. d.label .. ' borrada de este equipo.'))
                end)
            end
        end)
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
    ui.select(items, { prompt = 'Clave del proveedor de IA', format_item = etiqueta }, function(item)
        M[item.id](buf)
    end)
end

--- Cambia la dirección de la API del proveedor activo en ESTE equipo (por ejemplo, dónde escucha tu Ollama).
local function endpoint_set(ctx, cb)
    proveedores(ctx, function(_, p)
        ui.input({ prompt = 'Dirección de la API de ' .. p.label .. ' (vacío = ' .. (p.defaultBase or 'sin dirección') .. '): ', default = p.savedBase or '' }, function(v)
            if v == nil then
                return
            end
            cli.run('ai-endpoint-set', { file = ctx.file, provider = p.id, base = vim.trim(v) }, function(err, r)
                if err then
                    return fail(err)
                end
                notify(r.base and ('dirección de ' .. p.label .. ' guardada en este equipo: ' .. r.base) or (p.label .. ' vuelve a su dirección de siempre.'))
                if cb then
                    cb()
                end
            end)
        end)
    end)
end

function M.endpoint(buf)
    con_nota(buf, function(ctx)
        endpoint_set(ctx, nil)
    end)
end

--- Elige el proveedor de IA (se guarda en la bóveda: lo comparten Neovim y Obsidian). Cada proveedor recuerda su modelo.
function M.provider(buf)
    con_nota(buf, function(ctx)
        proveedores(ctx, function(d)
            -- el activo primero y el resto en su orden de siempre (table.sort no es estable)
            local lista = {}
            for _, p in ipairs(d.providers) do
                if p.id == d.current then
                    table.insert(lista, p)
                end
            end
            for _, p in ipairs(d.providers) do
                if p.id ~= d.current then
                    table.insert(lista, p)
                end
            end
            ui.select(lista, {
                prompt = 'Proveedor de IA para las flashcards',
                format_item = function(p)
                    local clave = p.hasKey and ' · clave guardada' or (p.key == 'required' and ' · necesita clave' or '')
                    return (p.id == d.current and '★ ' or '  ') .. p.label .. ' · ' .. p.hint .. clave
                end,
            }, function(p)
                cli.run('config-set', { file = ctx.file, aiProvider = p.id }, function(err)
                    if err then
                        return fail(err)
                    end
                    notify('proveedor ' .. p.label .. '.')
                    if not p.base then
                        notify(p.label .. ' necesita la dirección de su API.', WARN)
                        endpoint_set(ctx, nil)
                    end
                end)
            end)
        end)
    end)
end

-- ---------------------------------------------------------------- Anki

--- Texto corto con lo que hizo el puente con Anki.
local function resumen_anki(d)
    local partes = {}
    if d.added > 0 then
        partes[#partes + 1] = d.added .. (d.added == 1 and ' nueva' or ' nuevas')
    end
    if d.updated > 0 then
        partes[#partes + 1] = d.updated .. (d.updated == 1 and ' actualizada' or ' actualizadas')
    end
    if d.unchanged > 0 then
        partes[#partes + 1] = d.unchanged .. ' sin cambios'
    end
    if #partes == 0 then
        partes[1] = 'no hay tarjetas en la bóveda'
    end
    return table.concat(partes, ', ') .. (d.synced and ' · sincronizado con AnkiWeb' or ' · sin sincronizar con AnkiWeb')
end

local enviar_a_anki

--- Hace falta sustituir la colección de un lado por la del otro: se pregunta, nunca se hace sola.
local function preguntar_completa(ctx, direccion)
    local items = {}
    if direccion == 'upload' or direccion == 'choose' then
        items[#items + 1] = { id = 'upload', label = 'Subir mi colección local a AnkiWeb (reemplaza lo que hay en AnkiWeb)' }
    end
    if direccion == 'download' or direccion == 'choose' then
        items[#items + 1] = { id = 'download', label = 'Bajar la colección de AnkiWeb (reemplaza la local)' }
    end
    items[#items + 1] = { id = 'no', label = 'Ahora no' }
    ui.select(items, { prompt = 'AnkiWeb pide una sincronización completa', format_item = etiqueta }, function(item)
        if item and item.id ~= 'no' then
            enviar_a_anki(ctx, item.id)
        end
    end)
end

enviar_a_anki = function(ctx, completa)
    notify('Enviando las flashcards de la bóveda a Anki…', INFO)
    cli.run('anki-sync', { file = ctx.file, fullSync = completa }, function(err, d)
        if err then
            return fail(err)
        end
        local nivel = INFO
        local texto = resumen_anki(d)
        if d.needsFullSync then
            notify('Las tarjetas están en la colección local, pero AnkiWeb pide una sincronización completa.', WARN)
            return preguntar_completa(ctx, d.needsFullSync)
        end
        if #(d.failed or {}) > 0 then
            nivel = WARN
            texto = texto .. '\nCon problemas: ' .. #d.failed .. ' (' .. (d.failed[1].message or '') .. ')'
        end
        if #(d.missingImages or {}) > 0 then
            nivel = WARN
            texto = texto .. '\nImágenes que no se encontraron: ' .. table.concat(d.missingImages, ', ')
        end
        notify(texto, nivel)
    end, { timeout = ESPERA_ANKI })
end

--- Envía a Anki las tarjetas de TODA la bóveda de la nota abierta (las crea, actualiza las que cambiaron y sincroniza).
function M.anki(buf)
    con_nota(buf, function(ctx)
        enviar_a_anki(ctx, nil)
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
                { id = 'deck', label = 'Mazo de Anki de esta nota (elegir o crear)…' },
                { id = 'anki', label = 'Enviar las flashcards de la bóveda a Anki' },
                { id = 'settings', label = 'Ajustes: proveedor y modelo de IA, cantidad y tipos…' },
                { id = 'key', label = 'Clave del proveedor de IA…' },
                { id = 'endpoint', label = 'Dirección de la API (servidores locales)…' },
            }
            ui.select(items, { prompt = 'Flashcards con IA', format_item = etiqueta }, function(item)
                M[item.id](ctx.buf)
            end)
        end)
    end)
end

local SUBCOMANDOS = { 'generate', 'deck', 'provider', 'model', 'random', 'anki', 'settings', 'key', 'endpoint', 'status' }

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
