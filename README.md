# obsidian-sync.nvim

Plugin de Neovim para trabajar con una bóveda de Obsidian:

- **Obsidian sigue el cursor** de Neovim: abre la nota en modo lectura, con imágenes, y se mueve con el cursor.
  Se guarda solo mientras escribes, para que Obsidian muestre lo que tecleas.
- **TickTick** (`<leader>nt`, `:TickTick`): crear una tarea desde la nota, vincularla con una existente, completarla,
  traer cambios y abrirla en el navegador.
- **Flashcards con IA** (`<leader>nf`, `:Flashcards`): generarlas desde la nota con el proveedor que elijas
  (OpenRouter, OpenAI, Claude, DeepSeek, Kimi, Ollama, LM Studio o compatibles) y enviarlas a Anki/AnkiWeb.
- **Relaciones** (`:Relations`, `:Diagram`): las notas que vienen antes, después, similares y opuestas.

Solo actúa en archivos Markdown dentro de una bóveda (una carpeta con `.obsidian`).

Este repositorio salió de [inkwell](https://github.com/lethc/inkwell), que sigue teniendo el plugin de
Obsidian y el código compartido. Allí está la documentación completa de cada función.

## Requisitos

- Neovim 0.10 o posterior.
- Node.js 20 o posterior, para TickTick, flashcards y relaciones. No hace falta `npm install`: el CLI ya viene
  empaquetado en `cli/obsidian-sync.mjs`.
- Para que Obsidian siga el cursor y para `:Diagram`, el plugin de Obsidian de inkwell (`nvim-sync`) instalado
  en la bóveda. Sin él, TickTick, flashcards y `:Relations` funcionan igual.
- Opcional: `secret-tool` (llavero del sistema) para guardar los tokens; Python con `apyanki` para Anki.

## Instalación

Con lazy.nvim:

```lua
{
  "lethc/obsidian-sync.nvim",          -- o dir = "/ruta/a/obsidian-sync.nvim"
  main = "obsidian_sync",
  ft = "markdown",
  cmd = { "ObsidianSync", "TickTick", "Flashcards", "Relations", "Diagram" },
  opts = {},
}
```

## Comandos

| Comando | Qué hace |
|---|---|
| `:ObsidianSync status` | Bóveda, socket, estado de la conexión y último acuse |
| `:ObsidianSync on` / `off` / `toggle` / `now` | Activa, desactiva o envía la posición ahora |
| `:ObsidianSync autosave on` / `off` | Autoguardado |
| `:TickTick [create\|bind\|complete\|pull\|open\|token\|status]` | Menú o acción directa de TickTick |
| `:Flashcards [generate\|provider\|model\|random\|anki\|settings\|key\|endpoint\|status]` | Flashcards con IA |
| `:Relations`, `:Relations down [N]` / `up [N]` | Relaciones de la nota |
| `:Diagram [tipo]` | Pide a Obsidian el diagrama de la nota |

## Opciones

```lua
opts = {
  debounce_ms = 40,
  autosave = { enabled = true, debounce_ms = 600, insert = true },
  ticktick = {
    keymap = "<leader>nt",   -- false para no definir atajo
    picker = "auto",         -- "snacks" | "telescope" | "builtin"
    node = "node",           -- ejecutable de Node.js
    cli = nil,               -- ruta del CLI; nil usa cli/obsidian-sync.mjs
    ask_due = true,
    ask_tags = true,
  },
  flashcards = {
    keymap = "<leader>nf",
  },
}
```

Los secretos (tokens de TickTick y claves de IA) viajan siempre por la entrada estándar del CLI, nunca por
argumentos ni variables de entorno.

## Actualizar el CLI

`cli/obsidian-sync.mjs` y `anki/bridge.py` se generan desde inkwell; no se editan aquí. Tras cambiar el CLI o
el núcleo en inkwell:

```bash
node /ruta/a/inkwell/scripts/build-nvim-cli.mjs /ruta/a/obsidian-sync.nvim
```

Para desarrollar contra el código TypeScript de inkwell sin empaquetar, apunta el plugin a él con la opción
`ticktick.cli` o con `OBSIDIAN_SYNC_CLI=/ruta/a/inkwell/cli/ticktick-cli.ts`.

## Pruebas

```bash
./scripts/test.sh
```

Usan servidores falsos (TickTick, OpenRouter y otros proveedores) y no tocan ninguna cuenta ni el llavero.
La prueba que compara la ruta del socket con la del plugin de Obsidian solo corre si `INKWELL` apunta a inkwell:

```bash
INKWELL=/ruta/a/inkwell ./scripts/test.sh
```
