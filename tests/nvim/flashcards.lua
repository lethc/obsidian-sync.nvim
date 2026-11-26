-- Pruebas de las flashcards con IA en Neovim:  nvim --headless -u NONE -l tests/nvim/flashcards.lua
--
-- Usan un servidor falso de OpenRouter (otro proceso) y el CLI real de Node. No gastan saldo ni tocan ninguna
-- cuenta ni el llavero del usuario: el PATH de las pruebas no contiene secret-tool.

local repo = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h')
vim.opt.rtp:prepend(repo)
vim.cmd('filetype plugin on')
vim.cmd('runtime plugin/obsidian_sync.lua')

local node = vim.fn.exepath('node')
assert(node ~= '', 'hace falta node para estas pruebas')

local sync = require('obsidian_sync')
local fc = require('obsidian_sync.flashcards')
local ui = require('obsidian_sync.ticktick.ui')
local pick = require('obsidian_sync.ticktick.pick')

-- ---------------------------------------------------------------- entorno

local base = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(base .. '/bin', 'p')
vim.fn.mkdir(base .. '/runtime', 'p', '0700')
vim.fn.mkdir(base .. '/estado', 'p')
vim.env.XDG_RUNTIME_DIR = base .. '/runtime'
vim.env.XDG_STATE_HOME = base .. '/estado'
vim.env.PATH = base .. '/bin' -- sin secret-tool: nunca se toca el llavero real
vim.env.HOME = base

local KEY = 'sk-or-neovim-123456'
local info_path = base .. '/mock.json'
vim.system({ 'sh', '-c', string.format('%s %s > %s', vim.fn.shellescape(node), vim.fn.shellescape(repo .. '/tests/support/mock-openrouter.mjs'), vim.fn.shellescape(info_path)) },
    { env = { MOCK_KEY = KEY, PATH = '/usr/bin:/bin' }, stdin = true })
