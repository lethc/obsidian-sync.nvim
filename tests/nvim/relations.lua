-- Pruebas de :Relations en Neovim:  nvim --headless -u NONE -l tests/nvim/relations.lua
--
-- Usan el CLI real de Node y una bóveda temporal (con carpeta .obsidian). No tocan la bóveda del usuario: la caché
-- del índice también va a una carpeta temporal (XDG_CACHE_HOME).

local repo = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h')
vim.opt.rtp:prepend(repo)
vim.cmd('filetype plugin on')
vim.cmd('runtime plugin/obsidian_sync.lua')

local node = vim.fn.exepath('node')
assert(node ~= '', 'hace falta node para estas pruebas')

local rel = require('obsidian_sync.relations')
local cli = require('obsidian_sync.ticktick.cli')
cli.node = node

local base = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(base .. '/cache', 'p')
vim.env.XDG_CACHE_HOME = base .. '/cache'
vim.fn.mkdir(base .. '/runtime', 'p', '0700')
vim.env.XDG_RUNTIME_DIR = base .. '/runtime'
local boveda = base .. '/boveda'
vim.fn.mkdir(boveda .. '/.obsidian', 'p')
vim.fn.mkdir(boveda .. '/Java', 'p')

local function marcadores(n, s, w, e)
    return table.concat({
        '---', 'id: x', '---', '', '---',
        '>[!NOTE] Comes from (NORTH):', n or '',
        '>[!NOTE] Will lead (SOUTH) to:', s or '',
        '>[!NOTE] Is Similar (WEST) to:', w or '',
        '>[!NOTE] Is Opposite (EAST) to:', e or '',
        '', '---', '>[!INFO] Additional links', '',
    }, '\n')
end
local function escribir(ruta, texto)
    vim.fn.mkdir(vim.fn.fnamemodify(ruta, ':h'), 'p')
    vim.fn.writefile(vim.split(texto, '\n', { plain = true }), ruta)
end

escribir(boveda .. '/Java.md', marcadores('', '[[Java Syntax]]\n[[Java OOP]]', '[[Kotlin]]') .. 'Mira [[Maven]].\n')
escribir(boveda .. '/Java Syntax.md', marcadores('[[Java]]', '[[Variables]]'))
escribir(boveda .. '/Java OOP.md', marcadores('[[Java]]'))
escribir(boveda .. '/Java/Variables.md', marcadores('[[Java Syntax]]', '[[Futura]]'))
escribir(boveda .. '/Kotlin.md', marcadores())
escribir(boveda .. '/Maven.md', marcadores())

-- ---------------------------------------------------------------- avisos y mini framework

local avisos = {}
vim.notify = function(mensaje, nivel)
    table.insert(avisos, { mensaje = mensaje, nivel = nivel })
end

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
    vim.cmd('silent! only')
    avisos = {}
    local ok, err = pcall(fn)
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
end

local function ventana_relaciones()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        local b = vim.api.nvim_win_get_buf(w)
        if vim.bo[b].filetype == 'obsidian-relations' then
            return w, b
        end
    end
end
local function texto_vista()
    local _, b = ventana_relaciones()
    return b and vim.api.nvim_buf_get_lines(b, 0, -1, false) or {}
end
local function contiene(lineas, parte)
    for _, l in ipairs(lineas) do
        if l:find(parte, 1, true) then
            return true
        end
    end
    return false
end
local function mostrar(modo, prof, archivo)
    vim.cmd('edit ' .. vim.fn.fnameescape(archivo))
    rel.show(modo, prof)
    cierto(esperar(15000, function() return ventana_relaciones() ~= nil end), 'la ventana de Relations no se abrió; avisos: ' .. vim.inspect(avisos))
end

-- ---------------------------------------------------------------- pruebas

prueba('el comando :Relations está definido y completa sus subcomandos', function()
    cierto(vim.fn.exists(':Relations') == 2)
    igual({ 'down', 'up', 'refresh' }, rel.subcommands)
end)

