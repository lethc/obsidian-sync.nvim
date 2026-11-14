-- Localiza la bóveda de Obsidian de un archivo y el socket donde escucha su plugin.
-- Debe calcular exactamente lo mismo que plugin/src/paths.ts (hay una prueba que lo comprueba).

local uv = vim.uv or vim.loop

local M = {}

--- Carpeta base de los sockets: XDG_RUNTIME_DIR o, sin ella, una carpeta por usuario en /tmp.
function M.runtime_base()
    local xdg = vim.env.XDG_RUNTIME_DIR
    if xdg and xdg ~= '' then
        return xdg
    end
    return '/tmp/obsidian-nvim-sync-' .. uv.os_get_passwd().uid
end

--- Raíz real de la bóveda que contiene `path` (la carpeta con ".obsidian" más cercana hacia arriba), o nil.
function M.find_root(path)
    if not path or path == '' then
        return nil
    end
    local real = uv.fs_realpath(path)
    if not real then
        return nil
    end
    local found = vim.fs.find('.obsidian', { path = vim.fs.dirname(real), upward = true, type = 'directory' })[1]
    if not found then
        return nil
    end
    return uv.fs_realpath(vim.fs.dirname(found)), real
end

--- Ruta del socket de una bóveda: <base>/obsidian-nvim-sync/<sha256(raíz real)[0..16]>.sock
function M.socket_path(root)
    return M.runtime_base() .. '/obsidian-nvim-sync/' .. vim.fn.sha256(root):sub(1, 16) .. '.sock'
end

return M
