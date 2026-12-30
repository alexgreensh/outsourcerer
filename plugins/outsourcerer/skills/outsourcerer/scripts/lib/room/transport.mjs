// Loopback transport. Fetch allows header authentication on SSE without URL credentials.
import { proof, random, valid } from './wire.mjs'

export function endpoint(origin) {
  if (!/^http:\/\/127\.0\.0\.1:[1-9]\d{0,4}$/.test(origin) || new URL(origin).origin !== origin)
    throw Error('Expected a local room link.')
  return origin
}
const headers = { 'Content-Type': 'application/json' }
function requestOptions(signal) {
  return { cache: 'no-store', redirect: 'error', credentials: 'omit', signal }
}
export async function checkService({ origin, room }, signal = AbortSignal.timeout(5000)) {
  endpoint(origin)
  const nonce = random()
  const response = await fetch(origin + '/challenge', { ...requestOptions(signal), method: 'POST', headers, body: JSON.stringify({ nonce }) })
  // A reused port can serve an arbitrary file or an unbounded stream.
  const size = Number(response.headers.get('content-length'))
  if (response.status !== 200 || response.headers.get('content-type') !== 'application/json' ||
      response.headers.has('content-encoding') || !(size > 0 && size <= 512)) {
    await response.body?.cancel()
    throw Error('Unrecognized room service.')
  }
  const { verify, signature } = await response.json()
  if (await proof(verify) !== room || !await valid(verify, ['service', origin, nonce], signature))
    throw Error('Wrong room service.')
}
async function request({ origin, room }, path, token, options) {
  await checkService({ origin, room }, options.signal)
  return fetch(origin + path, { ...requestOptions(options.signal), ...options, headers: { ...headers, 'X-Room': token } })
}
export async function post(service, path, token, value = {}) {
  const response = await request(service, path, token, { method: 'POST', body: JSON.stringify(value),
    signal: AbortSignal.timeout(5000) })
  const result = await response.json()
  if (!response.ok) throw Object.assign(Error(result.error || 'Room unavailable'), { status: response.status })
  return result
}
export async function stream(service, token, offset, signal, consume) {
  const stop = new AbortController()
  const timeout = () => setTimeout(() => stop.abort(), 12000)
  // Node 22 can lose a combined AbortSignal, leaving the connection open after someone leaves.
  const leave = () => stop.abort()
  let pending = '', watchdog = timeout()
  signal.addEventListener('abort', leave, { once: true })
  if (signal.aborted) leave()
  try {
    const response = await request(service, '/events?after=' + offset, token, { signal: stop.signal })
    if (!response.ok) throw Object.assign(Error('Connection refused'), { status: response.status })
    const reader = response.body.pipeThrough(new TextDecoderStream()).getReader()
    stop.signal.addEventListener('abort', () => { reader.cancel().catch(() => {}) }, { once: true })
    stop.signal.throwIfAborted()
    while (true) {
      const { value: chunk, done } = await reader.read()
      if (done) break
      clearTimeout(watchdog)
      watchdog = timeout()
      pending += chunk
      let end
      while ((end = pending.indexOf('\n\n')) !== -1) {
        const frame = pending.slice(0, end)
        pending = pending.slice(end + 2)
        if (frame.startsWith('data: ')) await consume(JSON.parse(frame.slice(6)))
      }
    }
  } finally {
    clearTimeout(watchdog)
    signal.removeEventListener('abort', leave)
    stop.abort()
  }
}
