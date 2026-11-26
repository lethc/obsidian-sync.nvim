-- Pruebas del plugin de Neovim:  nvim --headless -u NONE -l tests/nvim/run.lua
--
-- Un servidor falso en el mismo proceso hace de Obsidian: recibe lo que Neovim envía por el socket.

local uv = vim.uv or vim.loop
local repo = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h')
vim.opt.rtp:prepend(repo)
vim.cmd('filetype plugin on')
vim.cmd('runtime plugin/obsidian_sync.lua')

local sync = require('obsidian_sync')
local client = require('obsidian_sync.client')
local vault = require('obsidian_sync.vault')
client.RETRY_MS = 100

-- ---------------------------------------------------------------- entorno

local base = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(base .. '/runtime', 'p', '0700')
vim.env.XDG_RUNTIME_DIR = base .. '/runtime'
local boveda = base .. '/Boveda'
vim.fn.mkdir(boveda .. '/.obsidian', 'p')
vim.fn.mkdir(boveda .. '/sub', 'p')

local function escribir(path, lineas)
    vim.fn.writefile(lineas, path)
end
local function leer(path)
    return table.concat(vim.fn.readfile(path), '\n')
end

local lineas_nota = {}
for i = 1, 100 do
    lineas_nota[i] = 'línea ' .. i
end
escribir(boveda .. '/nota.md', lineas_nota)
escribir(boveda .. '/sub/hija.md', { '# hija' })
escribir(boveda .. '/datos.txt', { 'texto' })
escribir(base .. '/fuera.md', { '# fuera de la bóveda' })

local raiz_real = uv.fs_realpath(boveda)
local socket = vault.socket_path(raiz_real)

-- ---------------------------------------------------------------- servidor falso

local function iniciar_servidor(path)
    vim.fn.mkdir(vim.fs.dirname(path), 'p', '0700')
    local server = uv.new_pipe(false)
    assert(server:bind(path))
    local recibidos, conexiones = {}, {}
    server:listen(16, function()
        local c = uv.new_pipe(false)
        server:accept(c)
        table.insert(conexiones, c)
        local buf = ''
        c:read_start(function(_, data)
            if not data then
                return
            end
            buf = buf .. data
            while true do
                local i = buf:find('\n', 1, true)
                if not i then
                    break
                end
                table.insert(recibidos, vim.json.decode(buf:sub(1, i - 1)))
                c:write(vim.json.encode({ v = 1, type = 'ack', ok = true, status = 'scrolled' }) .. '\n')
                buf = buf:sub(i + 1)
            end
        end)
    end)
    return {
        recibidos = recibidos,
        detener = function()
            for _, c in ipairs(conexiones) do
                if not c:is_closing() then
                    c:close()
                end
            end
            server:close()
            pcall(uv.fs_unlink, path)
        end,
    }
end

-- ---------------------------------------------------------------- mini framework

local resultados = { ok = 0, fallos = {} }

local function esperar(ms, cond)
    return vim.wait(ms, cond, 10)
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
    -- cada prueba empieza sin buffers, sin conexiones y con el plugin recién configurado
    vim.cmd('silent! %bwipeout!')
    client.close_all()
    sync.setup({ bundles = false, debounce_ms = 20, autosave = { enabled = true, debounce_ms = 60, insert = true } })
    local ok, err = pcall(fn)
    if ok then
        resultados.ok = resultados.ok + 1
        print('✔ ' .. nombre)
    else
        table.insert(resultados.fallos, nombre)
        print('✖ ' .. nombre .. '\n    ' .. tostring(err):gsub('\n', '\n    '))
    end
    sync.disable()
end

local function abrir(path)
    vim.cmd('edit ' .. vim.fn.fnameescape(path))
    vim.bo.filetype = 'markdown'
end

local function mover(linea, col)
    vim.api.nvim_win_set_cursor(0, { linea, col or 0 })
    vim.api.nvim_exec_autocmds('CursorMoved', {})