assert(vim.wait(10000, function() return vim.fn.filereadable(info_path) == 1 and #vim.fn.readfile(info_path) > 0 end, 50), 'el servidor falso no arrancó')
local mock = vim.json.decode(vim.fn.readfile(info_path)[1])
vim.env.OPENROUTER_BASE_URL = mock.url

--- Un servidor falso de otro proveedor (otro proceso). Devuelve su dirección y cómo ver sus peticiones.
local function arrancar_proveedor(style, key, nombre)
    local info = base .. '/' .. nombre .. '.json'
    vim.system({ 'sh', '-c', string.format('%s %s > %s', vim.fn.shellescape(node), vim.fn.shellescape(repo .. '/tests/support/mock-provider.mjs'), vim.fn.shellescape(info)) },
        { env = { MOCK_STYLE = style, MOCK_KEY = key or 'none', PATH = '/usr/bin:/bin' }, stdin = true })
    assert(vim.wait(10000, function() return vim.fn.filereadable(info) == 1 and #vim.fn.readfile(info) > 0 end, 50), 'el servidor falso de ' .. nombre .. ' no arrancó')
    local url = vim.json.decode(vim.fn.readfile(info)[1]).url
    local function pedir(metodo, ruta)
        local r = vim.system({ 'curl', '-s', '-X', metodo, url:gsub('/v1$', '') .. ruta }, { text = true, env = { PATH = '/usr/bin:/bin' } }):wait()
        local ok, d = pcall(vim.json.decode, r.stdout or '')
        return ok and d or {}
    end
    return { url = url, peticiones = function() return pedir('GET', '/__test/requests') end, reset = function() pedir('POST', '/__test/reset') end }
end
local CLAVE_CLAUDE = 'sk-ant-neovim-123456'
local claude = arrancar_proveedor('anthropic', CLAVE_CLAUDE, 'claude')
local local_ia = arrancar_proveedor('openai', nil, 'ollama')
vim.env.ANTHROPIC_BASE_URL = claude.url
vim.env.OLLAMA_BASE_URL = local_ia.url

local function http(metodo, ruta, cuerpo)
    local args = { 'curl', '-s', '-X', metodo, mock.url:gsub('/api/v1$', '') .. ruta }
    if cuerpo then
        vim.list_extend(args, { '-H', 'Content-Type: application/json', '-d', vim.json.encode(cuerpo) })
    end
    local r = vim.system(args, { text = true, env = { PATH = '/usr/bin:/bin' } }):wait()
    local ok, d = pcall(vim.json.decode, r.stdout or '')
    return ok and d or nil
end
local function peticiones()
    return http('GET', '/__test/requests') or {}
end
local function chats()
    return vim.tbl_filter(function(p) return p.path:find('/chat/completions', 1, true) end, peticiones())
end
local function respuesta_del_modelo(tbl)
    http('POST', '/__test/reply', { content = vim.json.encode(tbl) })
end

local boveda = base .. '/Mi Boveda'
vim.fn.mkdir(boveda .. '/.obsidian', 'p')
local CUERPO = { '---', 'aliases: [Fotosíntesis]', '---', '', '# Fotosíntesis', '', 'La fotosíntesis convierte luz en energía química y ocurre en los cloroplastos.' }
local TARJETAS = {
    cards = {
        { type = 'basic', front = '¿Qué es la fotosíntesis?', back = 'Convertir luz en energía química.' },
        { type = 'cloze', text = 'La fotosíntesis ocurre en los {{c1::cloroplastos}}.' },
    },
}
local function nueva_nota(nombre, lineas)
    local ruta = boveda .. '/' .. nombre
    vim.fn.writefile(lineas or CUERPO, ruta)
    vim.cmd('edit ' .. vim.fn.fnameescape(ruta))
    vim.bo.filetype = 'markdown'
    return ruta
end
local function leer(path)
    return table.concat(vim.fn.readfile(path), '\n')
end
local function config()
    local ruta = boveda .. '/.ticktick/config.json'
    return vim.fn.filereadable(ruta) == 1 and vim.json.decode(leer(ruta)) or {}
end
local function guardar_config(c)
    if c.askOptions == nil then
        c.askOptions = false -- salvo que la prueba pida lo contrario, se genera sin diálogo
    end
    vim.fn.mkdir(boveda .. '/.ticktick', 'p')
    vim.fn.writefile({ vim.json.encode(c) }, boveda .. '/.ticktick/config.json')
end
local function preguntar(si)
    local c = config()
    c.v, c.linkBack = 1, true
    c.askOptions = si
    guardar_config(c)
end

-- ---------------------------------------------------------------- guion de respuestas del usuario

local avisos = {}
local preguntas_sin_respuesta = {}
local guion = {}

local function responder_segun_guion(tipo, prompt, items)
    for i, paso in ipairs(guion) do
        if paso.tipo == tipo and prompt:find(paso.cuando, 1, true) then
            table.remove(guion, i)
            return true, paso.responder(items)
        end
    end
    table.insert(preguntas_sin_respuesta, tipo .. ': ' .. prompt)
    return false
end

ui.select = function(items, opts, on_choice)
    local ok, eleccion = responder_segun_guion('select', opts.prompt or '', items)
    if ok and eleccion ~= nil then
        on_choice(eleccion)
    end
end
local ultimo_input
ui.input = function(opts, cb)
    ultimo_input = opts
    local ok, valor = responder_segun_guion('input', opts.prompt or '')
    if ok and valor ~= nil then
        cb(valor)
    end
end
ui.secret = function(prompt)
    local ok, valor = responder_segun_guion('secret', prompt)
    return ok and valor or nil
end
local revisiones = {}
ui.review = function(items, opts, cb)
    table.insert(revisiones, { items = items, title = opts.title })
    local ok, indices = responder_segun_guion('review', opts.title or '', items)
    if ok and indices ~= nil and #indices > 0 then
        cb(indices)
    end
end
ui.notify = function(mensaje, nivel)
    table.insert(avisos, { mensaje = mensaje, nivel = nivel or vim.log.levels.INFO })
end

local function elegir(parcial)
    return function(items)
        for _, it in ipairs(items) do
            local texto = it.label or it.name or it.title or it.value or ''
            if tostring(texto):find(parcial, 1, true) then
                return it
            end
        end
        error('no hay ninguna opción que contenga «' .. parcial .. '»')
    end
end
local function todas(items)
    local r = {}
    for i = 1, #items do
        table.insert(r, i)
    end
    return r
end

--- El usuario deja los tipos que vienen marcados y pulsa «Continuar».
local function continuar_tipos()
    table.insert(guion, { tipo = 'select', cuando = '¿Qué tipo de tarjetas?', responder = elegir('Continuar') })
end

--- Después de los tipos viene el mazo de Anki: el usuario deja el que se sugiere (va el primero de la lista).
local function continuar_mazo()
    table.insert(guion, { tipo = 'select', cuando = 'Mazo de Anki', responder = function(items) return items[1] end })
end

local function hay_aviso(texto)
    for _, a in ipairs(avisos) do
        if a.mensaje:find(texto, 1, true) then
            return a
        end
    end
end

-- ---------------------------------------------------------------- mini framework

local resultados = { ok = 0, fallos = {} }
local function esperar(ms, cond)
    return vim.wait(ms, cond, 20)
end
local function igual(esperado, real, mensaje)
    if not vim.deep_equal(esperado, real) then
        error(string.format('%s\n  esperado: %s\n  real:     %s', mensaje or 'valores distintos', vim.inspect(esperado), vim.inspect(real)), 0)
    end
end
local function cierto(valor, mensaje)
    if not valor then
        error(mensaje or 'se esperaba un valor verdadero', 0)
    end
end

local function prueba(nombre, fn)
    vim.cmd('silent! %bwipeout!')
    avisos, preguntas_sin_respuesta, guion, revisiones = {}, {}, {}, {}
    vim.env.OPENROUTER_API_KEY = KEY
    vim.env.ANTHROPIC_API_KEY = nil
    claude.reset()
    local_ia.reset()
    vim.fn.delete(base .. '/estado', 'rf')
    vim.fn.mkdir(base .. '/estado', 'p')
    vim.fn.delete(boveda .. '/.ticktick', 'rf')
    http('POST', '/__test/reset')
    -- Por defecto las pruebas generan sin diálogo; las que prueban las preguntas lo activan con preguntar(true)
    guardar_config({ v = 1, linkBack = true })
    sync.setup({ bundles = false, ticktick = { picker = 'builtin', node = node, keymap = false }, flashcards = { keymap = '<leader>nf' }, autosave = { enabled = true, debounce_ms = 60 } })
    pick.preferred = 'builtin'
    local ok, err = pcall(fn)
    if ok and #preguntas_sin_respuesta > 0 then
        ok, err = false, 'preguntas sin respuesta en el guion: ' .. table.concat(preguntas_sin_respuesta, ' | ')
    end
    if ok then
        resultados.ok = resultados.ok + 1
        print('✔ ' .. nombre)
    else
        table.insert(resultados.fallos, nombre)
        print('✖ ' .. nombre .. '\n    ' .. tostring(err):gsub('\n', '\n    '))
        for _, a in ipairs(avisos) do
            print('    aviso: ' .. a.mensaje)
        end
    end
    sync.disable()
end

local function buffer_texto()
    return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
end

-- ---------------------------------------------------------------- pruebas

prueba('el atajo y el comando :Flashcards están definidos', function()
    local mapa = vim.fn.maparg('<leader>nf', 'n', false, true)
    cierto(mapa.callback ~= nil, 'debe haber un atajo <leader>nf')
    cierto(mapa.desc:find('Flashcards', 1, true))
    cierto(vim.fn.exists(':Flashcards') == 2)
end)

prueba('el menú rápido solo ofrece generar, Anki, ajustes, clave y dirección; proveedor y modelo están en los ajustes', function()
    nueva_nota('Menu.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande' })
    local opciones
    table.insert(guion, { tipo = 'select', cuando = 'Flashcards con IA', responder = function(items)
        opciones = vim.tbl_map(function(i) return i.id .. ':' .. i.label end, items)
    end })
    fc.menu()
    cierto(esperar(10000, function() return opciones ~= nil end))
    igual({ 'generate', 'deck', 'anki', 'settings', 'key', 'endpoint' }, vim.tbl_map(function(o) return o:match('^[^:]+') end, opciones))

    local ajustes
    table.insert(guion, { tipo = 'select', cuando = 'Flashcards — ajustes', responder = function(items)
        ajustes = vim.tbl_map(function(i) return i.id .. ':' .. i.label end, items)
    end })
    fc.settings()
    cierto(esperar(10000, function() return ajustes ~= nil end))
    igual({ 'provider', 'model', 'random', 'ask', 'max', 'types' }, vim.tbl_map(function(o) return o:match('^[^:]+') end, ajustes))
    cierto(ajustes[1]:find('openrouter', 1, true), 'los ajustes dicen cuál es el proveedor actual')
    cierto(ajustes[2]:find('proveedor/modelo-grande', 1, true), 'y cuál es el modelo actual')
end)

prueba('generar: la primera vez pide el modelo, deja revisar y escribe las tarjetas en la nota', function()
    local ruta = nueva_nota('Fotosintesis.md')
    respuesta_del_modelo(TARJETAS)
    table.insert(guion, { tipo = 'select', cuando = 'Modelo de OpenRouter', responder = elegir('Modelo Grande') })
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('añadida') ~= nil end), 'debe confirmar que añadió las tarjetas')

    igual('proveedor/modelo-grande', config().aiModel, 'el modelo elegido queda en la bóveda (compartido con Obsidian)')
    local esperado = table.concat(CUERPO, '\n') .. '\n\n## Flashcards\n\n¿Qué es la fotosíntesis?::Convertir luz en energía química.\nLa fotosíntesis ocurre en los {{c1::cloroplastos}}.'
    igual(esperado, buffer_texto())
    cierto(esperar(3000, function() return leer(ruta) == esperado end), 'el autoguardado dejó la nota en disco')
    cierto(hay_aviso('2 tarjetas añadidas'))

    -- lo que se mostró en la revisión y lo que se envió al modelo
    igual(2, #revisiones[1].items)
    igual('¿Qué es la fotosíntesis?', revisiones[1].items[1].title)
    igual('La fotosíntesis ocurre en los [cloroplastos].', revisiones[1].items[2].title, 'el hueco cloze se ve entre corchetes')
    local enviado = chats()[1]
    igual('Bearer ' .. KEY, enviado.headers.authorization)
    igual('proveedor/modelo-grande', enviado.body.model)
    cierto(not enviado.body.messages[2].content:find('aliases', 1, true), 'el frontmatter no se envía')
end)

prueba('solo se escriben las tarjetas que se marcan', function()
    nueva_nota('Parcial.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande' })
    respuesta_del_modelo(TARJETAS)
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = function() return { 2 } end })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('añadida') ~= nil end))
    cierto(hay_aviso('1 tarjeta añadida'))
    cierto(buffer_texto():find('{{c1::cloroplastos}}', 1, true))
    cierto(not buffer_texto():find('¿Qué es la fotosíntesis?', 1, true))
end)

prueba('cancelar la revisión no toca la nota', function()
    nueva_nota('Cancelar.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande' })
    respuesta_del_modelo(TARJETAS)
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = function() return nil end })
    fc.generate()
    cierto(esperar(15000, function() return #revisiones > 0 end))
    vim.wait(300)
    igual(table.concat(CUERPO, '\n'), buffer_texto())
end)

prueba('regenerar no duplica: lo que ya está aparece desactivado y, si todo está, no pregunta nada', function()
    nueva_nota('Dedupe.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande' })
    respuesta_del_modelo(TARJETAS)
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('añadida') ~= nil end))
    local tras_primera = buffer_texto()

    avisos = {}
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('ya están en la nota') ~= nil end))
    igual(tras_primera, buffer_texto(), 'la nota no cambió')
    igual(1, #revisiones, 'no se abrió otra revisión')

    -- una mezcla: una repetida y una nueva
    avisos = {}
    respuesta_del_modelo({ cards = { TARJETAS.cards[1], { type = 'basic', front = '¿Dónde ocurre?', back = 'En los cloroplastos.' } } })
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = function(items)
        igual(true, items[1].disabled, 'la repetida viene desactivada')
        igual(nil, items[2].disabled)
        return todas(items)
    end })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('añadida') ~= nil end))
    cierto(hay_aviso('1 tarjeta añadida'))
    local _, veces = buffer_texto():gsub('¿Qué es la fotosíntesis%?', '')
    igual(1, veces)
