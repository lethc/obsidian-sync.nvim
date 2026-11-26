-- Pruebas de la integración con TickTick en Neovim:  nvim --headless -u NONE -l tests/nvim/ticktick.lua
--
-- Usan un servidor falso de TickTick (otro proceso) y el CLI real de Node. No tocan ninguna cuenta ni el
-- llavero del usuario: el PATH de las pruebas no contiene secret-tool.

local uv = vim.uv or vim.loop
local repo = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h')
vim.opt.rtp:prepend(repo)
vim.cmd('filetype plugin on')
vim.cmd('runtime plugin/obsidian_sync.lua')

local node = vim.fn.exepath('node')
assert(node ~= '', 'hace falta node para estas pruebas')

local sync = require('obsidian_sync')
local tt = require('obsidian_sync.ticktick')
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

local TOKEN = 'tok-neovim-123456'
local mock_job
local mock

-- El servidor escribe su primera línea (la dirección y el token) en un archivo, que sí se puede leer.
-- Se queda vivo mientras su entrada estándar siga abierta: al terminar Neovim se cierra solo.
local info_path = base .. '/mock.json'
mock_job = vim.system({ 'sh', '-c', string.format('%s %s > %s', vim.fn.shellescape(node), vim.fn.shellescape(repo .. '/tests/support/mock-ticktick.mjs'), vim.fn.shellescape(info_path)) },
    { env = { MOCK_TOKEN = TOKEN, PATH = '/usr/bin:/bin' }, stdin = true })
