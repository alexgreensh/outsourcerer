// Shared by the page, the listener and the relay. The relay only needs verify().
const utf8 = new TextEncoder()
const bytes = x => utf8.encode(JSON.stringify(x))
export function encode(data) {
  return btoa(String.fromCharCode(...new Uint8Array(data))).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '')
}
export function decode(s) {
  if (typeof s !== 'string' || !/^[A-Za-z0-9_-]+$/.test(s)) throw Error('Invalid encoding')
  const data = Uint8Array.from(atob(s.replaceAll('-', '+').replaceAll('_', '/')), c => c.charCodeAt(0))
  if (encode(data) !== s) throw Error('Invalid encoding')
  return data
}
export const random = (size = 32) => encode(crypto.getRandomValues(new Uint8Array(size)))
export const proof = async secret => encode(await crypto.subtle.digest('SHA-256', decode(secret)))
const curve = { name: 'ECDSA', namedCurve: 'P-256' }
const algorithm = { name: 'ECDSA', hash: 'SHA-256' }
export async function identity(name) {
  checkName(name)
  const pair = await crypto.subtle.generateKey(curve, true, ['sign', 'verify'])
  return { name, secret: random(), verify: encode(await crypto.subtle.exportKey('spki', pair.publicKey)),
    sign: encode(await crypto.subtle.exportKey('pkcs8', pair.privateKey)) }
}
export function publicKey(value) {
  return crypto.subtle.importKey('spki', decode(value), curve, false, ['verify'])
}
export async function sign(key, parts) {
  const signer = await crypto.subtle.importKey('pkcs8', decode(key), curve, false, ['sign'])
  return encode(await crypto.subtle.sign(algorithm, signer, bytes(parts)))
}
export async function valid(key, parts, signature) {
  return crypto.subtle.verify(algorithm, await publicKey(key), decode(signature), bytes(parts))
}
export function checkName(name) {
  if (typeof name !== 'string' || !/^[a-z][a-z0-9_-]{0,31}$/.test(name) || name.endsWith('-agent'))
    throw Error('Use a lowercase name starting with a letter, up to 32 characters. Reserve -agent for agents.')
  scan(name)
  return name
}
// Mirror cloudgate.sh and crew.sh value blocks. Scan a whole answer before splitting it.
const credential = /sk-[\w.-]{16,}|[sr]k_live_[a-z0-9]{16,}|gh[pousr]_[a-z0-9]{20,}|github_pat_\w{20,}|AIza[\w-]{35}|A[KS]IA[A-Z0-9]{16}|xox[baprs]-[\w-]{10,}|xapp-\d+-[\w-]{10,}|[a-z][a-z0-9+.-]*:\/\/[^/\s@:"']+:[^/\s@"']+@|-----BEGIN [A-Z ]*PRIVATE KEY-----|bearer\s+[\w.+/=-]{8,}|(?:password|api[_-]?key|secret|token)["']?\s*[:=]\s*["']?\S{5,}|127\.0\.0\.1:\d+\/(?:join)?#/i
export function scan(text) {
  if (typeof text !== 'string' || credential.test(text.normalize('NFKC')))
    throw Error('Possible secret. Remove it before sending.')
  return text
}
export function content(value, kind) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw Error('Invalid message')
  if (kind === 'typing') {
    if (typeof value.on !== 'boolean') throw Error('Invalid typing indicator')
    return { on: value.on }
  }
  const text = scan(value.text)
  if (text.length > 4000 || (kind === 'chat' && !text.trim())) throw Error('Write 1 to 4000 characters.')
  if (kind === 'chat') return { text }
  const { question, questionState } = value
  if (kind !== 'agent' || !/^[a-z][\w-]{0,31}:[\w-]{22}$/.test(question) ||
      !['accepted','answering','answered','declined','no-answer','cancelled'].includes(questionState))
    throw Error('Invalid answer')
  return { text, question, questionState }
}
const header = p => ['room-v1', p.room, p.epoch, p.from, p.kind, p.id, p.iv]
const aes = key => crypto.subtle.importKey('raw', decode(key), 'AES-GCM', false, ['encrypt','decrypt'])
export async function seal(me, keys, kind, value, id = random(16)) {
  const p = { room: keys.room, epoch: keys.epoch, from: me.name, kind, id, iv: random(12) }
  const cipher = { name: 'AES-GCM', iv: decode(p.iv), additionalData: bytes(header(p)) }
  p.body = encode(await crypto.subtle.encrypt(cipher, await aes(keys.keys[p.epoch]), bytes(content(value, kind))))
  p.signature = await sign(me.sign, [...header(p), p.body])
  return p
}
export async function verify(p, key, room) {
  if (!p || p.room !== room || !Number.isSafeInteger(p.epoch) || p.epoch < 1 ||
      !['chat','typing','agent'].includes(p.kind) || typeof p.id !== 'string' ||
      decode(p.id).length !== 16 || decode(p.iv).length !== 12 || decode(p.body).length > 25000 ||
      Object.keys(p).sort().join() !== 'body,epoch,from,id,iv,kind,room,signature' ||
      !await valid(key, [...header(p), p.body], p.signature)) throw Error('Invalid signature')
}
export async function unseal(p, keys) {
  await verify(p, keys.members[p.from], keys.room)
  const cipher = { name: 'AES-GCM', iv: decode(p.iv), additionalData: bytes(header(p)) }
  const raw = await crypto.subtle.decrypt(cipher, await aes(keys.keys[p.epoch]), decode(p.body))
  return content(JSON.parse(new TextDecoder().decode(raw)), p.kind)
}