end)

prueba('lo que se escribe mientras se genera se conserva: las tarjetas se añaden sobre la versión más reciente', function()
    nueva_nota('Concurrente.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande' })
    respuesta_del_modelo(TARJETAS)
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = function(items)
        -- mientras el usuario revisaba, siguió escribiendo en la nota
        vim.api.nvim_buf_set_lines(0, -1, -1, false, { '', 'Un párrafo nuevo escrito durante la revisión.' })
        return todas(items)
    end })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('añadida') ~= nil end))
    local t = buffer_texto()
    cierto(t:find('Un párrafo nuevo escrito durante la revisión.', 1, true), 'lo nuevo sigue ahí')
    cierto(t:find('## Flashcards', 1, true))
    cierto(t:find('Un párrafo nuevo', 1, true) < t:find('## Flashcards', 1, true), 'la sección va al final, después de lo nuevo')
end)

prueba('sin clave: ofrece configurarla (sin llavero, pide confirmar el archivo) y continúa solo', function()
    vim.env.OPENROUTER_API_KEY = nil
    nueva_nota('SinClave.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande' })
    respuesta_del_modelo(TARJETAS)
    table.insert(guion, { tipo = 'secret', cuando = 'Clave de API de OpenRouter', responder = function() return KEY end })
    table.insert(guion, { tipo = 'select', cuando = 'No hay llavero', responder = elegir('archivo') })
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(20000, function() return hay_aviso('añadida') ~= nil end), 'tras guardar la clave, generó y escribió')
    cierto(hay_aviso('guardada en un archivo'))
    igual(KEY, vim.trim(leer(base .. '/estado/obsidian-nvim-sync/openrouter-key')))
end)

prueba('una clave equivocada muestra el error y no se guarda', function()
    vim.env.OPENROUTER_API_KEY = nil
    nueva_nota('Equivocada.md')
    table.insert(guion, { tipo = 'secret', cuando = 'Clave de API de OpenRouter', responder = function() return 'clave-equivocada' end })
    fc.key_set()
    cierto(esperar(10000, function() return hay_aviso('rechazó la clave') ~= nil end))
    igual(0, vim.fn.filereadable(base .. '/estado/obsidian-nvim-sync/openrouter-key'))
end)

prueba('los errores del servicio se muestran claros y la nota queda intacta', function()
    nueva_nota('Errores.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande' })
    http('POST', '/__test/fail', { status = 402, times = 1 })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('no hay crédito') ~= nil end))
    igual(table.concat(CUERPO, '\n'), buffer_texto())

    avisos = {}
    http('POST', '/__test/reply', { content = 'No puedo ayudarte con eso.' })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('formato válido') ~= nil end))
    igual(0, #revisiones)
end)

prueba('una nota casi vacía no gasta una llamada al modelo', function()
    nueva_nota('Vacia.md', { '---', 'a: b', '---', 'hola' })
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande' })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('muy poco texto') ~= nil end))
    igual(0, #chats())
end)

prueba('ajustes: el máximo de tarjetas y los tipos se guardan en la bóveda y se envían al modelo', function()
    nueva_nota('Ajustes.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande' })
    table.insert(guion, { tipo = 'select', cuando = 'Flashcards — ajustes', responder = elegir('Cantidad de tarjetas por defecto') })
    table.insert(guion, { tipo = 'input', cuando = 'Cantidad por defecto', responder = function() return '4' end })
    fc.settings()
    cierto(esperar(10000, function() return config().maxCards == 4 end))

    table.insert(guion, { tipo = 'select', cuando = 'Flashcards — ajustes', responder = elegir('Tipos') })
    -- los tipos se marcan uno a uno: se quita «Pregunta y respuesta» y se continúa (queda solo cloze)
    table.insert(guion, { tipo = 'select', cuando = '¿Qué tipo de tarjetas?', responder = elegir('Pregunta y respuesta') })
    continuar_tipos()
    continuar_mazo()
    fc.settings()
    cierto(esperar(10000, function() return config().cardTypes ~= nil and config().cardTypes[1] == 'cloze' end))
    igual({ 'cloze' }, config().cardTypes)
    igual('proveedor/modelo-grande', config().aiModel, 'guardar un ajuste no pisa los demás')

    respuesta_del_modelo(TARJETAS)
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = function(items)
        igual(1, #items, 'solo llegan tarjetas cloze')
        return nil
    end })
    fc.generate()
    cierto(esperar(15000, function() return #revisiones > 0 end))
    local pedido = chats()[1].body.messages[2].content
    cierto(pedido:find('Crea 4 flashcards', 1, true))
    cierto(not pedido:find('"type":"basic"', 1, true))

    table.insert(guion, { tipo = 'select', cuando = 'Flashcards — ajustes', responder = elegir('Cantidad de tarjetas por defecto') })
    table.insert(guion, { tipo = 'input', cuando = 'Cantidad por defecto', responder = function() return '500' end })
    fc.settings()
    cierto(esperar(10000, function() return hay_aviso('entre 1 y 40') ~= nil end))
    igual(4, config().maxCards, 'un valor fuera de rango no se guarda')
end)

-- ---------------------------------------------------------------- cantidad, tema, tipo de nota, imágenes y modelo al azar

local function contenido_del_pedido(n)
    local c = chats()[n or 1].body.messages[2].content
    if type(c) == 'string' then
        return c, {}
    end
    local texto, imagenes = c[1].text, {}
    for _, parte in ipairs(c) do
        if parte.type == 'image_url' then
            table.insert(imagenes, parte.image_url.url)
        end
    end
    return texto, imagenes
end

prueba('generar pregunta cuántas tarjetas y sobre qué tema, y los envía al modelo', function()
    nueva_nota('Pregunta.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande', maxCards = 8, askOptions = true })
    respuesta_del_modelo(TARJETAS)
    local dialogo
    continuar_tipos()
    continuar_mazo()
    table.insert(guion, { tipo = 'input', cuando = '¿Cuántas tarjetas', responder = function() dialogo = ultimo_input.prompt return '3' end })
    table.insert(guion, { tipo = 'input', cuando = 'Tema o instrucciones', responder = function() return '  solo los  cloroplastos ' end })
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('añadida') ~= nil end))
    cierto(dialogo:find('nota de texto', 1, true), 'el diálogo dice qué tipo de nota es')
    cierto(dialogo:find('1-40', 1, true))
    local pedido = contenido_del_pedido()
    cierto(pedido:find('Crea 3 flashcards', 1, true), 'la cantidad elegida')
    cierto(pedido:find('«solo los cloroplastos»', 1, true), 'el tema, limpio')
    igual(1, #chats())
end)

prueba('la cantidad propuesta es la de los ajustes y vacío usa toda la nota', function()
    nueva_nota('Vacios.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande', maxCards = 7, askOptions = true })
    respuesta_del_modelo(TARJETAS)
    local propuesta
    continuar_tipos()
    continuar_mazo()
    table.insert(guion, { tipo = 'input', cuando = '¿Cuántas tarjetas', responder = function() propuesta = ultimo_input.default return '' end })
    table.insert(guion, { tipo = 'input', cuando = 'Tema o instrucciones', responder = function() return '' end })
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('añadida') ~= nil end))
    igual('7', propuesta, 'se propone la cantidad por defecto')
    local pedido = contenido_del_pedido()
    cierto(pedido:find('Crea 7 flashcards', 1, true))
    cierto(not pedido:find('Tema pedido', 1, true), 'sin tema no se menciona')
end)