assert(vim.wait(10000, function() return vim.fn.filereadable(info_path) == 1 and #vim.fn.readfile(info_path) > 0 end, 50), 'el servidor falso no arrancó')
mock = vim.json.decode(vim.fn.readfile(info_path)[1])

vim.env.TICKTICK_BASE_URL = mock.url
vim.env.TICKTICK_TOKEN = TOKEN

local function http(metodo, ruta, cuerpo)
    local args = { 'curl', '-s', '-X', metodo, mock.url:gsub('/open/v1$', '') .. ruta }
    if cuerpo then
        vim.list_extend(args, { '-H', 'Content-Type: application/json', '-d', vim.json.encode(cuerpo) })
    end
    local r = vim.system(args, { text = true, env = { PATH = '/usr/bin:/bin' } }):wait()
    local ok, d = pcall(vim.json.decode, r.stdout or '')
    return ok and d or nil
end
local function peticiones()
    return http('GET', '/__test/requests')
end
local function post_a(peticiones_)
    for i = #peticiones_, 1, -1 do
        if peticiones_[i].method == 'POST' and peticiones_[i].path == '/open/v1/task' then
            return peticiones_[i]
        end
    end
end

local boveda = base .. '/Mi Boveda'
vim.fn.mkdir(boveda .. '/.obsidian', 'p')
local LINEAS_NOTA = { '---', 'aliases:', '  - Preparar demo', '---', '', '# Demo', '', 'Contenido que no cambia.' }
local function nueva_nota(nombre, lineas)
    local ruta = boveda .. '/' .. nombre
    vim.fn.writefile(lineas or LINEAS_NOTA, ruta)
    vim.cmd('edit ' .. vim.fn.fnameescape(ruta))
    vim.bo.filetype = 'markdown'
    return ruta
end
local function leer(path)
    return table.concat(vim.fn.readfile(path), '\n')
end

-- ---------------------------------------------------------------- guion de respuestas del usuario

local avisos = {}
local preguntas_sin_respuesta = {}
local guion = {}

--- guion: lista de { tipo = 'select'|'input'|'secret', cuando = 'texto del prompt', responder = fn(items) }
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
ui.input = function(opts, cb)
    local ok, valor = responder_segun_guion('input', opts.prompt or '')
    if ok and valor ~= nil then
        cb(valor)
    end
end
local secret_real = ui.secret
ui.secret = function(prompt)
    local ok, valor = responder_segun_guion('secret', prompt)
    return ok and valor or nil
end
ui.notify = function(mensaje, nivel)
    table.insert(avisos, { mensaje = mensaje, nivel = nivel or vim.log.levels.INFO })
end

local function elegir(etiqueta_parcial)
    return function(items)
        for _, it in ipairs(items) do
            local texto = it.label or it.name or it.title or it.value or ''
            if tostring(texto):find(etiqueta_parcial, 1, true) then
                return it
            end
        end
        error('no hay ninguna opción que contenga «' .. etiqueta_parcial .. '»')
    end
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
    avisos, preguntas_sin_respuesta, guion = {}, {}, {}
    vim.env.TICKTICK_TOKEN = TOKEN
    vim.fn.delete(base .. '/estado', 'rf')
    vim.fn.mkdir(base .. '/estado', 'p')
    http('POST', '/__test/reset')
    sync.setup({ bundles = false, ticktick = { picker = 'builtin', node = node, keymap = '<leader>nt' }, autosave = { enabled = true, debounce_ms = 60 } })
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

prueba('el atajo está definido', function()
    local mapa = vim.fn.maparg('<leader>nt', 'n', false, true)
    cierto(mapa.callback ~= nil, 'debe haber un atajo <leader>nt')
    cierto(mapa.desc:find('TickTick', 1, true))
end)

prueba('el menú de una nota sin tarea ofrece crear y vincular; el de una vinculada, completar, traer y abrir', function()
    nueva_nota('Menu sin tarea.md')
    local opciones
    table.insert(guion, { tipo = 'select', cuando = 'TickTick', responder = function(items) opciones = vim.tbl_map(function(i) return i.id end, items) end })
    tt.menu()
    cierto(esperar(10000, function() return opciones ~= nil end))
    igual({ 'create', 'bind', 'token' }, opciones)

    nueva_nota('Menu vinculada.md', { '---', 'task:', '  provider: ticktick', '  id: "5f0000000000000000000099"', '  project_id: "p1"', '  title: "Algo"', '---', 'x' })
    opciones = nil
    table.insert(guion, { tipo = 'select', cuando = 'vinculada', responder = function(items) opciones = vim.tbl_map(function(i) return i.id end, items) end })
    tt.menu()
    cierto(esperar(10000, function() return opciones ~= nil end))
    igual({ 'complete', 'pull', 'open', 'token' }, opciones)
end)

prueba('crear una tarea desde la nota: título, lista, fecha y etiquetas; vincula y guarda', function()
    local ruta = nueva_nota('Crear.md')
    local titulos
    guion = {
        { tipo = 'select', cuando = 'TickTick', responder = elegir('Crear una tarea') },
        { tipo = 'select', cuando = 'Título', responder = function(items) titulos = vim.tbl_map(function(i) return i.value or i.label end, items); return items[1] end },
        { tipo = 'select', cuando = 'Lista', responder = elegir('Estudio') },
        { tipo = 'input', cuando = 'Fecha', responder = function() return '2026-11-30' end },
        { tipo = 'input', cuando = 'Etiquetas', responder = function() return 'trabajo, demo ,' end },
    }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('creada') ~= nil end), 'debe avisar que la tarea se creó')
    igual({ 'Preparar demo', 'Crear', 'Escribir otro título…' }, titulos, 'los títulos son el alias, el nombre del archivo y la opción de escribir uno')

    local enviado = post_a(peticiones())
    igual('Preparar demo', enviado.body.title)
    igual('p2', enviado.body.projectId)
    igual({ 'trabajo', 'demo' }, enviado.body.tags)
    cierto(enviado.body.dueDate:find('^2026%-11%-30T00:00:00'), 'la fecha va como medianoche del día elegido')
    cierto(enviado.body.content:find('obsidian://open?vault=Mi%20Boveda&file=Crear', 1, true), 'la tarea enlaza de vuelta a la nota')

    local texto = buffer_texto()
    cierto(texto:find('task:', 1, true) and texto:find('provider: ticktick', 1, true) and texto:find('project_id: "p2"', 1, true), texto)
    cierto(texto:find('Contenido que no cambia.', 1, true), 'el cuerpo no cambia')
    cierto(texto:find('  - Preparar demo', 1, true), 'los alias no cambian')
    -- el autoguardado dejó el vínculo en el disco
    cierto(esperar(3000, function() return leer(ruta):find('provider: ticktick', 1, true) ~= nil end), 'el vínculo debe quedar guardado')
    cierto(not vim.bo.modified)
end)

