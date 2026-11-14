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

function M.notify(mensaje, nivel)
    vim.notify('TickTick: ' .. mensaje, nivel or vim.log.levels.INFO)
end

return M
