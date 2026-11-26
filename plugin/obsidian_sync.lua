-- Define el comando :ObsidianSync. Si nadie llamó a setup(), se activa con los valores por defecto.
if vim.g.loaded_obsidian_sync then
    return
end
vim.g.loaded_obsidian_sync = true

vim.api.nvim_create_user_command('ObsidianSync', function(opts)
    local m = require('obsidian_sync')
    if not m._initialized() then
        m.setup()
    end
    m.command(opts)
end, {
    nargs = '*',
    desc = 'Controla la sincronización del cursor con Obsidian',
    complete = function(_, line)
        local parts = vim.split(vim.trim(line), '%s+')
        if #parts >= 2 and parts[2] == 'autosave' then
            return { 'on', 'off' }
        end
        return { 'on', 'off', 'toggle', 'now', 'status', 'autosave' }
    end,
})

vim.api.nvim_create_user_command('TickTick', function(opts)
    local m = require('obsidian_sync')
    if not m._initialized() then
        m.setup()
    end
    require('obsidian_sync.ticktick').command(opts)
end, {
    nargs = '*',
    desc = 'Convierte la nota abierta en una tarea de TickTick, la completa o trae sus cambios',
    complete = function()
        return require('obsidian_sync.ticktick').subcommands
    end,
})

vim.api.nvim_create_user_command('Relations', function(opts)
    require('obsidian_sync.relations').command(opts)
end, {
    nargs = '*',
    desc = 'Muestra las relaciones de la nota abierta: NORTH, SOUTH, WEST, EAST y las notas asociadas',
    complete = function()
        return require('obsidian_sync.relations').subcommands
    end,
})

vim.api.nvim_create_user_command('Diagram', function(opts)
    require('obsidian_sync.relations').diagram_command(opts)
end, {
    nargs = '?',
    desc = 'Abre en Obsidian el diagrama de relaciones de la nota (mapa mental, árboles, mapa conceptual)',
    complete = function()
        return require('obsidian_sync.relations').diagram_kinds
    end,
})

vim.api.nvim_create_user_command('Flashcards', function(opts)
    local m = require('obsidian_sync')
    if not m._initialized() then
        m.setup()
    end
    require('obsidian_sync.flashcards').command(opts)
end, {
    nargs = '*',
    desc = 'Genera flashcards de la nota abierta con IA (OpenRouter, OpenAI, Claude, DeepSeek, Kimi, local...) y las guarda en la nota',
    complete = function()
        return require('obsidian_sync.flashcards').subcommands
    end,
})