prueba('elegir el nombre del archivo o escribir un título propio', function()
    nueva_nota('Titulo propio.md')
    guion = {
        { tipo = 'select', cuando = 'TickTick', responder = elegir('Crear una tarea') },
        { tipo = 'select', cuando = 'Título', responder = elegir('Escribir otro') },
        { tipo = 'input', cuando = 'Título de la tarea', responder = function() return '  Mi título a mano  ' end },
        { tipo = 'select', cuando = 'Lista', responder = elegir('Bandeja') },
        { tipo = 'input', cuando = 'Fecha', responder = function() return '' end },
        { tipo = 'input', cuando = 'Etiquetas', responder = function() return '' end },
    }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('creada') ~= nil end))
    local enviado = post_a(peticiones())
    igual('Mi título a mano', enviado.body.title)
    igual(nil, enviado.body.dueDate, 'sin fecha no se envía ninguna')
    igual(nil, enviado.body.tags)

    vim.cmd('silent! %bwipeout!')
    nueva_nota('Nombre archivo.md', { '# sin alias' })
    avisos = {}
    guion = {
        { tipo = 'select', cuando = 'TickTick', responder = elegir('Crear una tarea') },
        { tipo = 'select', cuando = 'Título', responder = elegir('nombre del archivo') },
        { tipo = 'select', cuando = 'Lista', responder = elegir('Bandeja') },
        { tipo = 'input', cuando = 'Fecha', responder = function() return '' end },
        { tipo = 'input', cuando = 'Etiquetas', responder = function() return '' end },
    }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('creada') ~= nil end))
    igual('Nombre archivo', post_a(peticiones()).body.title)
end)

prueba('una fecha mal escrita se vuelve a pedir', function()
    nueva_nota('Fecha mala.md')
    local intentos = 0
    guion = {
        { tipo = 'select', cuando = 'TickTick', responder = elegir('Crear una tarea') },
        { tipo = 'select', cuando = 'Título', responder = function(i) return i[1] end },
        { tipo = 'select', cuando = 'Lista', responder = elegir('Bandeja') },
        { tipo = 'input', cuando = 'Fecha', responder = function() intentos = intentos + 1; return '30/11/2026' end },
        { tipo = 'input', cuando = 'Fecha', responder = function() intentos = intentos + 1; return '2026-12-24' end },
        { tipo = 'input', cuando = 'Etiquetas', responder = function() return '' end },
    }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('creada') ~= nil end))
    igual(2, intentos)
    cierto(hay_aviso('Fecha no válida'))
    cierto(post_a(peticiones()).body.dueDate:find('^2026%-12%-24'))
end)

prueba('la lista usada la última vez aparece primero y marcada', function()
    nueva_nota('Primera.md')
    guion = {
        { tipo = 'select', cuando = 'TickTick', responder = elegir('Crear una tarea') },
        { tipo = 'select', cuando = 'Título', responder = function(i) return i[1] end },
        { tipo = 'select', cuando = 'Lista', responder = elegir('Estudio') },
        { tipo = 'input', cuando = 'Fecha', responder = function() return '' end },
        { tipo = 'input', cuando = 'Etiquetas', responder = function() return '' end },
    }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('creada') ~= nil end))

    nueva_nota('Segunda.md')
    local primera
    guion = {
        { tipo = 'select', cuando = 'TickTick', responder = elegir('Crear una tarea') },
        { tipo = 'select', cuando = 'Título', responder = function(i) return i[1] end },
        { tipo = 'select', cuando = 'Lista', responder = function(items) primera = items[1]; return nil end },
    }
    tt.menu()
    cierto(esperar(15000, function() return primera ~= nil end))
    igual('Estudio', primera.name, 'la lista de la vez anterior va primero')
end)

prueba('completar la tarea: la completa en TickTick y lo marca en la nota', function()
    nueva_nota('Completar.md')
    guion = {
        { tipo = 'select', cuando = 'TickTick', responder = elegir('Crear una tarea') },
        { tipo = 'select', cuando = 'Título', responder = function(i) return i[1] end },
        { tipo = 'select', cuando = 'Lista', responder = elegir('Bandeja') },
        { tipo = 'input', cuando = 'Fecha', responder = function() return '' end },
        { tipo = 'input', cuando = 'Etiquetas', responder = function() return '' end },
    }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('creada') ~= nil end))
    local id = buffer_texto():match('id: "([^"]+)"')

    avisos = {}
    guion = {
        { tipo = 'select', cuando = 'vinculada', responder = elegir('Completar') },
        { tipo = 'select', cuando = 'Completar en TickTick', responder = elegir('Sí, completar') },
    }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('completada') ~= nil end))
    cierto(buffer_texto():find('status: completed', 1, true), buffer_texto())
    local reqs = peticiones()
    local completo = false
    for _, r in ipairs(reqs) do
        if r.path:find(id .. '/complete', 1, true) then
            completo = true
        end
    end
    cierto(completo, 'debe haber llamado a /complete')
