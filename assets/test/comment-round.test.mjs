import { test } from 'node:test'
import assert from 'node:assert/strict'
import { importModule } from './support/modules.mjs'

const { stampRound, roundForPayload, isStaleDraft } = await importModule('js/comment-round.js')

test('a form opened on round 1 still sends round 1 after a reconnect moves the page to round 2', () => {
  const ctx = { reviewRound: 1 }
  const form = stampRound({ startLine: 3, endLine: 4 }, ctx.reviewRound)

  ctx.reviewRound = 2 // init after reconnect

  assert.equal(roundForPayload(form, ctx.reviewRound), 1)
})

test('stamping keeps the round a form already has', () => {
  const form = stampRound({ reviewRound: 1 }, 2)
  assert.equal(form.reviewRound, 1)
})

test('a form with no round (file or review form) sends the page round', () => {
  assert.equal(roundForPayload({ scope: 'review' }, 2), 2)
})

test('a draft from another round is stale', () => {
  assert.equal(isStaleDraft({ round: 1 }, 2), true)
  assert.equal(isStaleDraft({ round: 2 }, 2), false)
})

test('a draft saved before rounds were stored counts as current', () => {
  assert.equal(isStaleDraft({}, 2), false)
  assert.equal(isStaleDraft({ round: null }, 2), false)
})
