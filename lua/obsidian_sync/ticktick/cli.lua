-- Llama al CLI de Node (cli/ticktick-cli.ts). Todo es asíncrono: Neovim no se bloquea mientras se espera a TickTick.
-- El CLI recibe un objeto JSON por la entrada estándar y responde con una línea JSON.
-- Los secretos viajan siempre por la entrada estándar, nunca por argumentos ni por variables de entorno.

local M = {}

M.node = 'node'

--- Raíz del proyecto: este archivo es <raíz>/neovim/lua/obsidian_sync/ticktick/cli.lua
local function repo_root()
    return vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h:h:h')
end

function M.script()
    return repo_root() .. '/cli/ticktick-cli.ts'
end

--- Ejecuta un comando. cb(err, data): err es { kind, message } o nil.
--- opts.timeout: milisegundos de espera (por defecto 45 000; generar con un modelo de IA necesita bastante más).
function M.run(command, input, cb, opts)
    if vim.fn.executable(M.node) ~= 1 then
        return cb({ kind = 'invalid', message = 'No se encontró Node.js (' .. M.node .. '). Instálalo o indica su ruta en la opción "node".' })
    end
    local payload = vim.json.encode(input or vim.empty_dict())
    local ok, err = pcall(vim.system, { M.node, M.script(), command }, { stdin = payload, text = true, timeout = (opts and opts.timeout) or 45000 }, function(res)
        vim.schedule(function()
            local linea
            for l in (res.stdout or ''):gmatch('[^\n]+') do
                linea = l
            end
            -- luanil: el null de JSON pasa a ser nil (si no, llegaría como vim.NIL, que Lua considera verdadero)
            local decoded_ok, r = pcall(vim.json.decode, linea or '', { luanil = { object = true, array = true } })
            if not decoded_ok or type(r) ~= 'table' then
                local detalle = vim.trim((res.stderr or ''):sub(1, 200))
                return cb({ kind = 'invalid', message = 'El CLI de TickTick respondió algo inesperado' .. (detalle ~= '' and (': ' .. detalle) or '') })
            end
            if r.ok then
                return cb(nil, r.data)
            end
            cb(r.error or { kind = 'invalid', message = 'Error desconocido' })
        end)
    end)
    if not ok then
        cb({ kind = 'invalid', message = 'No se pudo ejecutar Node.js: ' .. tostring(err) })
    end
end

return M