end)

prueba('traer cambios de TickTick actualiza título, estado y fecha; sin cambios lo dice', function()
    nueva_nota('Traer.md')
    guion = {
        { tipo = 'select', cuando = 'TickTick', responder = elegir('Crear una tarea') },
        { tipo = 'select', cuando = 'Título', responder = function(i) return i[1] end },
        { tipo = 'select', cuando = 'Lista', responder = elegir('Bandeja') },
        { tipo = 'input', cuando = 'Fecha', responder = function() return '' end },
        { tipo = 'input', cuando = 'Etiquetas', responder = function() return '' end },
    }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('creada') ~= nil end))
    local id = buffer_texto():match('id: "([^"]+)"')

    avisos = {}
    guion = { { tipo = 'select', cuando = 'vinculada', responder = elegir('Traer cambios') } }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('al día') ~= nil end), 'sin cambios debe decir que está al día')

    http('POST', '/__test/edit/' .. id, { title = 'Renombrada en TickTick', status = 2 })
    avisos = {}
    guion = { { tipo = 'select', cuando = 'vinculada', responder = elegir('Traer cambios') } }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('actualizada') ~= nil end))
    local texto = buffer_texto()
    cierto(texto:find('title: "Renombrada en TickTick"', 1, true) and texto:find('status: completed', 1, true), texto)
end)

prueba('vincular con una tarea existente adopta su título sin tocar el cuerpo', function()
    nueva_nota('Vincular.md')
    guion = {
        { tipo = 'select', cuando = 'TickTick', responder = elegir('Vincular con una tarea') },
        { tipo = 'select', cuando = 'Lista', responder = elegir('Estudio') },
        { tipo = 'select', cuando = 'Tarea de', responder = elegir('Repasar Moodle') },
    }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('vinculada con la tarea') ~= nil end))
    local texto = buffer_texto()
    cierto(texto:find('title: "Repasar Moodle"', 1, true), texto)
    cierto(texto:find('Contenido que no cambia.', 1, true))
end)

prueba('un token equivocado muestra el error y deja la nota intacta', function()
    nueva_nota('Token malo.md')
    vim.env.TICKTICK_TOKEN = 'token-equivocado'
    guion = { { tipo = 'select', cuando = 'TickTick', responder = elegir('Crear una tarea') }, { tipo = 'select', cuando = 'Título', responder = function(i) return i[1] end } }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('rechazó el token') ~= nil end))
    igual(LINEAS_NOTA, vim.api.nvim_buf_get_lines(0, 0, -1, false), 'la nota no cambia')
    igual(vim.log.levels.ERROR, hay_aviso('rechazó el token').nivel)
    igual(nil, post_a(peticiones()))
end)

prueba('sin token: ofrece configurarlo (sin llavero, pide confirmar el archivo) y continúa solo', function()
    nueva_nota('Sin token.md')
    vim.env.TICKTICK_TOKEN = nil
    guion = {
        { tipo = 'select', cuando = 'TickTick', responder = elegir('Crear una tarea') },
        { tipo = 'select', cuando = 'Título', responder = function(i) return i[1] end },
        { tipo = 'secret', cuando = 'Token de API', responder = function() return TOKEN end },
        { tipo = 'select', cuando = 'No hay llavero', responder = elegir('archivo con permisos 0600') },
        { tipo = 'select', cuando = 'Lista', responder = elegir('Bandeja') },
        { tipo = 'input', cuando = 'Fecha', responder = function() return '' end },
        { tipo = 'input', cuando = 'Etiquetas', responder = function() return '' end },
    }
    tt.menu()
    cierto(esperar(20000, function() return hay_aviso('creada') ~= nil end), 'tras configurar el token debe seguir con la creación')
    cierto(hay_aviso('Todavía no hay un token'))
    cierto(hay_aviso('archivo con permisos 0600'))
    local archivo = base .. '/estado/obsidian-nvim-sync/ticktick-token'
    igual(TOKEN, vim.trim(leer(archivo)))
    igual('0600', string.format('%04o', uv.fs_stat(archivo).mode % 4096))
    -- el token jamás aparece en lo que se mostró al usuario
    for _, a in ipairs(avisos) do
        cierto(not a.mensaje:find(TOKEN, 1, true), 'el token no debe mostrarse')
    end
end)

