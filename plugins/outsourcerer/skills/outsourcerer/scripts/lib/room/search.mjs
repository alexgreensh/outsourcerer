import { workerData, parentPort } from 'node:worker_threads'

const words = text => text.toLowerCase().match(/[\p{L}\p{N}]{2,}/gu) || []
function scoreLine(question) {
  const terms = new Set(words(question.replace(/@[\w-]+-agent/gi, ''))
    .filter(w => !['is','what','when','where','which','how','can','the','of','are','in','do','you','to','our'].includes(w)))
  return line => new Set(words(line).filter(w => terms.has(w))).size
}

export function passages(notes, question) {
  const score = scoreLine(question)
  const hits = []
  for (let i = 0; i < notes.length; i++) {
    const points = score(notes[i])
    if (points) hits.push({ i, points })
  }
  hits.sort((a, b) => b.points - a.points)
  const seen = new Set(), lines = []
  let remaining = 40000
  function add(i) {
    if (!remaining || !notes[i] || seen.has(i)) return
    seen.add(i)
    const line = [...notes[i]].slice(0, remaining)
    lines.push(line.join(''))
    remaining = Math.max(0, remaining - line.length - 1)
  }
  for (const { i } of hits) {
    add(i)
    add(i - 1)
    add(i + 1)
    if (!remaining) break
  }
  // A follow-up may have no matching words of its own.
  for (let i = 0; remaining && i < notes.length; i++) add(i)
  return lines.join('\n')
}

if (parentPort) {
  const score = scoreLine(workerData.question)
  let best = 0, passage
  for (const note of workerData.notes) {
    const points = score(note)
    if (points > best) {
      best = points
      passage = note
    }
  }
  parentPort.postMessage(passage ? 'From my shared notes: ' + passage : 'I found no match in my shared notes.')
}