prueba('una cantidad inválida o cancelar en cualquier pregunta no llama al modelo ni toca la nota', function()
    local ruta = nueva_nota('Cancelar.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande', askOptions = true })
    continuar_tipos()
    continuar_mazo()
    table.insert(guion, { tipo = 'input', cuando = '¿Cuántas tarjetas', responder = function() return 'muchas' end })
    fc.generate()
    cierto(esperar(10000, function() return hay_aviso('entre 1 y 40') ~= nil end))
    avisos = {}
    continuar_tipos()
    continuar_mazo()
    table.insert(guion, { tipo = 'input', cuando = '¿Cuántas tarjetas', responder = function() return '41' end })
    fc.generate()
    cierto(esperar(10000, function() return hay_aviso('entre 1 y 40') ~= nil end))
    -- cancelar la cantidad y cancelar el tema (el guion responde nil)
    continuar_tipos()
    continuar_mazo()
    table.insert(guion, { tipo = 'input', cuando = '¿Cuántas tarjetas', responder = function() return nil end })
    fc.generate()
    continuar_tipos()
    continuar_mazo()
    table.insert(guion, { tipo = 'input', cuando = '¿Cuántas tarjetas', responder = function() return '5' end })
    table.insert(guion, { tipo = 'input', cuando = 'Tema o instrucciones', responder = function() return nil end })
    fc.generate()
    vim.wait(800)
    igual(0, #chats(), 'no se gastó ninguna llamada')
    igual(table.concat(CUERPO, '\n'), leer(ruta))
end)

prueba('si el tema no está en la nota, lo dice en vez de quedarse callado', function()
    nueva_nota('SinTema.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande', askOptions = true })
    respuesta_del_modelo({ cards = {} })
    continuar_tipos()
    continuar_mazo()
    table.insert(guion, { tipo = 'input', cuando = '¿Cuántas tarjetas', responder = function() return '4' end })
    table.insert(guion, { tipo = 'input', cuando = 'Tema o instrucciones', responder = function() return 'la guerra fría' end })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('no encontró nada sobre «la guerra fría»') ~= nil end))
end)

prueba('desde los ajustes se activa o desactiva preguntar antes de generar', function()
    nueva_nota('Alternar.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande', askOptions = true })
    table.insert(guion, { tipo = 'select', cuando = 'Flashcards — ajustes', responder = function(items)
        local item = items[4]
        cierto(item.id == 'ask' and item.label:find('sí', 1, true), 'muestra el estado actual')
        return item
    end })
    fc.settings()
    cierto(esperar(10000, function() return config().askOptions == false end))
    igual('proveedor/modelo-grande', config().aiModel, 'no pisa los demás ajustes')
    -- sin preguntar: genera directo
    respuesta_del_modelo(TARJETAS)
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('añadida') ~= nil end))
    table.insert(guion, { tipo = 'select', cuando = 'Flashcards — ajustes', responder = function(items)
        local item = items[4]
        cierto(item.id == 'ask' and item.label:find('no', 1, true))
        return item
    end })
    fc.settings()
    cierto(esperar(10000, function() return config().askOptions == true end))
end)

prueba('elegir un modelo gratuito al azar: desde los ajustes y desde la lista de modelos', function()
    nueva_nota('Azar.md')
    table.insert(guion, { tipo = 'select', cuando = 'Flashcards — ajustes', responder = elegir('al azar') })
    fc.settings()
    cierto(esperar(10000, function() return hay_aviso('al azar') ~= nil end))
    igual('vision/gratis-vision:free', config().aiModel, 'es gratuito y admite imágenes')
    cierto(hay_aviso('al azar'), 'dice cuál eligió')
    cierto(hay_aviso('admite imágenes'))

    -- la lista de modelos ofrece la misma opción como primera entrada
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande' })
    local primera
    table.insert(guion, { tipo = 'select', cuando = 'Modelo de OpenRouter', responder = function(items)
        primera = items[1].name
        return items[1]
    end })
    fc.model()
    cierto(esperar(10000, function() return config().aiModel == 'vision/gratis-vision:free' end))
    cierto(primera:find('al azar', 1, true))
end)

prueba('una nota de programación se detecta, se anuncia y se pide como tal', function()
    local ruta = nueva_nota('Python.md', { '# Funciones', '', 'Se define con `def`.', '', '```python', 'def saludar(n):', '    return n', '', 'print(saludar(1))', '```', '', 'Devuelve con `return`.' })
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande', askOptions = true })
    respuesta_del_modelo({ cards = { { type = 'basic', front = '¿Qué hace `return`?', back = 'Devuelve un valor: `return n`' } } })
    local dialogo
    continuar_tipos()
    continuar_mazo()
    table.insert(guion, { tipo = 'input', cuando = '¿Cuántas tarjetas', responder = function() dialogo = ultimo_input.prompt return '2' end })
    table.insert(guion, { tipo = 'input', cuando = 'Tema o instrucciones', responder = function() return '' end })
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('añadida') ~= nil end))
    cierto(dialogo:find('nota de programación (python)', 1, true), 'el diálogo anuncia el tipo y el lenguaje')
    cierto(revisiones[1].title:find('programación', 1, true), 'y la revisión también')
    local pedido = contenido_del_pedido()
    cierto(pedido:find('programación (python)', 1, true))
    cierto(pedido:find('comillas invertidas', 1, true))
    cierto(leer(ruta):find('¿Qué hace `return`?::Devuelve un valor: `return n`', 1, true), 'el código queda en la tarjeta, en una línea')
end)