prueba('paquete cifrado: exportar, borrar el token e importarlo', function()
    local ruta = nueva_nota('Paquete.md')
    vim.env.TICKTICK_TOKEN = nil
    -- primero se guarda el token en el archivo
    guion = {
        { tipo = 'select', cuando = 'Token de TickTick', responder = elegir('Pegar un token') },
        { tipo = 'secret', cuando = 'Token de API', responder = function() return TOKEN end },
        { tipo = 'select', cuando = 'No hay llavero', responder = elegir('archivo') },
    }
    tt.token()
    cierto(esperar(15000, function() return hay_aviso('Token guardado') ~= nil end))

    avisos = {}
    guion = {
        { tipo = 'select', cuando = 'Token de TickTick', responder = elegir('Exportar') },
        { tipo = 'secret', cuando = 'Contraseña del paquete', responder = function() return 'una contraseña bien larga' end },
        { tipo = 'secret', cuando = 'Repite', responder = function() return 'una contraseña bien larga' end },
    }
    tt.token()
    cierto(esperar(15000, function() return hay_aviso('Paquete cifrado guardado') ~= nil end))
    local paquete = boveda .. '/.ticktick/token.enc.json'
    cierto(vim.fn.filereadable(paquete) == 1)
    cierto(not leer(paquete):find(TOKEN, 1, true), 'el paquete no lleva el token en claro')

    -- "otro dispositivo": sin token
    vim.fn.delete(base .. '/estado', 'rf')
    avisos = {}
    guion = {
        { tipo = 'select', cuando = 'Token de TickTick', responder = elegir('Importar') },
        { tipo = 'secret', cuando = 'Contraseña del paquete', responder = function() return 'contraseña equivocada!!' end },
    }
    tt.token()
    cierto(esperar(15000, function() return hay_aviso('contraseña incorrecta') ~= nil end), 'una contraseña equivocada no abre el paquete')

    avisos = {}
    guion = {
        { tipo = 'select', cuando = 'Token de TickTick', responder = elegir('Importar') },
        { tipo = 'secret', cuando = 'Contraseña del paquete', responder = function() return 'una contraseña bien larga' end },
        { tipo = 'select', cuando = 'No hay llavero', responder = elegir('archivo') },
    }
    tt.token()
    cierto(esperar(15000, function() return hay_aviso('Token guardado') ~= nil end))
    igual(TOKEN, vim.trim(leer(base .. '/estado/obsidian-nvim-sync/ticktick-token')))
end)

prueba('las contraseñas del paquete que no coinciden o tienen menos de 4 caracteres se rechazan', function()
    nueva_nota('Paquete malo.md')
    guion = {
        { tipo = 'select', cuando = 'Token de TickTick', responder = elegir('Exportar') },
        { tipo = 'secret', cuando = 'Contraseña del paquete', responder = function() return 'una contraseña bien larga' end },
        { tipo = 'secret', cuando = 'Repite', responder = function() return 'otra distinta distinta' end },
    }
    tt.token()
    cierto(esperar(5000, function() return hay_aviso('no coinciden') ~= nil end))

    avisos = {}
    guion = {
        { tipo = 'select', cuando = 'Token de TickTick', responder = elegir('Exportar') },
        { tipo = 'secret', cuando = 'Contraseña del paquete', responder = function() return 'abc' end },
        { tipo = 'secret', cuando = 'Repite', responder = function() return 'abc' end },
    }
    tt.token()
    cierto(esperar(15000, function() return hay_aviso('al menos 4') ~= nil end))
end)

prueba('no actúa sobre ventanas que no son notas Markdown', function()
    vim.cmd('enew')
    tt.menu()
    cierto(hay_aviso('no es un archivo'))
    avisos = {}
    nueva_nota('codigo.md')
    vim.bo.filetype = 'lua'
    tt.menu()
    cierto(hay_aviso('no es una nota Markdown'))
end)

prueba('un frontmatter roto no se toca', function()
    nueva_nota('Roto.md', { '---', 'aliases: [sin cerrar', '---', 'cuerpo' })
    guion = { { tipo = 'select', cuando = 'TickTick', responder = elegir('Crear una tarea') } }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('frontmatter') ~= nil end))
    igual(nil, post_a(peticiones()))
    igual({ '---', 'aliases: [sin cerrar', '---', 'cuerpo' }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
end)

