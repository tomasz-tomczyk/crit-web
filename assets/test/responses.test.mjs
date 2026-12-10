import { test } from 'node:test'
import assert from 'node:assert/strict'
import { importModule } from './support/modules.mjs'

// A small DOM: enough elements for the history list and form buttons
// (class/attribute queries, text, events).
function makeElement(tag) {
  const attrs = new Map()
  const listeners = {}
  const el = {
    tagName: tag.toUpperCase(), className: '', id: '', dataset: {}, hidden: false,
    title: '', type: '', dateTime: '', children: [], _text: '',
    get textContent() {
      return this.children.length ? this.children.map(c => c.textContent).join('') : this._text
    },
    set textContent(v) { this.children = []; this._text = String(v) },
    appendChild(child) { this.children.push(child); return child },
    append(...nodes) { nodes.forEach(n => this.appendChild(n)) },
    replaceChildren(...nodes) { this.children = nodes },
    setAttribute(name, value) { attrs.set(name, String(value)) },
    getAttribute(name) { return attrs.has(name) ? attrs.get(name) : null },
    addEventListener(type, fn) { (listeners[type] ||= []).push(fn) },
    click() { (listeners.click || []).forEach(fn => fn({})) },
    get classList() {
      return {
        add: (c) => { el.className = (el.className + ' ' + c).trim() },
        contains: (c) => el.className.split(/\s+/).includes(c),
      }
    },
    querySelectorAll(selector) { return all(this).filter(n => matches(n, selector)) },
    querySelector(selector) { return this.querySelectorAll(selector)[0] || null },
  }
  return el
}

function all(root) {
  const out = []
  for (const c of root.children || []) {
    out.push(c)
    out.push(...all(c))
  }
  return out
}

function matches(node, selector) {
  if (!node.className && node.className !== '') return false
  if (selector === '[data-response-primary]') return node.dataset && 'responsePrimary' in node.dataset
  if (selector.startsWith('.')) return (node.className || '').split(/\s+/).includes(selector.slice(1))
  return false
}

globalThis.window = globalThis
globalThis.document = {
  createElement: makeElement,
  createTextNode: (text) => ({ textContent: text }),
}

const responses = await importModule('js/responses.js')

const ana = { id: 'r1', review_round: 3, state: 'approved', body: null, author: 'Ana', author_type: 'user', submitted_at: '2026-12-10T10:00:00Z' }

test('state labels', () => {
  assert.equal(responses.stateLabel('commented'), 'Comment')
  assert.equal(responses.stateLabel('approved'), 'Approve')
  assert.equal(responses.stateLabel('changes_requested'), 'Request changes')
})

test('describe text per state', () => {
  assert.equal(responses.describeResponse({ ...ana, state: 'commented' }), 'Ana commented round 3')
  assert.equal(responses.describeResponse(ana), 'Ana approved round 3')
  assert.equal(responses.describeResponse({ ...ana, state: 'changes_requested' }), 'Ana requested changes round 3')
})

test('author falls back to Reviewer', () => {
  assert.equal(responses.describeResponse({ ...ana, author: null }), 'Reviewer approved round 3')
  assert.equal(responses.describeResponse({ ...ana, author: '' }), 'Reviewer approved round 3')
})

test('round is left out when missing', () => {
  assert.equal(responses.describeResponse({ ...ana, review_round: null }), 'Ana approved')
  assert.equal(responses.describeResponse({ ...ana, review_round: undefined }), 'Ana approved')
  assert.equal(responses.describeResponse({ ...ana, review_round: 0 }), 'Ana approved')
})

test('newest first, without changing the input', () => {
  const list = [{ id: 'a' }, { id: 'b' }, { id: 'c' }]
  assert.deepEqual(responses.newestFirst(list).map(r => r.id), ['c', 'b', 'a'])
  assert.deepEqual(list.map(r => r.id), ['a', 'b', 'c'])
  assert.deepEqual(responses.newestFirst(null), [])
})

test('history item markup', () => {
  const li = responses.buildHistoryItem({ ...ana, state: 'changes_requested', body: 'Fix the tests' })
  assert.equal(li.className, 'crit-response-item crit-response-item--changes_requested')
  assert.equal(li.dataset.responseId, 'r1')
  const badge = li.querySelector('.crit-response-state-badge')
  assert.equal(badge.className, 'crit-response-state-badge crit-response-state-badge--changes_requested')
  assert.equal(badge.textContent, 'Request changes')
  assert.equal(li.querySelector('.crit-response-item-text').textContent, 'Ana requested changes round 3')
  const time = li.querySelector('.crit-response-time')
  assert.equal(time.tagName, 'TIME')
  assert.equal(time.dateTime, ana.submitted_at)
  assert.ok(time.title)
  assert.equal(li.querySelector('.crit-response-body').textContent, 'Fix the tests')
  assert.equal(li.querySelector('.crit-response-origin'), null)
})

