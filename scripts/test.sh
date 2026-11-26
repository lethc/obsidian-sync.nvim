#!/bin/sh
# Ejecuta las pruebas de Lua del plugin en Neovim sin configuración del usuario.
set -e
cd "$(dirname "$0")/.."
for t in run ticktick flashcards relations; do
    nvim --headless -u NONE -l "tests/nvim/$t.lua"
done