local TEXTO_TINTERO = table.concat({
    'Nota en Obsidian:',
    '[Abrir nota en Obsidian](obsidian://open?vault=Home&file=Hello%20World)',
    '',
    'Archivo Markdown (Tintero): `Hello World.md`',
    'Ruta en la biblioteca (Tintero): `Hello World.md`',
    'Abrir en Tintero: [Abrir nota](tintero://open?id=1)',
    '',
    '<!-- tintero-task:7b08509a-2b1c-43fd-8a18-4b8d03c4fe43 -->',
}, '\n')

local function actualizaciones_de(id)
    return vim.tbl_filter(function(p) return p.method == 'POST' and p.path == '/open/v1/task/' .. id end, peticiones())
end

prueba('vincular limpia el texto de Tintero de la tarea', function()
    local id = mock.ids[3] -- «Repasar Moodle»
    http('POST', '/__test/edit/' .. id, { content = TEXTO_TINTERO, priority = 3, tags = { 'estudio' } })
    nueva_nota('Limpieza.md')
    guion = {
        { tipo = 'select', cuando = 'TickTick', responder = elegir('Vincular con una tarea') },
        { tipo = 'select', cuando = 'Lista', responder = elegir('Estudio') },
        { tipo = 'select', cuando = 'Tarea de', responder = elegir('Repasar Moodle') },
    }
    tt.menu()
    cierto(esperar(15000, function() return hay_aviso('vinculada con la tarea') ~= nil end))
    cierto(hay_aviso('Se dejó el texto de la tarea solo con la nota y su enlace'), 'avisa de la limpieza')
    local u = actualizaciones_de(id)
    igual(1, #u, 'una sola actualización')
    igual('Nota en Obsidian:\n[Abrir nota en Obsidian](obsidian://open?vault=Mi%20Boveda&file=Limpieza)', u[1].body.content, 'solo la nota y su enlace, sin restos de Tintero')
    igual(3, u[1].body.priority, 'no se pierde la prioridad al cambiar el texto')
    igual({ 'estudio' }, u[1].body.tags, 'ni las etiquetas')
end)

prueba('apply_edit no pisa el frontmatter si cambió mientras se esperaba a TickTick', function()
    nueva_nota('Carrera.md')
    local buf = vim.api.nvim_get_current_buf()
    local ctx = { buf = buf, lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false) }
    local edit = { startLine = 3, endLine = 3, lines = { 'task:', '  id: "x"' } }
    -- el usuario edita justo la línea de cierre del frontmatter
    vim.api.nvim_buf_set_lines(buf, 3, 4, false, { '--- ' })
    local ok, why = tt.apply_edit(ctx, edit)
    igual(false, ok)
    cierto(why:find('cambió'))
    igual('--- ', vim.api.nvim_buf_get_lines(buf, 3, 4, false)[1], 'no se escribió nada')
    -- sin cambios, sí se aplica
    vim.api.nvim_buf_set_lines(buf, 3, 4, false, { '---' })
    ctx.lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    cierto(tt.apply_edit(ctx, edit))
    igual({ '---', 'aliases:', '  - Preparar demo', 'task:', '  id: "x"' }, vim.api.nvim_buf_get_lines(buf, 0, 5, false))
end)

prueba('selector: usa Snacks si está, luego Telescope y si no el integrado; se puede forzar', function()
    local restos = { snacks = package.loaded['snacks'], tp = package.loaded['telescope.pickers'], tf = package.loaded['telescope.finders'], tc = package.loaded['telescope.config'] }
    pick.preferred = 'auto'
    package.loaded['snacks'] = nil
    package.loaded['telescope.pickers'], package.loaded['telescope.finders'], package.loaded['telescope.config'] = nil, nil, nil
    -- impide que require encuentre los reales de la instalación del usuario
    package.preload['snacks'] = function() error('no instalado') end
    package.preload['telescope.pickers'] = function() error('no instalado') end
    igual('builtin', pick.backend())

    local llamado
    package.preload['snacks'] = nil
    package.loaded['snacks'] = { picker = { select = function(items, opts, cb) llamado = { items, opts }; cb(items[1]) end } }
    igual('snacks', pick.backend())
    local elegido
    pick.select({ 'a', 'b' }, { prompt = 'x' }, function(i) elegido = i end)
    igual('a', elegido)
    cierto(llamado ~= nil)

    pick.preferred = 'builtin'
    igual('builtin', pick.backend(), 'forzar el integrado')

    package.loaded['snacks'] = nil
    package.preload['telescope.pickers'] = nil
    package.loaded['telescope.pickers'], package.loaded['telescope.finders'], package.loaded['telescope.config'] = {}, {}, { values = {} }
    pick.preferred = 'auto'
    igual('telescope', pick.backend())
    pick.preferred = 'snacks'
    igual('builtin', pick.backend(), 'si se pide Snacks y no está, se cae al integrado en vez de fallar')

    package.preload['snacks'], package.preload['telescope.pickers'] = nil, nil
    package.loaded['snacks'], package.loaded['telescope.pickers'], package.loaded['telescope.finders'], package.loaded['telescope.config'] = restos.snacks, restos.tp, restos.tf, restos.tc
    pick.preferred = 'builtin'
end)


