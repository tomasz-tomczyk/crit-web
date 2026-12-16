import { test } from 'node:test'
import assert from 'node:assert/strict'
import { install } from './support/dom.mjs'
import { importModule } from './support/modules.mjs'

install()
const badges = await importModule('js/author-badge.js')

const bot = { author_type: 'service_account', author_display_name: 'ci-agent[bot]' }

test('a service account shows as @name without [bot], then a bot label', () => {
  assert.equal(badges.authorHandle(bot), '@ci-agent')

  const name = document.createElement('span')
  name.className = 'comment-author-badge'
  name.textContent = badges.authorHandle(bot)
  const unit = badges.withBotLabel(name, bot)

  assert.equal(unit.className, 'crit-author crit-author--bot')
  assert.equal(unit.title, 'ci-agent[bot] · service account')
  assert.equal(unit.children.length, 2)
  assert.equal(unit.children[0], name)

  const label = unit.children[1]
  assert.equal(label.className, 'crit-bot-label')
  const [visible, sr] = label.children
  assert.equal(visible.textContent, 'bot')
  assert.equal(visible.getAttribute('aria-hidden'), 'true')
  assert.equal(sr.className, 'crit-sr-only')
  assert.equal(sr.textContent, 'service account')
})

test('user and anonymous authors keep their name and get no label', () => {
  for (const author_type of ['user', 'identity', undefined]) {
    const c = { author_type, author_display_name: 'Someone' }
    const name = document.createElement('span')
    assert.equal(badges.withBotLabel(name, c), name)
    assert.equal(badges.authorHandle(c), '@Someone')
  }
  assert.equal(badges.isBotAuthor(null), false)
})

test('a name ending in [bot] counts as a bot without author_type', () => {
  assert.equal(badges.isBotAuthor({ author_display_name: 'lint-bot[bot]' }), true)
  assert.equal(badges.isBotAuthor({ author: 'ci[BOT]' }), true)
  assert.equal(badges.authorHandle({ author_display_name: 'lint-bot[bot]' }), '@lint-bot')
})
