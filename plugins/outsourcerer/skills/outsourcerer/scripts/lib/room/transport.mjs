// Loopback transport. Fetch allows header authentication on SSE without URL credentials.
export function endpoint(origin) {
  if (!/^http:\/\/127\.0\.0\.1:[1-9]\d{0,4}$/.test(origin) || new URL(origin).origin !== origin)
    throw Error('Expected a local room link.')
  return origin
}
function request(origin, path, token, options) {
  return fetch(endpoint(origin) + path, { cache: 'no-store', redirect: 'error', credentials: 'omit',
    headers: { 'X-Room': token, 'Content-Type': 'application/json' }, ...options })
}
export async function post(origin, path, token, value = {}) {
  const response = await request(origin, path, token, { method: 'POST', body: JSON.stringify(value),
    signal: AbortSignal.timeout(5000) })
  const result = await response.json()
  if (!response.ok) throw Object.assign(Error(result.error || 'Room unavailable'), { status: response.status })
  return result
}
export async function stream(origin, token, offset, signal, consume) {
  const stop = new AbortController()
  const timeout = () => setTimeout(() => stop.abort(), 12000)
  let pending = '', watchdog = timeout()
  try {
    const response = await request(origin, '/events?after=' + offset, token, { signal: AbortSignal.any([signal, stop.signal]) })
    if (!response.ok) throw Object.assign(Error('Connection refused'), { status: response.status })
    const reader = response.body.pipeThrough(new TextDecoderStream()).getReader()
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
    stop.abort()
  }
}
