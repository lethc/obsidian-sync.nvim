// Servidor falso de TickTick para las pruebas: imita las rutas de la API abierta que usa el proyecto.
// No toca ninguna cuenta real. Se puede importar (startMock) o ejecutar como programa:
//   MOCK_TOKEN=abc node tests/support/mock-ticktick.mjs     -> imprime {"url": "...", "token": "abc"}

import { createServer } from 'node:http'

export const PROYECTOS = [
    { id: 'p1', name: 'Bandeja de entrada', kind: 'TASK' },
    { id: 'p2', name: 'Estudio', kind: 'TASK' },
    { id: 'p3', name: 'Notas sueltas', kind: 'NOTE' },
    { id: 'p4', name: 'Proyecto viejo', kind: 'TASK', closed: true },
]

export async function startMock({ token = 'token-de-prueba', testRoutes = false } = {}) {
    const tareas = new Map()
    const peticiones = []
    let siguiente = 1
    let fallo = null // { status, veces }

    const nuevoId = () => `5f${String(siguiente++).padStart(22, '0')}`
    const sembrar = (t) => {
        const id = nuevoId()
        const tarea = { id, status: 0, ...t }
        tareas.set(id, tarea)
        return tarea
    }
    sembrar({ projectId: 'p1', title: 'Tarea existente uno' })
    sembrar({ projectId: 'p1', title: 'Tarea existente dos', dueDate: '2026-12-01T05:00:00+0000', isAllDay: true, timeZone: 'America/Lima' })
    sembrar({ projectId: 'p2', title: 'Repasar Moodle' })

    const server = createServer((req, res) => {
        let cuerpo = ''
        req.on('data', (d) => (cuerpo += d))
        req.on('end', () => {
            const url = new URL(req.url, 'http://x')
            const ruta = url.pathname
            let json
            try {
                json = cuerpo ? JSON.parse(cuerpo) : undefined
            } catch {
                json = undefined
            }
            peticiones.push({ method: req.method, path: ruta, headers: req.headers, body: json })

            const responder = (status, datos) => {
                res.writeHead(status, { 'Content-Type': 'application/json' })
                res.end(datos === undefined ? '' : JSON.stringify(datos))
            }

            // Rutas de control solo para pruebas que corren en otro proceso (por ejemplo, las de Neovim)
            if (testRoutes && ruta.startsWith('/__test/')) {
                let c
                if (req.method === 'GET' && ruta === '/__test/requests') return responder(200, peticiones.filter((p) => !p.path.startsWith('/__test/')))
                if (req.method === 'POST' && ruta === '/__test/reset') return (peticiones.length = 0, responder(200, {}))
                if (req.method === 'POST' && (c = /^\/__test\/edit\/([^/]+)$/.exec(ruta))) return (Object.assign(tareas.get(c[1]) ?? {}, json), responder(200, {}))
                return responder(404, {})
            }
            if (req.headers.authorization !== `Bearer ${token}`) return responder(401, { errorCode: 'unauthorized' })
            if (fallo && fallo.veces > 0) {
                fallo.veces--
                return responder(fallo.status, { errorCode: 'forzado' })
            }

            let m
            if (req.method === 'GET' && ruta === '/open/v1/project') return responder(200, PROYECTOS)
            if (req.method === 'GET' && (m = /^\/open\/v1\/project\/([^/]+)\/data$/.exec(ruta))) {
                const p = PROYECTOS.find((x) => x.id === m[1])
                if (!p) return responder(404, {})
                return responder(200, { project: p, tasks: [...tareas.values()].filter((t) => t.projectId === p.id && t.status === 0), columns: [] })
            }
            if (req.method === 'POST' && ruta === '/open/v1/task') {
                if (!json || typeof json.title !== 'string' || !json.title.trim() || typeof json.projectId !== 'string') return responder(400, { errorCode: 'invalid' })
                if (!PROYECTOS.some((p) => p.id === json.projectId)) return responder(404, {})
                const t = sembrar({ projectId: json.projectId, title: json.title, content: json.content, dueDate: json.dueDate, isAllDay: json.isAllDay, timeZone: json.timeZone, tags: json.tags, priority: json.priority })
                return responder(200, t)
            }
            if (req.method === 'GET' && (m = /^\/open\/v1\/project\/([^/]+)\/task\/([^/]+)$/.exec(ruta))) {
                const t = tareas.get(m[2])
                return t && t.projectId === m[1] ? responder(200, t) : responder(404, {})
            }
            if (req.method === 'POST' && (m = /^\/open\/v1\/project\/([^/]+)\/task\/([^/]+)\/complete$/.exec(ruta))) {
                const t = tareas.get(m[2])
                if (!t || t.projectId !== m[1]) return responder(404, {})
                t.status = 2
                return responder(200, undefined)
            }
            if (req.method === 'POST' && (m = /^\/open\/v1\/task\/([^/]+)$/.exec(ruta))) {
                const t = tareas.get(m[1])
                if (!t) return responder(404, {})
                if (!json || json.id !== m[1] || typeof json.projectId !== 'string') return responder(400, { errorCode: 'invalid' })
                // Semántica pesimista a propósito: los campos que no se envían se pierden. Así las pruebas comprueban que el
                // cliente reenvía todo y que cambiar el texto de una tarea no le quita fecha, etiquetas ni subtareas.
                const nueva = { id: t.id, projectId: t.projectId, status: t.status, ...json }
                tareas.set(t.id, nueva)
                return responder(200, nueva)
            }
            return responder(404, { errorCode: 'ruta desconocida' })
        })
    })

    await new Promise((ok) => server.listen(0, '127.0.0.1', ok))
    const { port } = server.address()
    return {
        url: `http://127.0.0.1:${port}/open/v1`,
        token,
        peticiones,
        tareas,
        /** Hace que las próximas `veces` peticiones respondan con ese código. */
        fallar: (status, veces = 1) => (fallo = { status, veces }),
        /** Cambia una tarea como si se hubiera editado en TickTick. */
        editar: (id, cambios) => Object.assign(tareas.get(id), cambios),
        cerrar: () => new Promise((ok) => server.close(() => ok())),
    }
}

if (import.meta.url === `file://${process.argv[1]}`) {
    const mock = await startMock({ token: process.env.MOCK_TOKEN || 'token-de-prueba', testRoutes: true })
    console.log(JSON.stringify({ url: mock.url, token: mock.token, ids: [...mock.tareas.keys()] }))
    process.stdin.resume()
    process.stdin.on('end', () => mock.cerrar().then(() => process.exit(0)))
    process.on('SIGTERM', () => mock.cerrar().then(() => process.exit(0)))
}
