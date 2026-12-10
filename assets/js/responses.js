// Responses (GitHub-style PR reviews): the response history list in the
// comments panel, the "Pending" badge on the viewer's draft comments, and the
// submit buttons of a new-comment form. Shared by files mode
// (document-renderer.js) and preview mode (preview-mode.js).
//
// Markup and class names follow crit's web/crit-response.js
// (buildHistoryItem / renderHistory). crit-web drops `.crit-response-origin`:
// it shows its own responses.

import { buildBotLabel, isBotAuthor } from "./author-badge.js"
import { formatTime } from "./format-time.js"

const STATES = {
  commented: { label: 'Comment', verb: 'commented' },
  approved: { label: 'Approve', verb: 'approved' },
  changes_requested: { label: 'Request changes', verb: 'requested changes' },
}

// "Comment", "Approve", "Request changes".
export function stateLabel(state) {
  const s = STATES[state]
  return s ? s.label : String(state || '')
}

// The one-line history text: "Ana approved round 3".
export function describeResponse(r) {
  const s = STATES[r && r.state]
  const who = (r && r.author) || 'Reviewer'
  const verb = s ? s.verb : 'responded'
  const round = r && r.review_round >= 1 ? ' round ' + r.review_round : ''
  return who + ' ' + verb + round
}

// Responses arrive oldest first; a reverse keeps ties stable.
export function newestFirst(responses) {
  return (Array.isArray(responses) ? responses.slice() : []).reverse()
}

// Appends `response` unless one with its id is already listed (a reconnect
// can replay the event).
export function appendResponse(responses, response) {
  const list = Array.isArray(responses) ? responses : []
  if (!response) return list
  if (list.some(r => String(r.id) === String(response.id))) return list
  return list.concat(response)
}

// Replaces comments with the same id, appends the rest. The submitter's
// drafts become published cards; other viewers see them for the first time.
export function upsertComments(comments, incoming) {
  const list = Array.isArray(comments) ? comments.slice() : []
  for (const c of incoming || []) {
    const idx = list.findIndex(x => String(x.id) === String(c.id))
    if (idx >= 0) list[idx] = c
    else list.push(c)
  }
  return list
}

export function hasPendingComments(comments) {
  return Array.isArray(comments) && comments.some(c => c && c.pending === true)
}

// ---- History list -----------------------------------------------------------

export function buildHistoryItem(r) {
  const state = r.state || 'unknown'
  const li = document.createElement('li')
  li.className = 'crit-response-item crit-response-item--' + state
  li.dataset.responseId = r.id || ''

  const head = document.createElement('div')
  head.className = 'crit-response-item-head'

  const badge = document.createElement('span')
  badge.className = 'crit-response-state-badge crit-response-state-badge--' + state
  badge.textContent = stateLabel(r.state)
  head.appendChild(badge)

  const text = document.createElement('span')
  text.className = 'crit-response-item-text'
  text.textContent = describeResponse(r)
  head.appendChild(text)

  if (isBotAuthor(r)) head.appendChild(buildBotLabel())

  if (r.submitted_at) {
    const time = document.createElement('time')
    time.className = 'crit-response-time'
    time.dateTime = r.submitted_at
    const d = new Date(r.submitted_at)
    time.title = isNaN(d.getTime()) ? r.submitted_at : d.toLocaleString()
    time.textContent = formatTime(r.submitted_at)
    head.appendChild(time)
  }
  li.appendChild(head)

  if (r.body) {
    const body = document.createElement('p')
    body.className = 'crit-response-body'
    body.textContent = r.body
    li.appendChild(body)
  }
  return li
}

// The empty, hidden history section. Callers insert it between the panel
// header and `.comments-panel-body`, then fill it with renderHistory.
export function buildHistorySection() {
  const section = document.createElement('section')
  section.className = 'crit-response-history'
  section.id = 'responseHistory'
  section.setAttribute('aria-labelledby', 'responseHistoryHeading')
  section.hidden = true

  const heading = document.createElement('h3')
  heading.className = 'crit-response-history-heading'
  heading.id = 'responseHistoryHeading'
  heading.appendChild(document.createTextNode('Responses '))
  const count = document.createElement('span')
  count.className = 'crit-response-history-count'
  count.textContent = '0'
  heading.appendChild(count)
  section.appendChild(heading)

  const list = document.createElement('ol')
  list.className = 'crit-response-list'
  section.appendChild(list)
  return section
}

// Fills the section newest first and hides it while there are no responses.
export function renderHistory(section, responses) {
  if (!section) return
  const list = section.querySelector('.crit-response-list')
  if (!list) return
  const ordered = newestFirst(responses)
  list.replaceChildren(...ordered.map(buildHistoryItem))
  section.hidden = ordered.length === 0
  const count = section.querySelector('.crit-response-history-count')
  if (count) count.textContent = String(ordered.length)
}

// ---- Pending badge ----------------------------------------------------------

export function appendPendingBadge(container, comment) {
  if (!comment || comment.pending !== true) return
  const badge = document.createElement('span')
  badge.className = 'crit-pending-badge'
  badge.title = 'Only you can see this until you submit your response'
  badge.textContent = 'Pending'
  container.appendChild(badge)
}

// ---- New-comment form buttons ----------------------------------------------

export function primaryResponseLabel(hasPending) {
  return hasPending ? 'Add to response' : 'Start a response'
}

// The add_comment `mode` for a form's primary action (button or
// Ctrl/Cmd+Enter): a draft when the viewer can respond, else none (the
// anonymous single "Comment" button, which sends no mode).
export function primaryMode(canRespond) {
  return canRespond ? 'pending' : undefined
}

// The submit buttons for a new-comment form, in DOM order. `submit(mode)` gets
// "single", "pending", or undefined (anonymous). The primary button carries
// `data-response-primary` so syncPrimaryLabels can relabel it once the viewer
// has a draft.
export function buildSubmitButtons({ canRespond, hasPending, submit }) {
  const primary = document.createElement('button')
  primary.type = 'button'
  primary.className = 'btn btn-sm btn-primary'
  if (!canRespond) {
    primary.textContent = 'Comment'
    primary.addEventListener('click', () => submit(undefined))
    return [primary]
  }
  const single = document.createElement('button')
  single.type = 'button'
  single.className = 'btn btn-sm'
  single.textContent = 'Add single comment'
  single.addEventListener('click', () => submit('single'))

  primary.dataset.responsePrimary = ''
  primary.textContent = primaryResponseLabel(hasPending)
  primary.addEventListener('click', () => submit('pending'))
  return [single, primary]
}

// Relabels every open form's primary button ("Start a response" →
// "Add to response") after the viewer's drafts change.
export function syncPrimaryLabels(root, hasPending) {
  if (!root) return
  const label = primaryResponseLabel(hasPending)
  root.querySelectorAll('[data-response-primary]').forEach(btn => {
    if (btn.textContent !== label) btn.textContent = label
  })
}