test('no body paragraph without a summary', () => {
  const li = responses.buildHistoryItem(ana)
  assert.equal(li.querySelector('.crit-response-body'), null)
})

test('bot badge only for service accounts', () => {
  const bot = responses.buildHistoryItem({ ...ana, author: 'ci[bot]', author_type: 'service_account' })
  const badges = bot.querySelectorAll('.crit-author-badge--bot')
  assert.equal(badges.length, 1)
  assert.equal(badges[0].textContent, 'bot')
  for (const author_type of ['user', undefined]) {
    const li = responses.buildHistoryItem({ ...ana, author_type })
    assert.equal(li.querySelectorAll('.crit-author-badge--bot').length, 0)
  }
})

test('history section is hidden when empty and lists newest first', () => {
  const section = responses.buildHistorySection()
  assert.equal(section.id, 'responseHistory')
  assert.equal(section.getAttribute('aria-labelledby'), 'responseHistoryHeading')
  assert.equal(section.hidden, true)

  responses.renderHistory(section, [])
  assert.equal(section.hidden, true)
  assert.equal(section.querySelector('.crit-response-history-count').textContent, '0')

  responses.renderHistory(section, [ana, { ...ana, id: 'r2', author: 'Bo', state: 'commented', review_round: 4 }])
  assert.equal(section.hidden, false)
  assert.equal(section.querySelector('.crit-response-history-count').textContent, '2')
  const items = section.querySelectorAll('.crit-response-item')
  assert.deepEqual(items.map(li => li.dataset.responseId), ['r2', 'r1'])

  responses.renderHistory(section, [])
  assert.equal(section.hidden, true)
  assert.equal(section.querySelectorAll('.crit-response-item').length, 0)
})

test('appendResponse skips a response already listed', () => {
  const once = responses.appendResponse([], ana)
  assert.equal(once.length, 1)
  assert.equal(responses.appendResponse(once, { ...ana }).length, 1)
  assert.equal(responses.appendResponse(undefined, ana).length, 1)
})

test('upsertComments replaces drafts and adds new comments', () => {
  const draft = { id: 'c1', pending: true, body: 'x' }
  const other = { id: 'c2', pending: false }
  const out = responses.upsertComments([draft, other], [{ id: 'c1', pending: false, body: 'x' }, { id: 'c3', pending: false }])
  assert.deepEqual(out.map(c => [c.id, c.pending]), [['c1', false], ['c2', false], ['c3', false]])
  assert.equal(draft.pending, true, 'input list is not changed')
})

test('pending badge only on drafts', () => {
  const header = makeElement('div')
  responses.appendPendingBadge(header, { pending: false })
  responses.appendPendingBadge(header, { response_id: 'r1' })
  assert.equal(header.children.length, 0)
  responses.appendPendingBadge(header, { pending: true })
  assert.equal(header.children.length, 1)
  assert.equal(header.children[0].className, 'crit-pending-badge')
  assert.equal(header.children[0].textContent, 'Pending')
  assert.equal(header.children[0].title, 'Only you can see this until you submit your response')
})

test('anonymous readers get one Comment button that sends no mode', () => {
  const sent = []
  const buttons = responses.buildSubmitButtons({ canRespond: false, hasPending: false, submit: m => sent.push(m) })
  assert.deepEqual(buttons.map(b => b.textContent), ['Comment'])
  buttons[0].click()
  assert.deepEqual(sent, [undefined])
  assert.equal(responses.primaryMode(false), undefined)
})

test('signed-in readers get single and response buttons', () => {
  const sent = []
  const buttons = responses.buildSubmitButtons({ canRespond: true, hasPending: false, submit: m => sent.push(m) })
  assert.deepEqual(buttons.map(b => b.textContent), ['Add single comment', 'Start a response'])
  assert.deepEqual(buttons.map(b => b.className), ['btn btn-sm', 'btn btn-sm btn-primary'])
  buttons[0].click()
  buttons[1].click()
  assert.deepEqual(sent, ['single', 'pending'])
  assert.equal(responses.primaryMode(true), 'pending')

  const withDraft = responses.buildSubmitButtons({ canRespond: true, hasPending: true, submit() {} })
  assert.equal(withDraft[1].textContent, 'Add to response')
})

test('syncPrimaryLabels relabels open forms', () => {
  const root = makeElement('div')
  root.append(...responses.buildSubmitButtons({ canRespond: true, hasPending: false, submit() {} }))
  responses.syncPrimaryLabels(root, true)
  assert.deepEqual(root.children.map(b => b.textContent), ['Add single comment', 'Add to response'])
  responses.syncPrimaryLabels(root, false)
  assert.equal(root.children[1].textContent, 'Start a response')
  assert.equal(responses.hasPendingComments([{ pending: true }]), true)
  assert.equal(responses.hasPendingComments([{ pending: false }, {}]), false)
})