prueba('las imágenes de la nota se envían al modelo si las admite; si no, avisa y sigue con el texto', function()
    local png = string.char(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a)
    vim.fn.mkdir(boveda .. '/Adjuntos', 'p')
    local f = assert(io.open(boveda .. '/Adjuntos/esquema.png', 'wb'))
    f:write(png)
    f:close()
    local lineas = vim.list_extend(vim.deepcopy(CUERPO), { '', '![[esquema.png]]', '![[perdida.png]]' })
    nueva_nota('Imagenes.md', lineas)
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande' })
    respuesta_del_modelo(TARJETAS)
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = function() return nil end })
    fc.generate()
    cierto(esperar(15000, function() return #revisiones > 0 end))
    local _, imagenes = contenido_del_pedido(1)
    igual({ 'data:image/png;base64,' .. vim.base64.encode(png) }, imagenes, 'solo la imagen que existe')
    cierto(hay_aviso('se enviaron 1 de 2 imágenes'), 'avisa de la que faltaba')
    cierto(revisiones[1].title:find('2 imágenes', 1, true))

    -- con un modelo sin imágenes
    avisos, revisiones = {}, {}
    guardar_config({ v = 1, linkBack = true, aiModel = 'otro/modelo-gratis:free' })
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = function() return nil end })
    fc.generate()
    cierto(esperar(15000, function() return #revisiones > 0 end))
    local texto2, imagenes2 = contenido_del_pedido(2)
    igual({}, imagenes2)
    cierto(texto2:find('[imagen omitida: esquema.png]', 1, true))
    cierto(hay_aviso('no las admite'), 'dice que ese modelo no admite imágenes')
end)

prueba('paquete cifrado de la clave: exportar, borrarla e importarla', function()
    vim.env.OPENROUTER_API_KEY = nil
    nueva_nota('Paquete.md')
    -- se guarda primero la clave en archivo para poder exportarla
    table.insert(guion, { tipo = 'secret', cuando = 'Clave de API de OpenRouter', responder = function() return KEY end })
    table.insert(guion, { tipo = 'select', cuando = 'No hay llavero', responder = elegir('archivo') })
    fc.key_set()
    cierto(esperar(10000, function() return hay_aviso('guardada en') ~= nil end))

    table.insert(guion, { tipo = 'secret', cuando = 'Contraseña del paquete', responder = function() return 'contraseña-larga-123' end })
    table.insert(guion, { tipo = 'secret', cuando = 'Repite la contraseña', responder = function() return 'contraseña-larga-123' end })
    fc.key_export()
    cierto(esperar(15000, function() return hay_aviso('paquete cifrado de la clave de OpenRouter guardado') ~= nil end))
    local paquete = leer(boveda .. '/.ticktick/openrouter-key.enc.json')
    cierto(not paquete:find(KEY, 1, true), 'la clave no está en claro en el paquete')

    vim.fn.delete(base .. '/estado/obsidian-nvim-sync/openrouter-key')
    avisos = {}
    table.insert(guion, { tipo = 'secret', cuando = 'Contraseña del paquete', responder = function() return 'contraseña-larga-123' end })
    table.insert(guion, { tipo = 'select', cuando = 'No hay llavero', responder = elegir('archivo') })
    fc.key_import()
    cierto(esperar(15000, function() return hay_aviso('guardada en') ~= nil end))
    igual(KEY, vim.trim(leer(base .. '/estado/obsidian-nvim-sync/openrouter-key')))
end)

prueba('no actúa sobre ventanas que no son notas Markdown', function()
    vim.cmd('enew')
    fc.generate()
    cierto(hay_aviso('no es un archivo') or hay_aviso('no es una nota'))
    igual(0, #chats())
end)

prueba('la ventana de revisión real: <Space> marca, a/n todas/ninguna, <CR> acepta y q cancela', function()
    local real = vim.deepcopy(package.loaded['obsidian_sync.ticktick.ui'])
    -- el módulo ui está sustituido en estas pruebas: se carga una copia limpia solo para esta función
    package.loaded['obsidian_sync.ticktick.ui'] = nil
    local ui_real = require('obsidian_sync.ticktick.ui')
    package.loaded['obsidian_sync.ticktick.ui'] = real

    local items = { { title = 'Uno', detail = 'detalle' }, { title = 'Dos', disabled = true, disabled_note = 'Ya está' }, { title = 'Tres' } }
    local elegidos
    local win = ui_real.review(items, { title = 'Prueba' }, function(ind) elegidos = ind end)
    local buf = vim.api.nvim_win_get_buf(win)
    local lineas = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    igual('[x] Uno', lineas[1])
    igual('[-] Dos', lineas[4], 'la desactivada no se puede marcar')
    igual('[x] Tres', lineas[7])

    vim.api.nvim_win_set_cursor(win, { 1, 0 })
    vim.api.nvim_feedkeys(vim.keycode('<Space>'), 'x', false) -- desmarca "Uno"
    igual('[ ] Uno', vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1])
    vim.api.nvim_win_set_cursor(win, { 4, 0 })
    vim.api.nvim_feedkeys(vim.keycode('<Space>'), 'x', false) -- sobre la desactivada: no hace nada
    igual('[-] Dos', vim.api.nvim_buf_get_lines(buf, 3, 4, false)[1])
    vim.api.nvim_feedkeys('n', 'x', false) -- ninguna
    vim.api.nvim_feedkeys(vim.keycode('<CR>'), 'x', false) -- con nada marcado no acepta
    cierto(vim.api.nvim_win_is_valid(win) and elegidos == nil, 'no se acepta una selección vacía')
    vim.api.nvim_feedkeys('a', 'x', false) -- todas las activas
    vim.api.nvim_feedkeys(vim.keycode('<CR>'), 'x', false)
    igual({ 1, 3 }, elegidos)
    cierto(not vim.api.nvim_win_is_valid(win), 'la ventana se cierra al aceptar')

    elegidos = nil
    local win2 = ui_real.review(items, {}, function(ind) elegidos = ind end)
    vim.api.nvim_feedkeys('q', 'x', false)
    cierto(not vim.api.nvim_win_is_valid(win2) and elegidos == nil, 'q cancela sin llamar a nadie')
end)


-- ---------------------------------------------------------------- tarjetas con imagen y elección del tipo

local PNG_MIN = string.char(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a)
local function escribir_png(ruta)
    vim.fn.mkdir(vim.fn.fnamemodify(ruta, ':h'), 'p')
    local f = assert(io.open(ruta, 'wb'))
    f:write(PNG_MIN)
    f:close()
end
local OCLUSION = { type = 'occlusion', image = 'esqueleto.png', boxes = { { label = 'Húmero', box = { 612, 330, 700, 356 } }, { label = 'Fémur', box = { 400, 650, 520, 680 } } } }

prueba('antes de generar se elige el tipo: se indica cuáles son de imagen y cuáles solo de texto, y la oclusión llega al modelo', function()
    escribir_png(boveda .. '/esqueleto.png')
    local ruta = nueva_nota('Esqueleto.md', vim.list_extend(vim.deepcopy(CUERPO), { '', '![[esqueleto.png]]' }))
    guardar_config({ v = 1, linkBack = true, aiModel = 'vision/gratis-vision:free', askOptions = true })
    respuesta_del_modelo({ cards = { OCLUSION, TARJETAS.cards[1] } })
    local etiquetas
    table.insert(guion, { tipo = 'select', cuando = '¿Qué tipo de tarjetas?', responder = function(items)
        etiquetas = vim.tbl_map(function(i) return i.label end, items)
        return elegir('Oclusión de imagen')(items)
    end })
    continuar_tipos()
    continuar_mazo()
    table.insert(guion, { tipo = 'input', cuando = '¿Cuántas tarjetas', responder = function() return '3' end })
    table.insert(guion, { tipo = 'input', cuando = 'Tema o instrucciones', responder = function() return '' end })
    local abierto
    local abrir_original = fc.open_preview
    fc.open_preview = function(r) abierto = r end
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(15000, function() return #revisiones > 0 end))

    local function de(nombre)
        for _, l in ipairs(etiquetas) do if l:find(nombre, 1, true) then return l end end
    end
    cierto(de('Pregunta y respuesta'):find('[x]', 1, true) and de('Pregunta y respuesta'):find('solo texto', 1, true))
    cierto(de('Cloze'):find('solo texto', 1, true))
    cierto(de('Pregunta sobre una imagen'):find('[ ]', 1, true) and de('Pregunta sobre una imagen'):find('con imagen', 1, true))
    cierto(de('Oclusión de imagen'):find('con imagen', 1, true))

    local pedido = contenido_del_pedido(1)
    cierto(pedido:find('Tipo "occlusion"', 1, true), 'al modelo se le pide la oclusión')
    cierto(not pedido:find('Tipo "image"', 1, true), 'y no la pregunta sobre imagen, que no se marcó')
    igual(2, #revisiones[1].items, 'oclusión y pregunta')
    cierto(revisiones[1].items[1].title:find('[oclusión de imagen: esqueleto.png] 2 etiquetas', 1, true))
    cierto(revisiones[1].items[1].detail:find('1 Húmero · 2 Fémur', 1, true))

    -- la vista previa se abre en el navegador con los rectángulos
    cierto(esperar(10000, function() return abierto ~= nil end))
    local html = leer(abierto)
    cierto(html:find('left:61.2%', 1, true) and html:find('data:image/png;base64,' .. vim.base64.encode(PNG_MIN), 1, true))

    -- y al guardar, queda la línea de oclusión en la nota
    cierto(esperar(10000, function() return leer(ruta):find('::oclusión:', 1, true) ~= nil end))
    cierto(leer(ruta):find('![[esqueleto.png]]::oclusión: Húmero=612,330,700,356; Fémur=400,650,520,680', 1, true))
    fc.open_preview = abrir_original
end)

prueba('sin imágenes en la nota, los tipos de imagen salen como no disponibles y no se pueden marcar', function()
    nueva_nota('SinImagenes.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'vision/gratis-vision:free', askOptions = true })
    respuesta_del_modelo(TARJETAS)
    local etiquetas
    table.insert(guion, { tipo = 'select', cuando = '¿Qué tipo de tarjetas?', responder = function(items)
        etiquetas = vim.tbl_map(function(i) return i.label end, items)
        return elegir('Oclusión de imagen')(items) -- no debe marcarla
    end })
    continuar_tipos()
    continuar_mazo()
    table.insert(guion, { tipo = 'input', cuando = '¿Cuántas tarjetas', responder = function() return '2' end })
    table.insert(guion, { tipo = 'input', cuando = 'Tema o instrucciones', responder = function() return '' end })
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = function() return nil end })
    fc.generate()
    cierto(esperar(15000, function() return #revisiones > 0 end))
    local function de(nombre)
        for _, l in ipairs(etiquetas) do if l:find(nombre, 1, true) then return l end end
    end
    cierto(de('Oclusión de imagen'):find('[-]', 1, true))
    cierto(de('Oclusión de imagen'):find('no disponible: la nota no tiene imágenes', 1, true))
    cierto(hay_aviso('no disponible'), 'al intentar marcarla avisa')
    local pedido = contenido_del_pedido(1)
    cierto(not pedido:find('occlusion', 1, true))
end)

prueba('sin diálogo, los tipos de imagen de los ajustes se quitan si la nota no tiene imágenes y se avisa', function()
    nueva_nota('SinDialogo.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'vision/gratis-vision:free', cardTypes = { 'basic', 'occlusion' }, askOptions = false })
    respuesta_del_modelo(TARJETAS)
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = function() return nil end })
    fc.generate()
    cierto(esperar(15000, function() return #revisiones > 0 end))
    cierto(hay_aviso('no se crearon tarjetas con imagen'))
    cierto(not contenido_del_pedido(1):find('occlusion', 1, true))

    -- si solo se pidió oclusión, falla con un mensaje claro y no llama al modelo
    avisos, revisiones = {}, {}
    guardar_config({ v = 1, linkBack = true, aiModel = 'vision/gratis-vision:free', cardTypes = { 'occlusion' }, askOptions = false })
    local antes = #chats()
    fc.generate()
    cierto(esperar(10000, function() return hay_aviso('no tiene imágenes') ~= nil end))
    igual(antes, #chats(), 'no se llamó al modelo')
end)

prueba('el modelo ve las tarjetas que la nota ya tiene; si ya cubren todo, el aviso lo dice', function()
    nueva_nota('ConTarjetas.md', { '# Fotosíntesis', '', 'La fotosíntesis convierte luz en energía química y ocurre en los cloroplastos.', '', '## Flashcards', '', '¿Dónde ocurre la fotosíntesis?::En los cloroplastos', 'La luz se convierte en {{c1::energía química}}.' })
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande', cardTypes = { 'basic', 'cloze' }, askOptions = false })
    respuesta_del_modelo({ cards = {} })
    local antes = #chats()
    fc.generate()
    cierto(esperar(15000, function() return hay_aviso('ninguna tarjeta nueva') ~= nil end), 'avisa de que no hay nada nuevo')
    cierto(hay_aviso('ya tiene 2 tarjetas'), 'y de cuántas tiene la nota')
    igual(antes + 1, #chats())
    local pedido = contenido_del_pedido(antes + 1)
    cierto(pedido:find('<tarjetas_existentes>', 1, true), 'el pedido lleva el bloque de tarjetas existentes')
    cierto(pedido:find('¿Dónde ocurre la fotosíntesis? → En los cloroplastos', 1, true))
    cierto(pedido:find('(cloze) La luz se convierte en {{c1::energía química}}.', 1, true))
    cierto(pedido:find('No repitas ninguna', 1, true))
end)

-- ---------------------------------------------------------------- Anki

-- Un «Python» falso: contesta como el puente de Anki sin necesitar Anki. Apunta lo que recibe en anki-entradas.log.
local anki_log = base .. '/anki-entradas.log'
local anki_modo = base .. '/anki-modo'
local falso_python = base .. '/bin/python-falso'
vim.fn.writefile({
    '#!/bin/sh',
    'case "$*" in *"import anki"*) exit 0;; esac',
    'entrada=$(/bin/cat)',
    'echo "$entrada" >> ' .. anki_log,
    'modo=$(/bin/cat ' .. anki_modo .. ' 2>/dev/null)',
    'if [ "$modo" = locked ]; then',
    '  echo \'{"ok":false,"error":{"kind":"locked","message":"Anki está abierto: ciérralo."}}\'',
    'else',
    '  case "$entrada" in',
    '    *\'"fullSync":"upload"\'*) echo \'{"ok":true,"data":{"added":0,"updated":0,"unchanged":2,"failed":[],"synced":true,"needsFullSync":null,"fullSync":"upload"}}\';;',
    '    *) echo \'{"ok":true,"data":{"added":2,"updated":0,"unchanged":0,"failed":[],"synced":false,"needsFullSync":"upload"}}\';;',
    '  esac',
    'fi',
}, falso_python)
vim.fn.setfperm(falso_python, 'rwxr-xr-x')

prueba('Anki: envía las tarjetas de la bóveda y, si AnkiWeb pide una sincronización completa, pregunta antes de hacerla', function()
    vim.env.ANKI_PYTHON = falso_python
    vim.fn.delete(anki_log)
    vim.fn.delete(anki_modo)
    nueva_nota('ParaAnki.md', { '# Anki', '', '## Flashcards', '', 'P::R', 'Q::A' })
    table.insert(guion, { tipo = 'select', cuando = 'AnkiWeb pide una sincronización completa', responder = elegir('Subir') })
    vim.cmd('Flashcards anki')
    cierto(esperar(20000, function() return hay_aviso('sincronizado con AnkiWeb') ~= nil end), 'termina sincronizado')
    cierto(hay_aviso('pide una sincronización completa'), 'avisó de por qué preguntaba')
    local entradas = vim.fn.readfile(anki_log)
    igual(2, #entradas, 'primero sin permiso, luego con él')
    cierto(not entradas[1]:find('fullSync', 1, true), 'la primera vez no pide sustituir nada')
    cierto(entradas[2]:find('"fullSync":"upload"', 1, true))
    cierto(entradas[1]:find('"type":"basic"', 1, true), 'lleva las tarjetas de la nota')
end)

prueba('Anki: si el usuario dice «Ahora no» no se sustituye nada; si Anki está abierto, lo dice', function()
    vim.env.ANKI_PYTHON = falso_python
    vim.fn.delete(anki_log)
    nueva_nota('ParaAnki2.md', { '# Anki', '', '## Flashcards', '', 'P::R' })
    table.insert(guion, { tipo = 'select', cuando = 'AnkiWeb pide una sincronización completa', responder = elegir('Ahora no') })
    fc.anki()
    cierto(esperar(20000, function() return hay_aviso('pide una sincronización completa') ~= nil end))
    vim.wait(500)
    igual(1, #vim.fn.readfile(anki_log), 'no hubo segunda llamada')

    vim.fn.writefile({ 'locked' }, anki_modo)
    avisos = {}
    fc.anki()
    cierto(esperar(20000, function() return hay_aviso('Anki está abierto') ~= nil end))
    vim.fn.delete(anki_modo)
end)

prueba('Anki: el menú lo ofrece y el comando lo conoce', function()
    nueva_nota('ParaAnki3.md')
    cierto(vim.tbl_contains(fc.subcommands, 'anki'))
    table.insert(guion, { tipo = 'select', cuando = 'Flashcards con IA', responder = function(items)
        local hay = false
        for _, i in ipairs(items) do hay = hay or i.label:find('Anki', 1, true) ~= nil end
        cierto(hay, 'el menú ofrece enviar a Anki')
        return nil
    end })
    fc.menu()
    cierto(esperar(10000, function() return #guion == 0 end))
end)


-- ---------------------------------------------------------------- varios proveedores

local function mensajes_de(lista)
    return vim.tbl_map(function(a) return a.mensaje end, lista)
end

prueba('elegir proveedor: lista los ocho, se guarda en la bóveda y el menú se adapta (sin «al azar» fuera de OpenRouter)', function()
    nueva_nota('Proveedor.md')
    guardar_config({ v = 1, linkBack = true, aiModel = 'proveedor/modelo-grande' })
    local lista
    table.insert(guion, { tipo = 'select', cuando = 'Proveedor de IA para las flashcards', responder = function(items)
        lista = vim.tbl_map(function(p) return p.id end, items)
        return elegir('Anthropic')(items)
    end })
    fc.provider()
    cierto(esperar(10000, function() return config().aiProvider == 'anthropic' end), 'el proveedor queda en la bóveda (compartido con Obsidian)')
    igual({ 'openrouter', 'openai', 'anthropic', 'deepseek', 'moonshot', 'ollama', 'lmstudio', 'custom' }, lista, 'el activo va primero y el resto en su orden')
    igual(nil, config().aiModel, 'el modelo de OpenRouter no se arrastra a Claude')
    igual('proveedor/modelo-grande', config().aiModels.openrouter, 'pero se recuerda para cuando se vuelva')

    local opciones
    table.insert(guion, { tipo = 'select', cuando = 'Flashcards con IA', responder = function(items) opciones = vim.tbl_map(function(i) return i.id .. ':' .. i.label end, items) end })
    fc.menu()
    cierto(esperar(10000, function() return opciones ~= nil end))
    igual({ 'generate', 'deck', 'anki', 'settings', 'key', 'endpoint' }, vim.tbl_map(function(o) return o:match('^[^:]+') end, opciones))

    local ajustes
    table.insert(guion, { tipo = 'select', cuando = 'Flashcards — ajustes', responder = function(items) ajustes = vim.tbl_map(function(i) return i.id .. ':' .. i.label end, items) end })
    fc.settings()
    cierto(esperar(10000, function() return ajustes ~= nil end))
    igual({ 'provider', 'model', 'ask', 'max', 'types' }, vim.tbl_map(function(o) return o:match('^[^:]+') end, ajustes), 'sin «al azar» fuera de OpenRouter')
    cierto(ajustes[1]:find('anthropic', 1, true))
end)

prueba('generar con Claude: pide la clave de Anthropic, la guarda y habla con su API (x-api-key y /messages)', function()
    nueva_nota('ConClaude.md')
    guardar_config({ v = 1, linkBack = true, aiProvider = 'anthropic', aiModel = 'claude-prueba-1' })
    table.insert(guion, { tipo = 'secret', cuando = 'Clave de API de Anthropic (Claude)', responder = function() return CLAVE_CLAUDE end })
    table.insert(guion, { tipo = 'select', cuando = 'No hay llavero', responder = elegir('archivo') })
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(20000, function() return hay_aviso('añadida') ~= nil end), 'tras guardar la clave, generó y escribió')
    igual(CLAVE_CLAUDE, vim.trim(leer(base .. '/estado/obsidian-nvim-sync/anthropic-key')))
    igual(0, vim.fn.filereadable(base .. '/estado/obsidian-nvim-sync/openrouter-key'), 'cada proveedor guarda su clave aparte')
    local msgs = vim.tbl_filter(function(p) return p.path == '/v1/messages' end, claude.peticiones())
    igual(1, #msgs)
    igual(CLAVE_CLAUDE, msgs[1].headers['x-api-key'])
    cierto(type(msgs[1].body.system) == 'string', 'las instrucciones van aparte, como pide Claude')
    igual(0, #chats(), 'no se habló con OpenRouter')
    cierto(buffer_texto():find('## Flashcards', 1, true))
end)

prueba('un servidor local (Ollama) genera sin pedir ninguna clave', function()
    nueva_nota('Local.md')
    guardar_config({ v = 1, linkBack = true, aiProvider = 'ollama', aiModel = 'modelo-uno' })
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(20000, function() return hay_aviso('añadida') ~= nil end))
    local chat = vim.tbl_filter(function(p) return p.path == '/v1/chat/completions' end, local_ia.peticiones())
    igual(1, #chat)
    igual(nil, chat[1].headers.authorization, 'sin clave no se envía Authorization')
end)

prueba('elegir modelo en un proveedor: ofrece escribir el nombre a mano y no el modelo al azar', function()
    nueva_nota('ModeloLocal.md')
    guardar_config({ v = 1, linkBack = true, aiProvider = 'ollama' })
    local items_vistos
    table.insert(guion, { tipo = 'select', cuando = 'Modelo de Ollama (local)', responder = function(items)
        items_vistos = items
        return elegir('Escribir el nombre')(items)
    end })
    table.insert(guion, { tipo = 'input', cuando = 'Nombre del modelo', responder = function() return 'llama3.2:3b' end })
    fc.model()
    cierto(esperar(10000, function() return config().aiModel == 'llama3.2:3b' end), 'el nombre escrito a mano queda como modelo')
    cierto(items_vistos[1].write, 'primero está escribir el nombre')
    igual(false, vim.tbl_contains(vim.tbl_map(function(i) return i.random == true end, items_vistos), true), 'sin modelo al azar fuera de OpenRouter')
    igual('llama3.2:3b', config().aiModels.ollama)
    -- el modelo al azar solo existe en OpenRouter
    fc.random()
    cierto(esperar(10000, function() return hay_aviso('solo existe en OpenRouter') ~= nil end))
end)

prueba('si el servidor local está apagado, no se queda sin salida: se escribe el nombre del modelo a mano', function()
    nueva_nota('Apagado.md')
    guardar_config({ v = 1, linkBack = true, aiProvider = 'ollama' })
    local viejo = vim.env.OLLAMA_BASE_URL
    vim.env.OLLAMA_BASE_URL = 'http://127.0.0.1:1/v1'
    table.insert(guion, { tipo = 'input', cuando = 'Nombre del modelo', responder = function() return 'qwen2.5vl:7b' end })
    fc.model()
    cierto(esperar(10000, function() return config().aiModel == 'qwen2.5vl:7b' end))
    cierto(hay_aviso('Escribe el nombre a mano'), 'lo explica')
    vim.env.OLLAMA_BASE_URL = viejo
end)

prueba('la dirección de la API se guarda por equipo y solo si es segura; un proveedor sin dirección la pide al elegirlo', function()
    nueva_nota('Direccion.md')
    guardar_config({ v = 1, linkBack = true, aiProvider = 'ollama' })
    local viejo = vim.env.OLLAMA_BASE_URL
    vim.env.OLLAMA_BASE_URL = nil
    table.insert(guion, { tipo = 'input', cuando = 'Dirección de la API de Ollama', responder = function() return 'http://api.ejemplo.com/v1' end })
    fc.endpoint()
    cierto(esperar(10000, function() return hay_aviso('HTTPS') ~= nil end), 'una dirección insegura se rechaza')
    igual(0, vim.fn.filereadable(base .. '/estado/obsidian-nvim-sync/ai-endpoints.json'))

    avisos = {}
    table.insert(guion, { tipo = 'input', cuando = 'Dirección de la API de Ollama', responder = function() return 'http://192.168.1.20:11434/v1' end })
    fc.endpoint()
    cierto(esperar(10000, function() return hay_aviso('guardada en este equipo') ~= nil end))
    igual({ ollama = 'http://192.168.1.20:11434/v1' }, vim.json.decode(leer(base .. '/estado/obsidian-nvim-sync/ai-endpoints.json')))
    -- al volver a abrirla se ve la que había, y vaciarla vuelve a la de siempre
    avisos = {}
    table.insert(guion, { tipo = 'input', cuando = 'Dirección de la API de Ollama', responder = function() return '' end })
    fc.endpoint()
    cierto(esperar(10000, function() return hay_aviso('vuelve a su dirección de siempre') ~= nil end))
    igual('http://192.168.1.20:11434/v1', ultimo_input.default, 'al cambiarla, se ve la que había')
    igual({}, vim.json.decode(leer(base .. '/estado/obsidian-nvim-sync/ai-endpoints.json')))
    vim.env.OLLAMA_BASE_URL = viejo
end)

prueba('el paquete cifrado de la clave es del proveedor activo y se importa con el proveedor del aviso', function()
    nueva_nota('PaqueteClaude.md')
    guardar_config({ v = 1, linkBack = true, aiProvider = 'anthropic', aiModel = 'claude-prueba-1' })
    vim.env.ANTHROPIC_API_KEY = CLAVE_CLAUDE
    table.insert(guion, { tipo = 'secret', cuando = 'Contraseña del paquete', responder = function() return 'abcd' end })
    table.insert(guion, { tipo = 'secret', cuando = 'Repite la contraseña', responder = function() return 'abcd' end })
    fc.key_export()
    cierto(esperar(15000, function() return hay_aviso('paquete cifrado de la clave de Anthropic (Claude)') ~= nil end))
    cierto(vim.fn.filereadable(boveda .. '/.ticktick/anthropic-key.enc.json') == 1, 'el paquete es de Claude, no el de OpenRouter')
    igual(0, vim.fn.filereadable(boveda .. '/.ticktick/openrouter-key.enc.json'))

    vim.env.ANTHROPIC_API_KEY = nil
    avisos = {}
    -- el aviso de paquetes nuevos importa con el proveedor del paquete aunque el activo sea otro
    guardar_config({ v = 1, linkBack = true, aiProvider = 'openrouter' })
    table.insert(guion, { tipo = 'secret', cuando = 'Contraseña del paquete', responder = function() return 'abcd' end })
    table.insert(guion, { tipo = 'select', cuando = 'No hay llavero', responder = elegir('archivo') })
    fc.key_import(nil, 'anthropic')
    cierto(esperar(15000, function() return hay_aviso('guardada en un archivo') ~= nil end))
    igual(CLAVE_CLAUDE, vim.trim(leer(base .. '/estado/obsidian-nvim-sync/anthropic-key')))
end)

-- ---------------------------------------------------------------- mazos de Anki

prueba('el mazo de Anki se elige o se crea ANTES de generar y la nota queda asociada a él junto con las tarjetas', function()
    local ruta = nueva_nota('Java.md')
    guardar_config({ v = 1, linkBack = true, askOptions = true, aiModel = 'proveedor/modelo-uno' })
    respuesta_del_modelo(TARJETAS)
    continuar_tipos()
    local etiquetas = {}
    table.insert(guion, { tipo = 'select', cuando = 'Mazo de Anki', responder = function(items)
        igual(0, #chats(), 'el mazo se pregunta antes de pedir nada al modelo')
        for _, it in ipairs(items) do table.insert(etiquetas, it.label) end
        return elegir('Crear un mazo nuevo')(items)
    end })
    -- un nombre inválido no vale: se avisa y se vuelve a pedir
    table.insert(guion, { tipo = 'input', cuando = 'Nombre del mazo nuevo', responder = function() return 'Mal::::Nombre' end })
    table.insert(guion, { tipo = 'input', cuando = 'Nombre del mazo nuevo', responder = function() return '  Programación :: Java ' end })
    table.insert(guion, { tipo = 'input', cuando = '¿Cuántas tarjetas?', responder = function(_) return '' end })
    table.insert(guion, { tipo = 'input', cuando = 'Tema o instrucciones', responder = function() return '' end })
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(20000, function() return hay_aviso('añadidas a la sección') ~= nil end), vim.inspect(avisos) .. vim.inspect(preguntas_sin_respuesta))
    igual('Obsidian  (sugerido)', etiquetas[1], 'el mazo por defecto va primero')
    igual('＋ Crear un mazo nuevo…', etiquetas[#etiquetas])
    cierto(hay_aviso('no es válido'), 'un nombre inválido se explica')
    cierto(hay_aviso('Irán al mazo «Programación::Java» de Anki'), vim.inspect(avisos))
    local nota = leer(ruta)
    cierto(nota:find('anki-deck: "Programación::Java"', 1, true), nota)
    cierto(nota:find('## Flashcards', 1, true) and nota:find('¿Qué es la fotosíntesis?::', 1, true), nota)
    igual({ 'Programación::Java' }, config().ankiDecks, 'el mazo nuevo queda por crear')
    igual('Programación::Java', config().ankiLastDeck)
    cierto(not (nota:find('\n---\n', 1, true) == nil), 'el frontmatter sigue cerrado')
end)

prueba('la próxima vez el mazo de la nota va marcado de entrada, y se puede elegir otro de la lista', function()
    local ruta = nueva_nota('Otra.md', { '---', 'aliases: [Otra]', 'anki-deck: "Historia"', '---', '', '# Otra', '', 'La fotosíntesis convierte luz en energía química.' })
    guardar_config({ v = 1, linkBack = true, askOptions = true, aiModel = 'proveedor/modelo-uno', ankiDecks = { 'Física', 'Historia' }, ankiLastDeck = 'Física' })
    respuesta_del_modelo(TARJETAS)
    continuar_tipos()
    local primero
    table.insert(guion, { tipo = 'select', cuando = 'Mazo de Anki', responder = function(items)
        primero = items[1].label
        return elegir('Física')(items)
    end })
    table.insert(guion, { tipo = 'input', cuando = '¿Cuántas tarjetas?', responder = function() return '' end })
    table.insert(guion, { tipo = 'input', cuando = 'Tema o instrucciones', responder = function() return '' end })
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(20000, function() return hay_aviso('añadidas a la sección') ~= nil end), vim.inspect(avisos))
    cierto(primero:find('Historia', 1, true) and primero:find('mazo actual de la nota', 1, true), primero)
    local nota = leer(ruta)
    cierto(nota:find('anki-deck: "Física"', 1, true) and not nota:find('Historia', 1, true), 'se reemplazó el mazo de la nota: ' .. nota)
    igual('Física', config().ankiLastDeck)
end)

prueba('sin diálogo (askOptions desactivado) la nota conserva su mazo y no se pregunta por él', function()
    local ruta = nueva_nota('Fija.md', { '---', 'anki-deck: "Historia"', '---', '', '# Fija', '', 'Texto de la nota con algo que estudiar.' })
    guardar_config({ v = 1, linkBack = true, askOptions = false, aiModel = 'proveedor/modelo-uno' })
    respuesta_del_modelo(TARJETAS)
    table.insert(guion, { tipo = 'review', cuando = 'Flashcards propuestas', responder = todas })
    fc.generate()
    cierto(esperar(20000, function() return hay_aviso('añadidas a la sección') ~= nil end), vim.inspect(avisos))
    cierto(leer(ruta):find('anki-deck: "Historia"', 1, true))
    igual({}, preguntas_sin_respuesta)
end)

prueba(':Flashcards deck asocia la nota a un mazo (elegido o nuevo) y lo quita', function()
    local ruta = nueva_nota('Sola.md')
    guardar_config({ v = 1, linkBack = true, ankiDecks = { 'Arte' } })
    local opciones
    table.insert(guion, { tipo = 'select', cuando = 'Mazo de Anki', responder = function(items)
        opciones = vim.tbl_map(function(i) return i.label end, items)
        return elegir('Arte')(items)
    end })
    fc.command({ fargs = { 'deck' } })
    cierto(esperar(15000, function() return leer(ruta):find('anki-deck: "Arte"', 1, true) ~= nil end), vim.inspect(avisos))
    cierto(hay_aviso('mazo «Arte»'))
    cierto(not vim.tbl_contains(vim.tbl_map(function(o) return o:sub(1, 5) end, opciones), 'Quitar'), 'sin mazo previo no se ofrece quitarlo')

    -- ahora tiene uno: se ofrece quitarlo
    vim.cmd('edit!')
    avisos = {}
    table.insert(guion, { tipo = 'select', cuando = 'Mazo de Anki', responder = function(items)
        cierto(vim.tbl_contains(vim.tbl_map(function(i) return i.id end, items), 'quitar'), 'con mazo previo se ofrece quitarlo')
        return elegir('Quitar el mazo')(items)
    end })
    fc.deck()
    cierto(esperar(15000, function() return leer(ruta):find('anki-deck', 1, true) == nil end), leer(ruta))
    cierto(hay_aviso('ya no tiene mazo'))
    igual(table.concat(CUERPO, '\n'), leer(ruta), 'la nota queda exactamente como estaba (sin frontmatter vacío ni cambios)')
end)

-- ---------------------------------------------------------------- resumen

print(string.format('\n%d pruebas correctas, %d con fallos', resultados.ok, #resultados.fallos))
if #resultados.fallos > 0 then
    for _, n in ipairs(resultados.fallos) do
        print('  ✖ ' .. n)
    end
    vim.cmd('cquit 1')
end
vim.cmd('quit')
