import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'

// The party quiz bank is shipped as a bundled JSON resource and decoded by
// `PartyQuizBank` in App/Entertainment.swift. Swift/XCTest cannot run on the
// Windows workstation, so this mirrors the decoder's contract locally: a wrong
// shape, a duplicated option or a bad answer index would silently drop a
// question (or the whole bank) on the device. Keep it in step with the Swift
// filter in `Entertainment.swift` and `PartyCard.voiceChoice`.

const bank = JSON.parse(readFileSync(new URL('../App/PartyQuizBank.json', import.meta.url), 'utf8'))

// The eight concrete quiz categories the engine can address by index. The ninth
// entry ("Смешанная подборка") is the whole-bank mix and has no category key.
const categories = ['general', 'cinema', 'music', 'nostalgia', 'school', 'aughts', 'tens', 'facts']
const allowed = new Set(categories)
const difficulties = new Set(['easy', 'medium'])
const fields = ['id', 'category', 'difficulty', 'text', 'answers', 'correct', 'explanation', 'source']

// ASmall transliteration of VoiceIntentParser.normalize: case-fold, keep only
// alphanumerics, collapse whitespace and fold ё to е. Two options that collide
// under this rule are indistinguishable to voice answers.
function normalize(value) {
  const folded = value.toLowerCase()
  let mapped = ''
  for (const ch of folded) {
    if (/\p{L}|\p{N}/u.test(ch)) mapped += ch
    else mapped += ' '
  }
  return mapped.replace(/\s+/g, ' ').trim().replace(/ё/g, 'е')
}

test('The quiz bank keeps the versioned shape the app decodes', () => {
  assert.equal(typeof bank, 'object')
  assert.equal(bank.version, 1, 'the decoder only accepts version 1')
  assert.ok(Array.isArray(bank.questions), 'questions must be an array')
  assert.ok(bank.questions.length >= 37, 'never shrink below the landed bank')
})

test('Every question satisfies the PartyQuizBank decoder contract', () => {
  const ids = new Set()
  const texts = new Set()
  for (const q of bank.questions) {
    const where = `question ${q && q.id ? q.id : '<no id>'}`
    assert.deepEqual(Object.keys(q), fields, `${where}: exact key set and order`)
    assert.equal(typeof q.id, 'string', `${where}: id`)
    assert.ok(!ids.has(q.id), `${where}: duplicate id`)
    ids.add(q.id)
    assert.ok(allowed.has(q.category), `${where}: unknown category ${q.category}`)
    assert.ok(difficulties.has(q.difficulty), `${where}: difficulty ${q.difficulty}`)
    assert.equal(typeof q.text, 'string', `${where}: text`)
    assert.ok(q.text.trim().length > 0, `${where}: empty text`)
    const text = normalize(q.text)
    assert.ok(!texts.has(text), `${where}: duplicate question text`)
    texts.add(text)
    assert.ok(Array.isArray(q.answers), `${where}: answers array`)
    assert.ok(q.answers.length === 3 || q.answers.length === 4, `${where}: 3-4 answers`)
    assert.ok(q.answers.every(a => typeof a === 'string' && a.trim().length > 0), `${where}: empty option`)
    const distinct = new Set(q.answers.map(normalize))
    assert.equal(distinct.size, q.answers.length, `${where}: options collide after normalization`)
    assert.ok(Number.isInteger(q.correct), `${where}: correct must be an integer`)
    assert.ok(q.correct >= 0 && q.correct < q.answers.length, `${where}: correct index out of range`)
    assert.equal(typeof q.explanation, 'string', `${where}: explanation`)
    assert.ok(q.explanation.trim().length > 0, `${where}: empty explanation`)
    assert.match(q.source, /^https:\/\//, `${where}: source must be an https URL`)
  }
})

test('The correct answer is not parked at a single index', () => {
  const spread = [0, 0, 0, 0]
  for (const q of bank.questions) spread[q.correct]++
  // A bank where every answer is index 0 is a memorisation bug, not a quiz.
  const used = spread.filter(n => n > 0).length
  assert.ok(used >= 3, `the correct option sits at only ${used} distinct positions`)
})

test('Every concrete category has questions to build a round from', () => {
  for (const category of categories) {
    const count = bank.questions.filter(q => q.category === category).length
    assert.ok(count >= 1, `category ${category} has no questions`)
  }
})
