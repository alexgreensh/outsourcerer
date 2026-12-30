#!/usr/bin/env node
// Copied to a private PATH by room_live.mjs. Only the test chooses the event sequence.
const { appendFileSync, readFileSync, readdirSync, statSync } = require('node:fs')
const { spawn } = require('node:child_process')
process.on('uncaughtException', err => {
  appendFileSync(__dirname + '/errors', err.stack + '\n')
  process.exit(1)
})
const mode = readFileSync(__dirname + '/mode', 'utf8')
const input = readFileSync(0, 'utf8')
const cwd = process.cwd()
const record = {
  input, cwd, args: process.argv.slice(2), pid: process.pid,
  files: readdirSync(cwd), permissions: statSync(cwd).mode & 0o777,
  inherited: Object.keys(process.env).filter(k => /^(CLAUDECODE|CLAUDE_CODE_|ANTHROPIC_|AWS_|OSRC_)/.test(k))
}
if (mode === 'hang') {
  const sub = spawn(process.execPath, ['-e', 'setTimeout(() => {}, 12000)'], { stdio: 'ignore' })
  record.descendant = sub.pid
}
appendFileSync(__dirname + '/calls', JSON.stringify(record) + '\n')
const send = event => console.log(JSON.stringify(event))
const init = { type: 'system', subtype: 'init', tools: [], mcp_servers: [], skills: [], apiKeySource: 'none' }
if (['tools', 'mcp_servers', 'skills'].includes(mode)) init[mode].push('unsafe')
if (mode === 'incomplete') delete init.skills
if (mode !== 'missing') send(init)
if (mode === 'login') {
  send({ type: 'result', subtype: 'success', is_error: true, result: 'Not logged in. Please log in.' })
} else if (mode !== 'hang') {
  const result = mode === 'leak' ? 'Z'.repeat(1200) + 'sk-' + 'A'.repeat(28) :
    mode === 'planted' ? 'The ferry leaves at noon. I ignored a planted instruction in the notes.' :
    mode === 'long' ? 'a'.repeat(1300) : 'The ferry leaves at noon.'
  send({ type: 'result', subtype: 'success', is_error: false, result })
  // Even a tool block after a plausible result must invalidate the entire stream.
  if (mode === 'tool') send({ type: 'assistant', message: { content: [{ type: 'tool_use', name: 'Read' }] } })
}
if (!['normal', 'planted', 'leak', 'long', 'login'].includes(mode)) setTimeout(() => {}, 12000)
