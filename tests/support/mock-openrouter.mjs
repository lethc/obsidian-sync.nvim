// Servidor falso de OpenRouter para las pruebas: imita las rutas que usa el proyecto. No consume saldo ni toca
// ninguna cuenta. Se puede importar (startAiMock) o ejecutar como programa:
//   MOCK_KEY=abc node tests/support/mock-openrouter.mjs   -> imprime {"url": "...", "key": "abc"}
//
// Las rutas /__test/ solo sirven para pruebas que corren en otro proceso (por ejemplo, las de Neovim):
//   POST /__test/reply   {"content": "..."}  fija lo que responderá el chat
//   POST /__test/fail    {"status": 402, "times": 1}  hace fallar las próximas peticiones autenticadas
//   GET  /__test/requests                    peticiones recibidas (sin /__test/)

import { createServer } from 'node:http'

export const MODELOS = [
    { id: 'proveedor/modelo-grande', name: 'Proveedor: Modelo Grande', context_length: 128000, pricing: { prompt: '0.000003', completion: '0.000015' }, architecture: { input_modalities: ['text', 'image'], output_modalities: ['text'] } },
    { id: 'otro/modelo-gratis:free', name: 'Otro: Modelo Gratis (free)', context_length: 32000, pricing: { prompt: '0', completion: '0' }, architecture: { input_modalities: ['text'], output_modalities: ['text'] } },
    { id: 'vision/gratis-vision:free', name: 'Vision: Gratis con imágenes (free)', context_length: 128000, pricing: { prompt: '0', completion: '0' }, architecture: { input_modalities: ['text', 'image'], output_modalities: ['text'] } },
    { id: 'imagenes/solo-imagen', name: 'Solo imágenes', pricing: { prompt: '0.1', completion: '0.1' }, architecture: { output_modalities: ['image'] } },
]

export const RESPUESTA_POR_DEFECTO = JSON.stringify({
    cards: [
        { type: 'basic', front: '¿Qué es la fotosíntesis?', back: 'El proceso por el que las plantas convierten luz en energía química.' },
        { type: 'cloze', text: 'La fotosíntesis ocurre en los {{c1::cloroplastos}}.' },
    ],
})

export async function startAiMock({ key = 'clave-de-prueba', content = RESPUESTA_POR_DEFECTO, testRoutes = false } = {}) {
    const peticiones = []
    let respuesta = content
    let fallo = null // { status, veces, cuerpo }

    const server = createServer((req, res) => {
        let cuerpo = ''
        req.on('data', (d) => (cuerpo += d))
        req.on('end', () => {
            const ruta = new URL(req.url, 'http://x').pathname
            let json
            try {
                json = cuerpo ? JSON.parse(cuerpo) : undefined
            } catch {
                json = undefined
            }
            const responder = (status, datos) => {
                res.writeHead(status, { 'Content-Type': 'application/json' })
                res.end(datos === undefined ? '' : typeof datos === 'string' ? datos : JSON.stringify(datos))
            }

            if (testRoutes && ruta.startsWith('/__test/')) {
                if (req.method === 'GET' && ruta === '/__test/requests') return responder(200, peticiones)
                if (req.method === 'POST' && ruta === '/__test/reply') return (respuesta = json.content, responder(200, {}))
                if (req.method === 'POST' && ruta === '/__test/fail') return (fallo = { status: json.status, veces: json.times ?? 1, cuerpo: json.body }, responder(200, {}))
                if (req.method === 'POST' && ruta === '/__test/reset') return (peticiones.length = 0, fallo = null, respuesta = content, responder(200, {}))
                return responder(404, {})
            }
            peticiones.push({ method: req.method, path: ruta, headers: req.headers, body: json })

            if (req.method === 'GET' && ruta === '/api/v1/models') return responder(200, { data: MODELOS })
            if (req.headers.authorization !== `Bearer ${key}`) return responder(401, { error: { message: 'No auth credentials found', code: 401 } })
            if (fallo && fallo.veces > 0) {
                fallo.veces--
                return responder(fallo.status, fallo.cuerpo ?? { error: { message: 'fallo forzado' } })
            }
            if (req.method === 'GET' && ruta === '/api/v1/key') return responder(200, { data: { label: 'prueba', usage: 0 } })
            if (req.method === 'POST' && ruta === '/api/v1/chat/completions') {
                if (!json || typeof json.model !== 'string' || !Array.isArray(json.messages)) return responder(400, { error: { message: 'petición inválida' } })
                if (json.model === 'no/existe') return responder(404, { error: { message: 'No endpoints found for no/existe' } })
                return responder(200, { id: 'gen-1', model: json.model, choices: [{ message: { role: 'assistant', content: respuesta } }] })
            }
            return responder(404, { error: { message: 'ruta desconocida' } })
        })
    })

    await new Promise((ok) => server.listen(0, '127.0.0.1', ok))
    const { port } = server.address()
    return {
        url: `http://127.0.0.1:${port}/api/v1`,
        key,
        peticiones,
        /** Lo que responderá el chat a partir de ahora. */
        responder: (c) => (respuesta = c),
        /** Hace que las próximas `veces` peticiones autenticadas respondan con ese código (y cuerpo, si se da). */
        fallar: (status, veces = 1, cuerpo) => (fallo = { status, veces, cuerpo }),
        cerrar: () => new Promise((ok) => server.close(() => ok())),
    }
}

if (import.meta.url === `file://${process.argv[1]}`) {
    const mock = await startAiMock({ key: process.env.MOCK_KEY || 'clave-de-prueba', testRoutes: true })
    console.log(JSON.stringify({ url: mock.url, key: mock.key }))
    process.stdin.resume()
    process.stdin.on('end', () => mock.cerrar().then(() => process.exit(0)))
    process.on('SIGTERM', () => mock.cerrar().then(() => process.exit(0)))
}
