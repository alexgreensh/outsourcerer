import { createServer } from 'node:http'

export function fail(status, message) {
  throw Object.assign(Error(message), { status })
}
export function local(handler, allowed) {
  const server = createServer(async (req, res) => {
    res.setHeader('Cache-Control', 'no-store')
    res.setHeader('Referrer-Policy', 'no-referrer')
    res.setHeader('X-Content-Type-Options', 'nosniff')
    res.setHeader('X-Frame-Options', 'DENY')
    try {
      const host = '127.0.0.1:' + server.address().port
      const origin = allowed || 'http://' + host
      if (req.headers.host !== host || (req.headers.origin && req.headers.origin !== origin))
        fail(403, 'Local room only.')
      if (allowed) {
        res.setHeader('Access-Control-Allow-Origin', origin)
        res.setHeader('Access-Control-Allow-Headers', 'X-Room, Content-Type')
        res.setHeader('Access-Control-Allow-Methods', 'GET, POST')
        if (req.method === 'OPTIONS') return res.writeHead(204).end()
      }
      let data
      if (req.method === 'POST') {
        if (req.headers['content-type'] !== 'application/json') fail(400, 'Expected JSON.')
        const chunks = []
        let length = 0
        for await (const chunk of req) {
          if ((length += chunk.length) > 40000) fail(413, 'Message too long.')
          chunks.push(chunk)
        }
        data = JSON.parse(Buffer.concat(chunks).toString())
        if (!data || typeof data !== 'object' || Array.isArray(data)) fail(400, 'Expected an object.')
      } else if (req.method !== 'GET') fail(405, 'Unsupported method.')
      const reply = await handler(req.url, req.headers['x-room'], data, res)
      if (reply !== undefined) res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify(reply))
    } catch (err) {
      if (res.headersSent) return res.destroy()
      res.writeHead(err.status || 400, { 'Content-Type': 'application/json' })
      res.end(JSON.stringify({ error: err.status ? err.message : 'Invalid request.' }))
    }
  })
  return server
}
export function listen(server) {
  return new Promise((resolve, reject) => {
    server.once('error', reject)
    server.listen(0, '127.0.0.1', () => resolve('http://127.0.0.1:' + server.address().port))
  })
}
export function events(res) {
  res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Connection': 'keep-alive' })
  const heartbeat = setInterval(() => res.write(': ping\n\n'), 4000)
  res.on('close', () => clearInterval(heartbeat))
  return item => {
    if (res.writableLength > 4_000_000) return res.destroy()
    res.write('data: ' + JSON.stringify(item) + '\n\n')
  }
}
