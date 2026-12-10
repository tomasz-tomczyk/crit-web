import { test } from 'node:test'
import assert from 'node:assert/strict'
import { install } from './support/dom.mjs'
import { importModule } from './support/modules.mjs'

install()
const badges = await importModule('js/author-badge.js')

test('a service-account comment gets a bot badge after the author', () => {
  const header = document.createElement('div')
  badges.appendBotBadge(header, { author_type: 'service_account', author_display_name: 'ci-agent[bot]' })
  assert.equal(header.children.length, 1)
  const [badge] = header.children
  assert.equal(badge.className, 'crit-author-badge crit-author-badge--bot')
  assert.equal(badge.textContent, 'bot')
})

test('user and anonymous comments get no bot badge', () => {
  for (const author_type of ['user', 'identity', undefined]) {
    const header = document.createElement('div')
    badges.appendBotBadge(header, { author_type, author_display_name: 'someone[bot]' })
    assert.equal(header.children.length, 0)
  }
  assert.equal(badges.isBotAuthor(null), false)
})
