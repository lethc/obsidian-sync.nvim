// Servidor falso de un proveedor de IA que NO es OpenRouter, para las pruebas (GET /__test/requests y POST /__test/reset
// sirven a las pruebas que corren en otro proceso, como las de Neovim). Imita dos «idiomas» de API:
//   style 'openai'    -> GET /v1/models, POST /v1/chat/completions (OpenAI, DeepSeek, Kimi, Ollama, LM Studio...)
//   style 'anthropic' -> GET /v1/models, POST /v1/messages (Claude)
// `key: null` es un servidor sin autenticación (Ollama). `exigirSinTemperatura` imita a los modelos razonadores, que
// rechazan el parámetro temperature. Sin saldo, sin cuentas: no toca nada real.

import { createServer } from 'node:http'

export const RESPUESTA = JSON.stringify({
    cards: [
        { type: 'basic', front: '¿Qué es una API?', back: 'Una interfaz para que dos programas se comuniquen.' },
        { type: 'cloze', text: 'HTTP significa {{c1::HyperText Transfer Protocol}}.' },
    ],
})

export async function startProviderMock({ style = 'openai', key = 'clave-de-prueba', models, content = RESPUESTA, exigirSinTemperatura = false } = {}) {
    const peticiones = []
    let respuesta = content
    const lista = models ?? (style === 'anthropic' ? [{ id: 'claude-prueba-1', display_name: 'Claude Prueba 1', type: 'model' }] : [{ id: 'modelo-uno' }, { id: 'modelo-vision' }, { id: 'text-embedding-3-small' }])
    let fallo = null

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
                res.end(typeof datos === 'string' ? datos : JSON.stringify(datos))
            }
            if (ruta === '/__test/requests') return responder(200, peticiones)
            if (ruta === '/__test/reset') return (peticiones.length = 0, responder(200, {}))
            peticiones.push({ method: req.method, path: ruta, query: new URL(req.url, 'http://x').search, headers: req.headers, body: json })
            if (key !== null) {
                const ok = style === 'anthropic' ? req.headers['x-api-key'] === key && req.headers['anthropic-version'] : req.headers.authorization === `Bearer ${key}`
                if (!ok) return responder(401, { error: { message: 'clave incorrecta' } })
            }
            if (fallo && fallo.veces > 0) {
                fallo.veces--
                return responder(fallo.status, fallo.cuerpo ?? { error: { message: 'fallo forzado' } })
            }
            if (req.method === 'GET' && ruta === '/v1/models') return responder(200, { data: lista })
            if (style === 'openai' && req.method === 'POST' && ruta === '/v1/chat/completions') {
                if (!json || typeof json.model !== 'string' || !Array.isArray(json.messages)) return responder(400, { error: { message: 'petición inválida' } })
                if (exigirSinTemperatura && json.temperature !== undefined) return responder(400, { error: { message: "Unsupported value: 'temperature' does not support 0.3 with this model." } })
                return responder(200, { model: json.model, choices: [{ message: { role: 'assistant', content: respuesta } }] })
            }
            if (style === 'anthropic' && req.method === 'POST' && ruta === '/v1/messages') {
                if (!json || typeof json.model !== 'string' || !Array.isArray(json.messages) || typeof json.max_tokens !== 'number') return responder(400, { type: 'error', error: { type: 'invalid_request_error', message: 'max_tokens es obligatorio' } })
                if (json.messages.some((m) => m.role === 'system')) return responder(400, { type: 'error', error: { message: 'el sistema va aparte' } })
                return responder(200, { type: 'message', model: json.model, role: 'assistant', content: [{ type: 'text', text: respuesta }] })
            }
            return responder(404, { error: { message: 'ruta desconocida' } })
        })
    })
    await new Promise((ok) => server.listen(0, '127.0.0.1', ok))
    const { port } = server.address()
    return {
        url: `http://127.0.0.1:${port}/v1`,
        key,
        peticiones,
        responder: (c) => (respuesta = c),
        fallar: (status, veces = 1, cuerpo) => (fallo = { status, veces, cuerpo }),
        cerrar: () => new Promise((ok) => server.close(() => ok())),
    }
}

if (import.meta.url === `file://${process.argv[1]}`) {
    const style = process.env.MOCK_STYLE || 'openai'
    const key = process.env.MOCK_KEY === 'none' ? null : process.env.MOCK_KEY || 'clave-de-prueba'
    const mock = await startProviderMock({ style, key })
    console.log(JSON.stringify({ url: mock.url, key: mock.key }))
    process.stdin.resume()
    process.stdin.on('end', () => mock.cerrar().then(() => process.exit(0)))
    process.on('SIGTERM', () => mock.cerrar().then(() => process.exit(0)))
}
