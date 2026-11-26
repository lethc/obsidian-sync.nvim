-- :Relations — las relaciones de la nota abierta (los marcadores NORTH / SOUTH / WEST / EAST) sin salir de Neovim.
--
--   :Relations                 vecinos por dirección y notas asociadas
--   :Relations down [N]        árbol hacia abajo: lo que viene después (SOUTH), N pasos (3 por defecto)
--   :Relations up [N]          árbol hacia arriba: de dónde viene (NORTH)
--   :Diagram [tipo]            abre en Obsidian el diagrama de la nota (mindmap, tree-down, tree-up, concept,
--                              fishbone-causes, fishbone-effects, timeline) o el esquema de sus títulos y listas
--                              (note, note-tree-down, note-outline, note-table...). Con Obsidian siguiendo a Neovim,
--                              el tema donde está el cursor se resalta en el esquema.
--
-- Teclas en la ventana: <CR> abre la nota de la línea (si aún no existe, la crea junto a la actual) · r recarga · q cierra.
-- Las relaciones se leen del texto del búfer (aunque no esté guardado) y del resto de la bóveda; el CLI guarda una
-- caché por equipo, fuera de la bóveda, así que consultar es rápido incluso con miles de notas.

local cli = require('obsidian_sync.ticktick.cli')
local ui = require('obsidian_sync.ticktick.ui')
local client = require('obsidian_sync.client')
local vault = require('obsidian_sync.vault')

local M = {}

M.subcommands = { 'down', 'up', 'refresh' }
M.diagram_kinds = {
    'mindmap', 'tree-down', 'tree-up', 'concept', 'fishbone-causes', 'fishbone-effects', 'timeline',
    -- de una sola nota (sus títulos y listas); «note» es el mapa mental
    'note', 'note-mindmap', 'note-mindmap-right', 'note-mindmap-left', 'note-tree-right', 'note-tree-left',
    'note-tree-down', 'note-tree-up', 'note-timeline', 'note-fishbone-right', 'note-fishbone-left', 'note-outline', 'note-table',
}

local ERROR = vim.log.levels.ERROR
local function notify(msg, level)
    ui.notify(msg, level, 'Relations')
end

local SECCIONES = {
    { key = 'north', label = 'NORTH · viene de' },
    { key = 'south', label = 'SOUTH · lleva a' },
    { key = 'west', label = 'WEST · se parece a' },
    { key = 'east', label = 'EAST · se opone a' },
    { key = 'assoc', label = 'Notas asociadas' },
}

local function enlace(n)
    return '[[' .. n.title .. ']]' .. (n.ghost and '  (aún no existe)' or '')
end