end

-- ---------------------------------------------------------------- pruebas

prueba('la raíz de la bóveda se encuentra subiendo desde el archivo', function()
    local raiz, real = vault.find_root(boveda .. '/sub/hija.md')
    igual(raiz_real, raiz)
    igual(uv.fs_realpath(boveda .. '/sub/hija.md'), real)
    igual(nil, (vault.find_root(base .. '/fuera.md')))
    igual(nil, (vault.find_root(base .. '/no-existe.md')))
    igual(nil, (vault.find_root('')))
end)

prueba('el socket coincide con el que calcula el plugin de Obsidian (TypeScript)', function()
    -- El plugin de Obsidian vive en inkwell: esta prueba solo corre si INKWELL apunta a ese repositorio.
    local inkwell = vim.env.INKWELL
    if not inkwell or inkwell == '' then
        return print('  (omitida: define INKWELL=<ruta de inkwell> para compararlo con el plugin de Obsidian)')
    end
    local salida = vim.system({
        'node',
        '--input-type=module',
        '-e',
        string.format(
            "import { socketPathFor } from %q; console.log(socketPathFor(process.argv[1], { XDG_RUNTIME_DIR: process.argv[2] }))",
            inkwell .. '/plugin/src/paths.ts'
        ),
        raiz_real,
        base .. '/runtime',
    }, { text = true }):wait()
    igual(0, salida.code, salida.stderr)
    igual(vim.trim(salida.stdout), socket, 'Neovim y Obsidian deben calcular el mismo socket')
end)

