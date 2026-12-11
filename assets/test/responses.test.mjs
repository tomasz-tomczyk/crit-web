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
  createElementNS: (_ns, tag) => makeElement(tag),
  createTextNode: (text) => ({ textContent: text }),
}

const responses = await importModule('js/responses.js')

const ana = { id: 'r1', review_round: 3, state: 'approved', body: null, author: 'Ana', author_type: 'user', submitted_at: '2026-12-10T10:00:00Z' }

test('state labels', () => {
  assert.equal(responses.stateLabel('commented'), 'Comment')
  assert.equal(responses.stateLabel('approved'), 'Approve')
  assert.equal(responses.stateLabel('changes_requested'), 'Request changes')
})

test('history verbs per state', () => {
  assert.equal(responses.responseVerb('approved'), 'approved')
  assert.equal(responses.responseVerb('changes_requested'), 'requested changes')
  assert.equal(responses.responseVerb('commented'), 'commented')
})

test('newest first, without changing the input', () => {
  const list = [{ id: 'a' }, { id: 'b' }, { id: 'c' }]
  assert.deepEqual(responses.newestFirst(list).map(r => r.id), ['c', 'b', 'a'])
  assert.deepEqual(list.map(r => r.id), ['a', 'b', 'c'])
  assert.deepEqual(responses.newestFirst(null), [])
})

test('history item markup: icon, author, verb, round, time, body', () => {
  const li = responses.buildHistoryItem({ ...ana, state: 'changes_requested', body: 'Fix the tests' })
  assert.equal(li.className, 'crit-response-item crit-response-item--changes_requested')
  assert.equal(li.dataset.responseId, 'r1')
  assert.equal(li.children[0].tagName, 'SVG')
  assert.equal(li.children[0].getAttribute('class'), 'crit-response-icon')
  const head = li.querySelector('.crit-response-item-head')
  assert.equal(head.tagName, 'P')
  assert.equal(head.querySelector('.crit-author-name').textContent, 'Ana')
  const verb = head.querySelector('.crit-response-verb')
  assert.equal(verb.className, 'crit-response-verb crit-response-verb--changes_requested')
  assert.equal(verb.textContent, 'requested changes')
  assert.equal(head.querySelector('.crit-response-round').textContent, 'round 3')
  const time = head.querySelector('.crit-response-time')
  assert.equal(time.tagName, 'TIME')
  assert.equal(time.dateTime, ana.submitted_at)
  assert.ok(time.title)
  assert.deepEqual(head.children.filter(c => c.className !== undefined).map(c => c.className),
    ['crit-author-name', 'crit-response-verb crit-response-verb--changes_requested', 'crit-response-round', 'crit-response-time'])
  assert.match(head.textContent, /^Ana requested changes round 3 /)
  assert.equal(li.querySelector('.crit-response-body').textContent, 'Fix the tests')
  assert.equal(li.querySelector('.crit-response-origin'), null)
})

test('no round before the first round, no body paragraph without a summary', () => {
  const li = responses.buildHistoryItem({ ...ana, review_round: 0 })
  assert.equal(li.querySelector('.crit-response-round'), null)
  assert.equal(li.querySelector('.crit-response-body'), null)
})

test('author falls back to Reviewer', () => {
  const li = responses.buildHistoryItem({ ...ana, author: null })
  assert.equal(li.querySelector('.crit-author-name').textContent, 'Reviewer')
})

test('a service account gets the bot unit; people do not', () => {
  const li = responses.buildHistoryItem({ ...ana, author: 'ci[bot]', author_type: 'service_account' })
  const unit = li.querySelector('.crit-author--bot')
  assert.equal(unit.title, 'ci[bot] \u00b7 service account')
  assert.equal(unit.querySelector('.crit-author-name').textContent, 'ci')
  assert.equal(unit.querySelector('.crit-bot-label').textContent, 'botservice account')
  for (const author_type of ['user', undefined]) {
    const human = responses.buildHistoryItem({ ...ana, author_type })
    assert.equal(human.querySelectorAll('.crit-bot-label').length, 0)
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

  responses.renderHistory(section, [ana, { ...ana, id: 'r2', author: 'Bo', state: 'commented', review_round: 4 }], 'r2')
  assert.equal(section.hidden, false)
  assert.equal(section.querySelector('.crit-response-history-count').textContent, '2')
  const items = section.querySelectorAll('.crit-response-item')
  assert.deepEqual(items.map(li => li.dataset.responseId), ['r2', 'r1'])
  assert.ok(items[0].classList.contains('is-new'))
  assert.ok(!items[1].classList.contains('is-new'))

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
  assert.equal(header.children[0].title, 'Only you can see this until you finish your review')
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
