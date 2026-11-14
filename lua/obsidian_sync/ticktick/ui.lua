-- Entrada y salida con el usuario. Está separada para poder sustituirla en las pruebas.

local M = {}

function M.select(items, opts, on_choice)
    require('obsidian_sync.ticktick.pick').select(items, opts, on_choice)
end

--- Pide un texto. cb(valor) solo se llama si el usuario no cancela.
function M.input(opts, cb)
    vim.ui.input(opts, function(valor)
        if valor ~= nil then
            cb(valor)
        end
    end)
end

--- Pide un secreto sin mostrarlo ni guardarlo en el historial. Devuelve nil si se cancela.
function M.secret(prompt)
    local ok, valor = pcall(vim.fn.inputsecret, prompt)
    vim.cmd('redraw')
    if not ok or valor == nil or valor == '' then
        return nil
    end
    return valor
end

--- Aviso al usuario. `prefijo` indica de qué parte viene ("TickTick" por defecto).
function M.notify(mensaje, nivel, prefijo)
    vim.notify((prefijo or 'TickTick') .. ': ' .. mensaje, nivel or vim.log.levels.INFO)
end

--- Lista con casillas para elegir varios elementos en una ventana flotante.
--- items: { { title, detail?, disabled?, disabled_note? } }. opts: { title }.
--- cb(indices) solo se llama si se confirma con al menos un elemento marcado.
--- Teclas: <Space> marca o desmarca · a marca todo · n quita todo · <CR> acepta · q o <Esc> cancela.
function M.review(items, opts, cb)
    opts = opts or {}
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = 'wipe'
    local marcado = {}
    for i, it in ipairs(items) do
        marcado[i] = not it.disabled
    end
    local item_de_linea = {}
    local win

    local function cuantos()
        local n = 0
        for _, m in pairs(marcado) do
            if m then
                n = n + 1
            end
        end
        return n
    end

    local function dibujar()
        local lineas = {}
        item_de_linea = {}
        local function agregar(texto, i)
            table.insert(lineas, texto)
            item_de_linea[#lineas] = i
        end
        for i, it in ipairs(items) do
            local caja = it.disabled and '[-]' or (marcado[i] and '[x]' or '[ ]')
            agregar(caja .. ' ' .. it.title, i)
            if it.detail and it.detail ~= '' then
                agregar('      ' .. it.detail, i)
            end
            if it.disabled and it.disabled_note then
                agregar('      (' .. it.disabled_note .. ')', i)
            end
            agregar('', i)
        end
        table.insert(lineas, ' <Space> marcar · a todas · n ninguna · <CR> guardar · q cancelar')
        vim.bo[buf].modifiable = true
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lineas)
        vim.bo[buf].modifiable = false
        if win and vim.api.nvim_win_is_valid(win) then
            pcall(vim.api.nvim_win_set_config, win, { title = string.format(' %s (%d marcadas) ', opts.title or 'Elige', cuantos()), title_pos = 'center' })
        end
    end

    local ancho = math.max(40, math.min(110, vim.o.columns - 6))
    local alto = math.max(5, math.min(#items * 3 + 2, vim.o.lines - 6))
    win = vim.api.nvim_open_win(buf, true, {
        relative = 'editor',
        width = ancho,
        height = alto,
        row = math.floor((vim.o.lines - alto) / 2) - 1,
        col = math.floor((vim.o.columns - ancho) / 2),
        style = 'minimal',
        border = 'rounded',
        title = ' ' .. (opts.title or 'Elige') .. ' ',
        title_pos = 'center',
    })
    vim.wo[win].wrap = true
    vim.wo[win].cursorline = true
    dibujar()

    local function cerrar()
        if win and vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_close(win, true)
        end
    end
    local function mapa(lhs, fn)
        vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true, silent = true })
    end
    mapa('<Space>', function()
        local i = item_de_linea[vim.api.nvim_win_get_cursor(win)[1]]
        if i and not items[i].disabled then
            marcado[i] = not marcado[i]
            dibujar()
        end
    end)
    mapa('a', function()
        for i, it in ipairs(items) do
            marcado[i] = not it.disabled
        end
        dibujar()
    end)
    mapa('n', function()
        for i = 1, #items do
            marcado[i] = false
        end
        dibujar()
    end)
    mapa('<CR>', function()
        local indices = {}
        for i = 1, #items do
            if marcado[i] then
                table.insert(indices, i)
            end
        end
        if #indices == 0 then
            return
        end
        cerrar()
        cb(indices)
    end)
    mapa('q', cerrar)
    mapa('<Esc>', cerrar)
    vim.api.nvim_create_autocmd('BufLeave', { buffer = buf, once = true, callback = function() vim.schedule(cerrar) end })
    return win
end

return M
