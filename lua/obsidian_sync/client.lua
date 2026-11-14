-- Conexión con el plugin de Obsidian por socket Unix (un mensaje JSON por línea).
--
-- Principios:
--   * Nunca bloquea Neovim: todo es asíncrono (libuv).
--   * Si Obsidian no está abierto no pasa nada: se reintenta como máximo cada RETRY_MS, en silencio.
--   * Solo importa el último mensaje de cursor: si aún no hay conexión se guarda solo el más reciente.

local uv = vim.uv or vim.loop

local M = {}

M.RETRY_MS = 2000

local conns = {}

local function get(path)
    local c = conns[path]
    if not c then
        c = { path = path, state = 'disconnected', retry_at = 0, buf = '' }
        conns[path] = c
    end
    return c
end

local function reset(c, err)
    local pipe = c.pipe
    c.pipe = nil
    if pipe and not pipe:is_closing() then
        pipe:close()
    end
    c.state = 'disconnected'
    c.buf = ''
    c.pending = nil
    c.last_error = err and tostring(err) or nil
    c.retry_at = uv.now() + M.RETRY_MS
end

local function write(c, line)
    local pipe = c.pipe
    if not pipe or pipe:is_closing() then
        return
    end
    pipe:write(line, function(err)
        if err then
            reset(c, err)
        end
    end)
end

local function on_line(c, line)
    local ok, reply = pcall(vim.json.decode, line)
    if ok and type(reply) == 'table' then
        c.last_reply = reply
        c.last_reply_at = uv.now()
    end
end

local function connect(c)
    if c.state ~= 'disconnected' or uv.now() < c.retry_at then
        return
    end
    c.state = 'connecting'
    local pipe = uv.new_pipe(false)
    c.pipe = pipe
    local ok = pcall(function()
        pipe:connect(c.path, function(err)
            if err then
                return reset(c, err)
            end
            c.state = 'connected'
            c.last_error = nil
            pipe:read_start(function(rerr, data)
                if rerr or not data then
                    return reset(c, rerr or 'conexión cerrada por Obsidian')
                end
                c.buf = c.buf .. data
                while true do
                    local i = c.buf:find('\n', 1, true)
                    if not i then
                        break
                    end
                    on_line(c, c.buf:sub(1, i - 1))
                    c.buf = c.buf:sub(i + 1)
                end
            end)
            if c.pending then
                local line = c.pending
                c.pending = nil
                write(c, line)
            end
        end)
    end)
    if not ok then
        reset(c, 'no se pudo abrir el socket')
    end
end

--- Envía un mensaje (tabla) al socket indicado. Si aún no hay conexión lo deja pendiente y conecta.
function M.send(path, msg)
    local c = get(path)
    local line = vim.json.encode(msg) .. '\n'
    if c.state == 'connected' then
        write(c, line)
    else
        c.pending = line
        connect(c)
    end
end

--- Estado de la conexión con un socket, para diagnóstico.
function M.status(path)
    local c = conns[path]
    if not c then
        return { state = 'sin usar' }
    end
    return {
        state = c.state,
        last_error = c.last_error,
        last_reply = c.last_reply,
        last_reply_ago_ms = c.last_reply_at and (uv.now() - c.last_reply_at) or nil,
    }
end

function M.close_all()
    for _, c in pairs(conns) do
        local pipe = c.pipe
        c.pipe = nil
        c.state = 'disconnected'
        if pipe and not pipe:is_closing() then
            pipe:close()
        end
    end
    conns = {}
end

return M
