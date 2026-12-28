import { lstatSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { checkName } from './wire.mjs'
import { client } from './client.mjs'
import { checkService, endpoint } from './transport.mjs'

export const root = join(process.env.OSRC_HOME, 'rooms')
const fileFor = config => join(root, config.room + '.json')

function records() {
  let files
  try { files = readdirSync(root, { withFileTypes: true }) } catch (err) {
    if (err.code === 'ENOENT') return []
    throw err
  }
  const configs = []
  for (const file of files) {
    if (!file.isFile() || !/^[\w-]{43}\.json$/.test(file.name)) continue
    try {
      const c = JSON.parse(readFileSync(join(root, file.name), 'utf8'))
      if (typeof c.room !== 'string' || file.name !== c.room + '.json') throw Error()
      endpoint(c.origin)
      checkName(c.name)
      checkName(c.me.name)
      configs.push(c)
    } catch (err) {
      if (err.code !== 'ENOENT') console.error('room: Skipped unreadable record ' + file.name)
    }
  }
  return configs
}

export function save(config) {
  mkdirSync(root, { recursive: true, mode: 0o700 })
  writeFileSync(fileFor(config), JSON.stringify(config), { flag: 'wx', mode: 0o600 })
}

export function forget(config, force = true) {
  rmSync(fileFor(config), { force })
  config.recordState = 'forgotten'
}

// A signed challenge proves the host is alive even if this membership has ended.
async function probe(config, serviceOnly = false) {
  try {
    if (serviceOnly) await checkService(config)
    else await client(config).sync()
    config.recordState = 'live'
  } catch (err) {
    config.recordState = 'unreachable'
    return err
  }
}

function hostGone(pid) {
  if (!Number.isInteger(pid) || pid <= 0 || pid > 2147483647) return false
  try {
    process.kill(pid, 0)
    return false
  } catch (err) {
    return err.code === 'ESRCH'
  }
}

export async function active() {
  const list = await Promise.all(records().map(async config => {
    const err = await probe(config)
    const refused = err?.cause?.code === 'ECONNREFUSED'
    if ([403,410].includes(err?.status) || (refused && (config.hostPid === undefined || hostGone(config.hostPid)))) {
      try { forget(config) } catch { console.error('room: Could not remove record for ' + config.name) }
    }
    return config
  }))
  return list.filter(c => c.recordState !== 'forgotten')
}

export async function forgetRoom(name) {
  // active() can prune other rooms. Read only, then probe this exact identity.
  const named = () => records().filter(c => c.name === name)
  const matches = named()
  if (!matches.length) throw Error('No matching room.')
  if (matches.length !== 1) throw Error('More than one room has that name. No record removed.')
  const [config] = matches
  const before = JSON.stringify(config)
  await probe(config, true)
  if (config.recordState === 'live') throw Error('Room is live, use room close ' + name + '.')
  if (config.hostPid === undefined)
    throw Error('Cannot confirm the host has stopped. This record has no host process ID.')
  if (!hostGone(config.hostPid))
    throw Error('Cannot confirm the host has stopped. Try again later or use room close ' + name + '.')

  // The challenge can take five seconds. Do not unlink a replacement membership.
  const current = named()
  if (!lstatSync(root).isDirectory() || current.length !== 1 || JSON.stringify(current[0]) !== before)
    throw Error('Room record changed. Run room ls again.')
  forget(config, false)
}