prueba('envía la posición del cursor con todos los campos', function()
    local srv = iniciar_servidor(socket)
    abrir(boveda .. '/nota.md')
    mover(42, 3)
    cierto(esperar(1500, function() return #srv.recibidos >= 1 end), 'debe llegar un mensaje')
    local m = srv.recibidos[#srv.recibidos]
    igual('cursor', m.type)
    igual(1, m.v)
    igual(uv.fs_realpath(boveda .. '/nota.md'), m.file)
    igual(42, m.line)
    igual(4, m.col)
    cierto(m.top >= 1 and m.bottom >= m.top, 'top y bottom')
    cierto(m.winline >= 1 and m.winheight >= 1, 'winline y winheight')
    igual('n', m.mode)
    srv.detener()
end)

prueba('limita la frecuencia: cincuenta movimientos seguidos son pocos mensajes y el último es el correcto', function()
    local srv = iniciar_servidor(socket)
    abrir(boveda .. '/nota.md')
    mover(1)
    cierto(esperar(1500, function() return #srv.recibidos >= 1 end))
    local antes = #srv.recibidos
    for i = 1, 50 do
        mover(i + 10)
    end
    cierto(esperar(1500, function() return srv.recibidos[#srv.recibidos].line == 60 end), 'el último mensaje debe tener la línea final')
    local nuevos = #srv.recibidos - antes
    cierto(nuevos <= 5, 'llegaron ' .. nuevos .. ' mensajes en lugar de unos pocos')
    srv.detener()
end)

prueba('también sigue el desplazamiento de la ventana sin mover el cursor', function()
    local srv = iniciar_servidor(socket)
    abrir(boveda .. '/nota.md')
    mover(50)
    cierto(esperar(1500, function() return #srv.recibidos >= 1 end))
    local antes = #srv.recibidos
    vim.cmd('normal! zt')
    vim.api.nvim_exec_autocmds('WinScrolled', {})
    cierto(esperar(1500, function() return #srv.recibidos > antes end))
    igual(1, srv.recibidos[#srv.recibidos].winline, 'tras zt el cursor está en la primera fila')
    srv.detener()
end)

prueba('no envía nada para archivos fuera de una bóveda, que no son Markdown o sin nombre', function()
    local srv = iniciar_servidor(socket)
    abrir(base .. '/fuera.md')
    mover(1)
    vim.cmd('edit ' .. vim.fn.fnameescape(boveda .. '/datos.txt'))
    vim.bo.filetype = 'text'
    mover(1)
    vim.cmd('enew')
    mover(1)
    vim.cmd('setlocal buftype=nofile filetype=markdown')
    mover(1)
    esperar(300, function() return false end)
    igual(0, #srv.recibidos)
    srv.detener()
end)

prueba('sin Obsidian no falla ni bloquea, y se conecta cuando aparece', function()
    abrir(boveda .. '/nota.md')
    local t0 = uv.hrtime()
    for i = 1, 30 do
        mover(i)
    end
    cierto((uv.hrtime() - t0) / 1e6 < 200, 'mover el cursor sin Obsidian no debe ser lento')
    esperar(300, function() return false end)
    local srv = iniciar_servidor(socket)
    -- tras el reintento, el siguiente movimiento llega
    cierto(esperar(3000, function()
        mover(77)
        return #srv.recibidos > 0
    end), 'debe reconectar sola')
    igual(77, srv.recibidos[#srv.recibidos].line)
    srv.detener()
end)

prueba('se recupera cuando Obsidian se reinicia', function()
    local srv = iniciar_servidor(socket)
    abrir(boveda .. '/nota.md')
    mover(5)
    cierto(esperar(1500, function() return #srv.recibidos >= 1 end))
    srv.detener()
    esperar(300, function() return false end)
    local srv2 = iniciar_servidor(socket)
    cierto(esperar(4000, function()
        mover(math.random(10, 90))
        return #srv2.recibidos > 0
    end), 'debe reconectar con el servidor nuevo')
    srv2.detener()
end)

prueba('autoguardado: guarda el archivo tras un cambio y avisa a Obsidian', function()
    local srv = iniciar_servidor(socket)
    abrir(boveda .. '/nota.md')
    mover(1)
    cierto(esperar(1500, function() return #srv.recibidos >= 1 end))
    local antes = #srv.recibidos
    vim.api.nvim_buf_set_lines(0, 0, 0, false, { '# titulo nuevo' })
    cierto(vim.bo.modified)
    vim.api.nvim_exec_autocmds('TextChanged', {})
    cierto(esperar(1500, function() return leer(boveda .. '/nota.md'):find('# titulo nuevo', 1, true) ~= nil end), 'el archivo debe guardarse')
    cierto(not vim.bo.modified, 'el buffer queda limpio')
    cierto(esperar(1500, function() return #srv.recibidos > antes end), 'tras guardar se avisa a Obsidian')
    srv.detener()
    escribir(boveda .. '/nota.md', lineas_nota)
end)

prueba('autoguardado: guarda mientras escribes en modo insertar', function()
    abrir(boveda .. '/nota.md')
    vim.api.nvim_buf_set_lines(0, 0, 0, false, { 'escribiendo...' })
    vim.api.nvim_exec_autocmds('TextChangedI', {})
    cierto(esperar(1500, function() return leer(boveda .. '/nota.md'):find('escribiendo...', 1, true) ~= nil end))
    escribir(boveda .. '/nota.md', lineas_nota)
end)

prueba('autoguardado: no ejecuta autocomandos de escritura (nada de formateadores a mitad de una frase)', function()
    abrir(boveda .. '/nota.md')
    local disparado = false
    vim.api.nvim_create_autocmd({ 'BufWritePre', 'BufWritePost' }, {
        buffer = 0,
        callback = function() disparado = true end,
    })
    vim.api.nvim_buf_set_lines(0, 0, 0, false, { 'cambio' })
    vim.api.nvim_exec_autocmds('TextChanged', {})
    cierto(esperar(1500, function() return leer(boveda .. '/nota.md'):find('cambio', 1, true) ~= nil end))
    igual(false, disparado, 'el autoguardado no debe disparar BufWritePre/Post')
    escribir(boveda .. '/nota.md', lineas_nota)
end)

prueba('autoguardado: no toca archivos fuera de una bóveda', function()
    abrir(base .. '/fuera.md')
    vim.api.nvim_buf_set_lines(0, 0, 0, false, { 'no debe guardarse' })
    vim.api.nvim_exec_autocmds('TextChanged', {})
    esperar(400, function() return false end)
    igual('# fuera de la bóveda', leer(base .. '/fuera.md'))
    cierto(vim.bo.modified, 'el buffer sigue modificado')
    vim.cmd('silent! bwipeout!')
end)

prueba('autoguardado: se puede desactivar', function()
    sync.setup({ bundles = false, debounce_ms = 20, autosave = { enabled = false, debounce_ms = 60 } })
    abrir(boveda .. '/nota.md')
    vim.api.nvim_buf_set_lines(0, 0, 0, false, { 'no se guarda' })
    vim.api.nvim_exec_autocmds('TextChanged', {})
    esperar(400, function() return false end)
    igual(false, leer(boveda .. '/nota.md'):find('no se guarda', 1, true) ~= nil)
    vim.cmd('silent! bwipeout!')
end)

prueba('autoguardado: respeta los archivos de solo lectura', function()
    abrir(boveda .. '/nota.md')
    vim.bo.readonly = true
    vim.api.nvim_buf_set_lines(0, 0, 0, false, { 'solo lectura' })
    vim.api.nvim_exec_autocmds('TextChanged', {})
    esperar(400, function() return false end)
    igual(false, leer(boveda .. '/nota.md'):find('solo lectura', 1, true) ~= nil)
    vim.bo.modified = false
end)

prueba(':ObsidianSync off detiene el envío y on lo reanuda', function()
    local srv = iniciar_servidor(socket)
    abrir(boveda .. '/nota.md')
    mover(3)
    cierto(esperar(1500, function() return #srv.recibidos >= 1 end))
    vim.cmd('ObsidianSync off')
    local antes = #srv.recibidos
    mover(30)
    esperar(300, function() return false end)
    igual(antes, #srv.recibidos, 'desactivado no debe enviar')
    vim.cmd('ObsidianSync on')
    cierto(esperar(1500, function() return #srv.recibidos > antes end), 'al reactivar vuelve a enviar')
    srv.detener()
end)

prueba(':ObsidianSync now envía de inmediato y status describe la conexión', function()
    local srv = iniciar_servidor(socket)
    abrir(boveda .. '/nota.md')
    vim.api.nvim_win_set_cursor(0, { 9, 0 })
    vim.cmd('ObsidianSync now')
    cierto(esperar(1500, function() return #srv.recibidos >= 1 end))
    igual(9, srv.recibidos[#srv.recibidos].line)
    local texto = table.concat(sync._status_lines(), '\n')
    cierto(texto:find('bóveda: ' .. raiz_real, 1, true), texto)
    cierto(texto:find('socket: ' .. socket, 1, true), texto)
    cierto(esperar(1000, function() return client.status(socket).last_reply ~= nil end), 'debe llegar el acuse')
    cierto(table.concat(sync._status_lines(), '\n'):find('scrolled', 1, true), 'el estado muestra el último acuse')
    srv.detener()
end)

prueba(':ObsidianSync status en un buffer fuera de una bóveda lo explica', function()
    abrir(base .. '/fuera.md')
    local texto = table.concat(sync._status_lines(), '\n')
    cierto(texto:find('no se sincroniza', 1, true), texto)
end)

-- ---------------------------------------------------------------- resumen

pcall(vim.fn.delete, base, 'rf')
print(string.format('\n%d pruebas correctas, %d con fallos', resultados.ok, #resultados.fallos))
if #resultados.fallos > 0 then
    vim.cmd('cquit 1')
end
vim.cmd('qall!')