-- ---------------------------------------------------------------- campo de contraseña con ojito

--- Teclas que «escribe el usuario» mientras ui.secret las lee una a una. `en_tecla(n)` se llama antes de cada tecla.
local function escribir_secreto(teclas, en_tecla)
    local n = 0
    local ns = vim.on_key(function()
        n = n + 1
        if en_tecla then
            en_tecla(n)
        end
    end)
    vim.api.nvim_feedkeys(teclas, 't', false)
    local r = secret_real('Contraseña del paquete: ')
    vim.on_key(nil, ns)
    return r
end
local function linea_del_campo()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(w).relative ~= '' then
            return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, 1, false)[1]
        end
    end
end

prueba('el campo de contraseña oculta con puntos y el ojito (Ctrl-E) muestra y vuelve a ocultar lo escrito', function()
    igual('•••', ui.secret_text('abc', false))
    igual('abc', ui.secret_text('abc', true))
    igual('•••••', ui.secret_text('ñandú', false), 'cuenta caracteres, no bytes')
    cierto(ui.secret_text(string.rep('x', 200), true, 30):find('…', 1, true), 'si no cabe, enseña el final')
    local vistas = {}
    local r = escribir_secreto('ab\5c\5d\r', function(n) vistas[n] = linea_del_campo() end)
    igual('abcd', r)
    cierto(vistas[3]:find('••', 1, true) and not vistas[3]:find('ab', 1, true), 'antes del ojito solo se ven puntos: ' .. tostring(vistas[3]))
    cierto(vistas[4]:find('ab', 1, true), 'con el ojito se ve lo escrito: ' .. tostring(vistas[4]))
    cierto(vistas[5]:find('abc', 1, true), 'sigue visible mientras se escribe: ' .. tostring(vistas[5]))
    cierto(vistas[6]:find('•••', 1, true) and not vistas[6]:find('abc', 1, true), 'un segundo Ctrl-E vuelve a ocultarlo: ' .. tostring(vistas[6]))
    cierto(linea_del_campo() == nil, 'la ventana se cierra al terminar')
end)

prueba('el campo de contraseña: borrar, borrar todo, cancelar, vacío y caracteres con tilde', function()
    igual('abd', escribir_secreto('abc' .. vim.keycode('<BS>') .. 'd\r'))
    igual('xy', escribir_secreto('abc\21xy\r'), 'Ctrl-U borra todo')
    igual('ñandú', escribir_secreto('ñandú\r'))
    igual('a b', escribir_secreto('a b\r'), 'los espacios cuentan')
    igual(nil, escribir_secreto('abc\27'), 'Esc cancela y no devuelve nada')
    igual(nil, escribir_secreto('\r'), 'vacío es como cancelar')
    igual('ab', escribir_secreto('a' .. vim.keycode('<Left>') .. vim.keycode('<Del>') .. 'b\r'), 'las teclas especiales no entran en el secreto')
end)

-- ---------------------------------------------------------------- aviso de paquetes nuevos

--- Un «otro dispositivo» exporta su token a la bóveda (otro estado y otro llavero, el mismo token).
local function exportar_desde_otro_dispositivo(passphrase)
    local otro = base .. '/otro-dispositivo'
    vim.fn.mkdir(otro .. '/estado', 'p')
    local r = vim.system({ node, repo .. '/cli/obsidian-sync.mjs', 'token-export' }, {
        stdin = vim.json.encode({ file = boveda .. '/Bundle.md', passphrase = passphrase }),
        env = { PATH = base .. '/bin', HOME = otro, XDG_STATE_HOME = otro .. '/estado', TICKTICK_TOKEN = TOKEN, TICKTICK_BASE_URL = mock.url },
        text = true,
    }):wait()
    cierto(r.stdout:find('"ok":true', 1, true), r.stdout)