--- Líneas de la vista de vecinos y, por número de línea, la nota a la que lleva cada una. Es pura: no toca Neovim.
function M.render_neighbors(data)
    local lines, targets = { data.note.title, string.rep('─', math.max(#data.note.title, 12)) }, {}
    for _, s in ipairs(SECCIONES) do
        local lista = data[s.key] or {}
        lines[#lines + 1] = ''
        lines[#lines + 1] = s.label .. (#lista > 0 and (' (' .. #lista .. ')') or '')
        if #lista == 0 then
            lines[#lines + 1] = '  —'
        end
        for _, n in ipairs(lista) do
            lines[#lines + 1] = '  ' .. enlace(n)
            targets[#lines] = n
        end
    end
    return lines, targets
end

--- Líneas de la vista de árbol. `data` es la respuesta del CLI con mode = "tree".
function M.render_tree(data)
    local por_id, hijos = {}, {}
    for _, n in ipairs(data.nodes or {}) do
        por_id[n.id] = n
    end
    -- «down» recorre los SOUTH: las aristas van del padre al hijo. «up» recorre los NORTH: se sube por ellas al revés.
    local sentido_arriba = data.direction == 'up'
    for _, e in ipairs(data.edges or {}) do
        local de, a = e.from, e.to
        if sentido_arriba then
            de, a = e.to, e.from
        end
        hijos[de] = hijos[de] or {}
        hijos[de][#hijos[de] + 1] = a
    end
    local ocultos = {}
    for _, h in ipairs(data.hidden or {}) do
        ocultos[h.id] = h.count
    end
    local function titulo(id)
        return por_id[id] and por_id[id].title or id
    end
    for _, l in pairs(hijos) do
        table.sort(l, function(a, b) return titulo(a):lower() < titulo(b):lower() end)
    end
    local cabecera = sentido_arriba and 'Antepasados (NORTH) de ' or 'Descendientes (SOUTH) de '
    local lines, targets = { cabecera .. data.note.title, string.rep('─', 24) }, {}
    local visto = {}
    local function nodo(id, prefijo, es_ultimo, es_raiz)
        local n = por_id[id]
        local marca = es_raiz and '' or (prefijo .. (es_ultimo and '└─ ' or '├─ '))
        local repetido = visto[id] and not es_raiz
        local extra = ''
        if repetido then
            extra = '  ↺'
        elseif ocultos[id] then
            extra = '  (+' .. ocultos[id] .. ' más)'
        end
        lines[#lines + 1] = marca .. (n and enlace(n) or titulo(id)) .. extra
        if n then
            targets[#lines] = n
        end
        if repetido then
            return
        end
        visto[id] = true
        local lista = hijos[id] or {}
        local nuevo = es_raiz and '' or (prefijo .. (es_ultimo and '   ' or '│  '))
        for i, h in ipairs(lista) do
            nodo(h, nuevo, i == #lista, false)
        end
    end
    nodo(data.file, '', true, true)
    return lines, targets
end

-- ---------------------------------------------------------------- ventana

local buf_relaciones, win_relaciones

local function abrir_ventana(lines, targets, ctx)
    if not (buf_relaciones and vim.api.nvim_buf_is_valid(buf_relaciones)) then
        buf_relaciones = vim.api.nvim_create_buf(false, true)
        vim.bo[buf_relaciones].buftype = 'nofile'
        vim.bo[buf_relaciones].bufhidden = 'hide'
        vim.bo[buf_relaciones].swapfile = false
        vim.bo[buf_relaciones].filetype = 'obsidian-relations'
        pcall(vim.api.nvim_buf_set_name, buf_relaciones, 'Relations')
    end
    local buf = buf_relaciones
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.b[buf].obsidian_relations_ctx = ctx
    M._targets = targets

    if not (win_relaciones and vim.api.nvim_win_is_valid(win_relaciones)) then
        vim.cmd('botright vertical 46new')
        win_relaciones = vim.api.nvim_get_current_win()
        vim.wo[win_relaciones].wrap = false
        vim.wo[win_relaciones].number = false
        vim.wo[win_relaciones].relativenumber = false
        vim.wo[win_relaciones].signcolumn = 'no'
        vim.wo[win_relaciones].winfixwidth = true
    else
        vim.api.nvim_set_current_win(win_relaciones)
    end
    vim.api.nvim_win_set_buf(win_relaciones, buf)

    local function mapa(lhs, fn, desc)
        vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
    end
    mapa('q', function()
        if win_relaciones and vim.api.nvim_win_is_valid(win_relaciones) then
            vim.api.nvim_win_close(win_relaciones, true)
        end
    end, 'Cerrar Relations')
    mapa('<CR>', function()
        M.open_under_cursor()
    end, 'Abrir la nota')
    mapa('r', function()
        local c = vim.b[buf].obsidian_relations_ctx
        if c then
            M.show(c.mode, c.depth, c.file)
        end
    end, 'Recargar')
end

--- Ruta de la nota a la que lleva un nodo; si aún no existe (nodo fantasma), la de una nota nueva junto a la de origen.
function M.target_path(n, ctx)
    if n.path then
        return ctx.vaultRoot .. '/' .. n.path
    end
    local nombre = n.title:gsub('[/\\]', '-')
    return vim.fn.fnamemodify(ctx.file, ':h') .. '/' .. nombre .. '.md'
end

--- Abre la nota de la línea actual. Si aún no existe (nodo fantasma), la crea junto a la nota de origen.
function M.open_under_cursor()
    local ctx = vim.b[buf_relaciones].obsidian_relations_ctx or {}
    local n = (M._targets or {})[vim.api.nvim_win_get_cursor(0)[1]]
    if not n then
        return
    end
    local ruta = M.target_path(n, ctx)
    -- vuelve a una ventana que no sea la de Relations para abrir la nota
    local destino
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if w ~= win_relaciones and vim.bo[vim.api.nvim_win_get_buf(w)].buftype == '' then
            destino = w
            break
        end
    end
    if destino then
        vim.api.nvim_set_current_win(destino)
    else
        vim.cmd('wincmd p')
    end
    vim.cmd('edit ' .. vim.fn.fnameescape(ruta))
end

-- ---------------------------------------------------------------- comandos

local function nota_actual()
    local buf = vim.api.nvim_get_current_buf()
    local file = vim.api.nvim_buf_get_name(buf)
    if file == '' or not file:lower():match('%.md$') then
        return nil, 'Abre una nota de Markdown de tu bóveda'
    end
    return buf, file
end

--- Pide las relaciones de `file` (por defecto la nota abierta) y las muestra. mode: 'neighbors' | 'down' | 'up'.
function M.show(mode, depth, file)
    local buf, f = nota_actual()
    if file then
        f = file
        buf = vim.fn.bufnr(file)
    elseif not buf then
        return notify(f, ERROR)
    end
    local entrada = { file = f }
    if buf and buf > 0 and vim.api.nvim_buf_is_loaded(buf) then
        entrada.text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
    end
    mode = mode or 'neighbors'
    if mode ~= 'neighbors' then
        entrada.mode = 'tree'
        entrada.direction = mode
        entrada.depth = depth or 3
    end
    cli.run('relations', entrada, function(err, data)
        if err then
            return notify(err.message, ERROR)
        end
        local lines, targets
        if mode == 'neighbors' then
            lines, targets = M.render_neighbors(data)
        else
            lines, targets = M.render_tree(data)
        end
        abrir_ventana(lines, targets, { file = f, vaultRoot = data.vaultRoot, mode = mode, depth = depth })
    end)
end

function M.command(opts)
    local sub = (opts.fargs[1] or ''):lower()
    if sub == '' or sub == 'refresh' then
        return M.show('neighbors')
    elseif sub == 'down' or sub == 'up' then
        local n = tonumber(opts.fargs[2])
        if opts.fargs[2] and not n then
            return notify('uso: :Relations [down|up] [pasos]', ERROR)
        end
        return M.show(sub, n and math.max(1, math.min(12, math.floor(n))) or 3)
    end
    notify('uso: :Relations [down|up] [pasos]', ERROR)
end

-- ---------------------------------------------------------------- :Diagram

--- Pide a Obsidian que abra el diagrama de la nota abierta (el plugin lo dibuja; Neovim no espera respuesta).
--- `kind` es opcional: sin él, Obsidian usa el último tipo que se usó.
function M.diagram(kind)
    local buf, file = nota_actual()
    if not buf then
        return notify(file, ERROR)
    end
    local root, real = vault.find_root(file)
    if not root then
        return notify('La nota no está dentro de una bóveda de Obsidian (carpeta con .obsidian)', ERROR)
    end
    local sock = vault.socket_path(root)
    local msg = { v = 1, type = 'diagram', file = real }
    if kind then
        msg.kind = kind
    end
    client.send(sock, msg)
    -- el socket es local: si en medio segundo no hay conexión, Obsidian no está escuchando
    vim.defer_fn(function()
        if client.status(sock).state == 'disconnected' then
            notify('Obsidian no está abierto con esta bóveda, o su plugin Neovim Sync está desactivado', vim.log.levels.WARN)
        end
    end, 600)
end

function M.diagram_command(opts)
    local kind = opts.fargs[1]
    if kind and not vim.tbl_contains(M.diagram_kinds, kind) then
        return notify('uso: :Diagram [' .. table.concat(M.diagram_kinds, '|') .. ']', ERROR)
    end
    M.diagram(kind == 'note' and 'note-mindmap' or kind)
end

return M
