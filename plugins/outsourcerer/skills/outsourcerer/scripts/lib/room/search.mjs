// Fixed extractive engine. No plugins, model, path, network or command input.
import { workerData, parentPort } from 'node:worker_threads'

const words = text => text.toLowerCase().match(/[\p{L}\p{N}]{2,}/gu) || []
const terms = new Set(words(workerData.question.replace(/@[\w-]+-agent/gi, ''))
  .filter(w => !['is','what','when','where','which','how','can','the','of','are','in','do','you','to','our'].includes(w)))
let best = 0, passage
for (const note of workerData.notes) {
  const matches = new Set(words(note).filter(w => terms.has(w)))
  if (matches.size > best) {
    best = matches.size
    passage = note
  }
}
parentPort.postMessage(passage ? 'From my shared notes: ' + passage : 'I found no match in my shared notes.')
