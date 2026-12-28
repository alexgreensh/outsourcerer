import { createRelay } from './relay.mjs'
import { listen } from './http.mjs'

let relay
process.on('disconnect', () => {
  if (relay?.server.listening) relay.command('close', {})
})
process.on('message', async ({ action, args, id }) => {
  try {
    if (action === 'start') {
      relay = createRelay(args.origin, args.room)
      process.send({ id, value: await listen(relay.server) })
    } else {
      const value = relay.command(action, args)
      process.send({ id, value })
      if (action === 'close') process.disconnect()
    }
  } catch {
    process.send({ id, error: true })
  }
})