prueba('vecinos: NORTH, SOUTH, WEST, EAST y notas asociadas', function()
    mostrar('neighbors', nil, boveda .. '/Java.md')
    local t = texto_vista()
    igual('Java', t[1])
    cierto(contiene(t, 'SOUTH · lleva a (2)'), vim.inspect(t))
    cierto(contiene(t, '[[Java OOP]]') and contiene(t, '[[Java Syntax]]'), vim.inspect(t))
    cierto(contiene(t, 'WEST · se parece a (1)') and contiene(t, '[[Kotlin]]'), vim.inspect(t))
    cierto(contiene(t, 'NORTH · viene de') and not contiene(t, 'NORTH · viene de ('), 'sin NORTH no lleva contador')
    cierto(contiene(t, 'Notas asociadas (1)') and contiene(t, '[[Maven]]'), vim.inspect(t))
end)

prueba('las inversas se deducen: Java Syntax dice NORTH Java, y Java muestra a Java Syntax en SOUTH', function()
    mostrar('neighbors', nil, boveda .. '/Java Syntax.md')
    local t = texto_vista()
    cierto(contiene(t, '[[Java]]') and contiene(t, '[[Variables]]'), vim.inspect(t))
    -- y la nota Variables, en otra carpeta, se resuelve por su nombre
    cierto(not contiene(t, '(aún no existe)'), vim.inspect(t))
end)

prueba('un enlace a una nota que no existe se muestra como tal', function()
    mostrar('neighbors', nil, boveda .. '/Java/Variables.md')
    local t = texto_vista()
    cierto(contiene(t, '[[Futura]]  (aún no existe)'), vim.inspect(t))
end)

prueba('el texto sin guardar del búfer manda sobre el archivo', function()
    vim.cmd('edit ' .. vim.fn.fnameescape(boveda .. '/Kotlin.md'))
    vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(marcadores('[[Java]]', '[[Nueva sin guardar]]'), '\n', { plain = true }))
    cierto(vim.bo.modified, 'el búfer debe estar sin guardar')
    rel.show('neighbors')
    cierto(esperar(15000, function() return ventana_relaciones() ~= nil end))
    local t = texto_vista()
    cierto(contiene(t, '[[Nueva sin guardar]]  (aún no existe)'), vim.inspect(t))
    cierto(contiene(t, '[[Java]]'), vim.inspect(t))
    local en_disco = table.concat(vim.fn.readfile(boveda .. '/Kotlin.md'), '\n')
    cierto(not en_disco:find('Nueva sin guardar', 1, true), 'el CLI no debe escribir la nota')
    vim.cmd('edit!')
end)

prueba('árbol hacia abajo con sangría, y se detiene a la profundidad pedida', function()
    mostrar('down', 1, boveda .. '/Java.md')
    local t = texto_vista()
    cierto(t[1]:find('Descendientes (SOUTH) de Java', 1, true), vim.inspect(t))
    cierto(contiene(t, '├─ [[Java OOP]]') and contiene(t, '└─ [[Java Syntax]]'), vim.inspect(t))
    cierto(contiene(t, '(+1 más)'), 'Java Syntax tiene a Variables detrás: ' .. vim.inspect(t))
    cierto(not contiene(t, 'Variables]]'), vim.inspect(t))
    mostrar('down', 3, boveda .. '/Java.md')
    t = texto_vista()
    cierto(contiene(t, '   └─ [[Variables]]'), vim.inspect(t))
    cierto(contiene(t, '[[Futura]]  (aún no existe)'), vim.inspect(t))
end)

prueba('árbol hacia arriba sigue los NORTH', function()
    mostrar('up', 5, boveda .. '/Java/Variables.md')
    local t = texto_vista()
    cierto(t[1]:find('Antepasados (NORTH) de Variables', 1, true), vim.inspect(t))
    cierto(contiene(t, '[[Java Syntax]]') and contiene(t, '[[Java]]'), vim.inspect(t))
    -- Java Syntax cuelga de Variables (hijo → padre) y Java de Java Syntax
    local i_sintaxis, i_java
    for i, l in ipairs(t) do
        if l:find('[[Java Syntax]]', 1, true) then i_sintaxis = i end
        if l:find('[[Java]]', 1, true) then i_java = i end
    end
    cierto(i_sintaxis and i_java and i_java > i_sintaxis, vim.inspect(t))
end)

