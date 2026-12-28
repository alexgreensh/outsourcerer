import { constants, openSync, closeSync, readFileSync, fstatSync, readdirSync, realpathSync, lstatSync } from 'node:fs'
import { join } from 'node:path'
import { Worker } from 'node:worker_threads'
import { scan } from './wire.mjs'
import { claudeEngine } from './claude.mjs'

// Only the owner's startup code touches files. Never turn a question into a path.
export function snapshot(folders) {
  if (!folders.length) throw Error('Choose notes with --share FOLDER.')
  const notes = []
  let bytes = 0
  for (const folder of folders) {
    const root = realpathSync(folder)
    if (!lstatSync(root).isDirectory()) throw Error('Share a folder of text notes.')
    for (const file of readdirSync(root, { withFileTypes: true })) {
      if (!file.isFile() || !/^[a-z0-9][\w .-]*\.(md|txt)$/i.test(file.name) ||
          /(?:^|[ ._-])(?:keys?|secrets?|passwords?|tokens?|credentials?|env|id_rsa)(?:[ ._-]|$)/i.test(file.name)) continue
      const fd = openSync(join(root, file.name), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK)
      try {
        const stat = fstatSync(fd)
        if (!stat.isFile() || stat.nlink !== 1 || stat.size > 65536) continue
        if ((bytes += stat.size) > 1048576) throw Error('Share at most 1 MiB of notes.')
        const text = readFileSync(fd, 'utf8')
        try { scan(text) } catch { continue }
        for (const line of text.split(/\r?\n/)) if (line.trim()) notes.push(line.trim())
      } finally {
        closeSync(fd)
      }
    }
  }
  if (!notes.length) throw Error('No safe .md or .txt notes found in the named folders.')
  return notes
}
export function engine(type, folders, model) {
  if (type === 'claude') return claudeEngine(snapshot(folders), model)
  if (type !== 'notes') throw Error('Choose --agent notes or --agent claude. Other engines cannot be safely confined.')
  if (model !== undefined) throw Error('--model requires --agent claude.')
  const notes = snapshot(folders)
  return (question, signal) => new Promise((resolve, reject) => {
    signal.throwIfAborted()
    const worker = new Worker(new URL('./search.mjs', import.meta.url), {
      workerData: { question, notes }, env: {}, execArgv: [], resourceLimits: { maxOldGenerationSizeMb: 48 }
    })
    const stop = () => worker.terminate()
    signal.addEventListener('abort', stop, { once: true })
    worker.once('message', resolve)
    worker.once('error', reject)
    worker.once('exit', () => {
      signal.removeEventListener('abort', stop)
      reject(Error('Agent stopped.'))
    })
  })
}