end

prueba('al abrir la bóveda avisa del paquete nuevo y ofrece importarlo; el segundo aviso solo llega con otro paquete', function()
    local bundles = require('obsidian_sync.bundles')
    vim.env.TICKTICK_TOKEN = nil -- este dispositivo todavía no tiene el token
    nueva_nota('Bundle.md')
    exportar_desde_otro_dispositivo('abcd')

    -- «Más tarde»: no se importa ni se da por tratado
    local opciones
    table.insert(guion, { tipo = 'select', cuando = 'paquete cifrado nuevo', responder = function(items) opciones = vim.tbl_map(function(i) return i.label end, items); return items[2] end })
    bundles.check(0, true)
    cierto(esperar(15000, function() return opciones ~= nil end), 'ofrece importar')
    cierto(opciones[1]:find('Importarlo', 1, true) and opciones[2]:find('Más tarde', 1, true) and opciones[3]:find('No importar', 1, true))
    vim.wait(300)
    igual(0, #vim.fn.glob(base .. '/estado/obsidian-nvim-sync/ticktick-token', false, true), 'no se importó nada')

    -- una vez por bóveda y sesión: sin forzar no vuelve a preguntar
    bundles.check(0)
    vim.wait(500)

    -- «Importarlo ahora»: pide la contraseña (con ojito) y deja el token guardado
    opciones = nil
    guion = {
        { tipo = 'select', cuando = 'paquete cifrado nuevo', responder = elegir('Importarlo') },
        { tipo = 'secret', cuando = 'Contraseña del paquete', responder = function() return 'abcd' end },
        { tipo = 'select', cuando = 'No hay llavero', responder = elegir('archivo') },
    }
    bundles.check(0, true)
    cierto(esperar(20000, function() return hay_aviso('Token guardado') ~= nil end), 'importa con la contraseña')
    igual(TOKEN, vim.trim(leer(base .. '/estado/obsidian-nvim-sync/ticktick-token')))

    -- ya tratado: no vuelve a preguntar
    bundles.check(0, true)
    vim.wait(800)

    -- otro paquete (el token rotó en el otro dispositivo): se ofrece de nuevo; «No importar este paquete» lo silencia
    exportar_desde_otro_dispositivo('wxyz')
    guion = { { tipo = 'select', cuando = 'paquete cifrado nuevo', responder = elegir('No importar') } }
    bundles.check(0, true)
    cierto(esperar(15000, function() return #guion == 0 end), 'ofrece el paquete nuevo')
    vim.wait(800)
    bundles.check(0, true)
    vim.wait(800)
end)

prueba('el aviso no molesta si el paquete lo exportó este mismo equipo, ni fuera de una bóveda', function()
    local bundles = require('obsidian_sync.bundles')
    nueva_nota('Bundle.md')
    guion = {
        { tipo = 'select', cuando = 'Token de TickTick', responder = elegir('Exportar') },
        { tipo = 'secret', cuando = 'Contraseña del paquete', responder = function() return 'abcd' end },
        { tipo = 'secret', cuando = 'Repite', responder = function() return 'abcd' end },
    }
    tt.token()
    cierto(esperar(15000, function() return hay_aviso('Paquete cifrado guardado') ~= nil end))
    vim.env.TICKTICK_TOKEN = nil
    bundles.check(0, true) -- el paquete es de este equipo: sin oferta (si la hubiera, el guion vacío la delataría)
    vim.wait(1000)

    vim.cmd('enew')
    bundles.check(0, true)
    local fuera = vim.fn.tempname() .. '.md'
    vim.fn.writefile({ '# suelta' }, fuera)
    vim.cmd('edit ' .. vim.fn.fnameescape(fuera))
    bundles.check(0, true)
    vim.wait(500)
end)

-- ---------------------------------------------------------------- resumen

mock_job:kill(15)
pcall(vim.fn.delete, base, 'rf')
print(string.format('\n%d pruebas correctas, %d con fallos', resultados.ok, #resultados.fallos))
if #resultados.fallos > 0 then
    vim.cmd('cquit 1')
end
vim.cmd('qall!')