prueba('<CR> abre la nota de la línea', function()
    mostrar('neighbors', nil, boveda .. '/Java.md')
    local w, b = ventana_relaciones()
    local t = texto_vista()
    local linea
    for i, l in ipairs(t) do
        if l:find('[[Kotlin]]', 1, true) then linea = i end
    end
    cierto(linea, vim.inspect(t))
    vim.api.nvim_set_current_win(w)
    vim.api.nvim_win_set_cursor(w, { linea, 4 })
    rel.open_under_cursor()
    cierto(vim.api.nvim_buf_get_name(0) == boveda .. '/Kotlin.md', vim.api.nvim_buf_get_name(0))
end)

prueba('<CR> sobre una nota que no existe apunta a un archivo nuevo junto a la nota de origen', function()
    mostrar('neighbors', nil, boveda .. '/Java/Variables.md')
    local w = ventana_relaciones()
    local linea
    for i, l in ipairs(texto_vista()) do
        if l:find('[[Futura]]', 1, true) then linea = i end
    end
    cierto(linea)
    vim.api.nvim_set_current_win(w)
    vim.api.nvim_win_set_cursor(w, { linea, 4 })
    rel.open_under_cursor()
    cierto(vim.api.nvim_buf_get_name(0) == boveda .. '/Java/Futura.md', vim.api.nvim_buf_get_name(0))
    cierto(vim.fn.filereadable(boveda .. '/Java/Futura.md') == 0, 'abrirla no la crea hasta guardar')
end)

