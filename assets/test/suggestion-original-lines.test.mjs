import { test } from 'node:test'
import assert from 'node:assert/strict'
import { importModule } from './support/modules.mjs'

const { suggestionOriginalLines } = await importModule('js/suggestion-original-lines.js')

// After the agent applies a suggestion the file holds the new text, so the
// removed side must come from the stored anchor (crit#1258).
test('uses the stored anchor over the current file', () => {
  const comment = { start_line: 1, end_line: 1, anchor: 'hello world' }
  assert.deepEqual(suggestionOriginalLines(comment, 'hello\n'), ['hello world'])
})

test('prefers the quote, then the anchor', () => {
  assert.deepEqual(
    suggestionOriginalLines({ start_line: 1, end_line: 2, quote: 'world', anchor: 'hello world\nbye' }, 'x\ny\n'),
    ['world'],
  )
  assert.deepEqual(
    suggestionOriginalLines({ start_line: 1, end_line: 2, anchor: 'hello world\nbye' }, ''),
    ['hello world', 'bye'],
  )
})

test('falls back to the file lines without an anchor', () => {
  const comment = { start_line: 2, end_line: 3 }
  assert.deepEqual(suggestionOriginalLines(comment, 'a\nb\nc\nd'), ['b', 'c'])
  assert.equal(suggestionOriginalLines(comment, ''), undefined)
})

test('skips file-level and old-side comments', () => {
  assert.equal(suggestionOriginalLines({ start_line: 0, end_line: 0, anchor: 'x' }, 'x'), undefined)
  assert.equal(suggestionOriginalLines({ start_line: 1, end_line: 1, side: 'old', anchor: 'x' }, 'x'), undefined)
})