prueba('fuera de una bóveda avisa y no abre nada', function()
    local fuera = base .. '/suelta.md'
    escribir(fuera, 'hola')
    vim.cmd('edit ' .. vim.fn.fnameescape(fuera))
    rel.show('neighbors')
    cierto(esperar(15000, function() return #avisos > 0 end), 'debía avisar')
    cierto(avisos[1].mensaje:find('bóveda', 1, true), avisos[1].mensaje)
    cierto(ventana_relaciones() == nil)
end)

prueba('un búfer que no es Markdown avisa', function()
    vim.cmd('enew')
    rel.show('neighbors')
    cierto(#avisos > 0 and avisos[1].mensaje:find('Markdown', 1, true), vim.inspect(avisos))
end)

prueba('la segunda consulta sale de la caché (no relee las notas)', function()
    local function escaneadas()
        local r = vim.system({ node, repo .. '/cli/obsidian-sync.mjs', 'relations' }, { stdin = vim.json.encode({ file = boveda .. '/Java.md' }), text = true }):wait()
        return vim.json.decode(r.stdout).data.scanned
    end
    escaneadas() -- calienta
    igual(0, escaneadas(), 'sin cambios no se relee nada')
    escribir(boveda .. '/Maven.md', marcadores('[[Java]]'))
    -- la fecha de modificación tiene resolución de milisegundos: se fuerza a otra hora para no depender del reloj
    vim.uv.fs_utime(boveda .. '/Maven.md', os.time() + 5, os.time() + 5)
    igual(1, escaneadas(), 'solo se relee la nota que cambió')
end)

-- ---------------------------------------------------------------- :Diagram

--- Un servidor falso en el socket de la bóveda, como si fuera el plugin de Obsidian. Devuelve la lista de líneas recibidas.
local function servidor_falso()
    local uv = vim.uv
    local root = require('obsidian_sync.vault').find_root(boveda .. '/Java.md')
    local sock = require('obsidian_sync.vault').socket_path(root)
    vim.fn.mkdir(vim.fs.dirname(sock), 'p', '0700')
    vim.fn.delete(sock)
    local recibidas, srv = {}, uv.new_pipe(false)
    srv:bind(sock)
    srv:listen(8, function()
        local c = uv.new_pipe(false)
        srv:accept(c)
        c:read_start(function(_, data)
            if data then
                for l in data:gmatch('[^\n]+') do
                    table.insert(recibidas, vim.json.decode(l))
                end
            end
        end)
    end)
    return recibidas, function()
        srv:close()
        vim.fn.delete(sock)
        require('obsidian_sync.client').close_all()
    end
end

prueba('el comando :Diagram está definido y completa los tipos', function()
    cierto(vim.fn.exists(':Diagram') == 2)
    for _, k in ipairs({ 'mindmap', 'tree-down', 'tree-up', 'concept', 'fishbone-causes', 'fishbone-effects', 'timeline', 'note', 'note-mindmap', 'note-tree-down', 'note-outline', 'note-table', 'note-fishbone-left' }) do
        cierto(vim.tbl_contains(rel.diagram_kinds, k), k)
    end
    igual(20, #rel.diagram_kinds)
end)

prueba(':Diagram acepta la espina de pescado, la línea de tiempo y los diagramas de una nota («note» es el mapa mental)', function()
    local recibidas, parar = servidor_falso()
    vim.cmd('edit ' .. vim.fn.fnameescape(boveda .. '/Java.md'))
    local pedidos = { { 'fishbone-causes', 'fishbone-causes' }, { 'fishbone-effects', 'fishbone-effects' }, { 'timeline', 'timeline' }, { 'note', 'note-mindmap' }, { 'note-table', 'note-table' } }
    for i, par in ipairs(pedidos) do
        vim.cmd('Diagram ' .. par[1])
        cierto(esperar(5000, function() return #recibidas >= i end), 'el servidor no recibió ' .. par[1])
        igual(par[2], recibidas[i].kind)
    end
    igual(0, #avisos, vim.inspect(avisos))
    parar()
end)

prueba(':Diagram manda a Obsidian la nota abierta (ruta real) y el tipo pedido', function()
    local recibidas, parar = servidor_falso()
    vim.cmd('edit ' .. vim.fn.fnameescape(boveda .. '/Java.md'))
    vim.cmd('Diagram concept')
    cierto(esperar(5000, function() return #recibidas >= 1 end), 'el servidor no recibió nada')
    igual({ v = 1, type = 'diagram', file = vim.uv.fs_realpath(boveda .. '/Java.md'), kind = 'concept' }, recibidas[1])
    vim.cmd('Diagram')
    cierto(esperar(5000, function() return #recibidas >= 2 end))
    igual(nil, recibidas[2].kind, 'sin tipo, Obsidian usa el último')
    igual(0, #avisos, vim.inspect(avisos))
    parar()
end)

prueba(':Diagram rechaza tipos desconocidos, notas fuera de una bóveda y búferes que no son Markdown', function()
    vim.cmd('edit ' .. vim.fn.fnameescape(boveda .. '/Java.md'))
    vim.cmd('Diagram redondo')
    cierto(avisos[1] and avisos[1].mensaje:find('uso: :Diagram', 1, true), vim.inspect(avisos))
    avisos = {}
    local fuera = base .. '/otra-suelta.md'
    escribir(fuera, 'hola')
    vim.cmd('edit ' .. vim.fn.fnameescape(fuera))
    vim.cmd('Diagram')
    cierto(avisos[1] and avisos[1].mensaje:find('bóveda', 1, true), vim.inspect(avisos))
    avisos = {}
    vim.cmd('enew')
    vim.cmd('Diagram')
    cierto(avisos[1] and avisos[1].mensaje:find('Markdown', 1, true), vim.inspect(avisos))
end)

prueba(':Diagram avisa si Obsidian no está escuchando', function()
    vim.cmd('edit ' .. vim.fn.fnameescape(boveda .. '/Java.md'))
    require('obsidian_sync.client').close_all()
    vim.cmd('Diagram mindmap')
    cierto(esperar(5000, function() return #avisos > 0 end), 'debía avisar')
    cierto(avisos[1].mensaje:find('Obsidian no está abierto', 1, true), avisos[1].mensaje)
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
