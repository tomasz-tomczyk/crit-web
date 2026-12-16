// Responses (GitHub-style PR reviews): the response history list in the
// comments panel, the "Pending" badge on the viewer's draft comments, and the
// submit buttons of a new-comment form. Shared by files mode
// (document-renderer.js) and preview mode (preview-mode.js). The Finish
// review control itself is the ResponseControl hook in review_live.html.heex.
//
// Markup and class names follow crit's web/crit-response.js. crit-web drops
// `.crit-response-origin` ("via web"): it shows its own responses.

import { botDisplayName, isBotAuthor, withBotLabel } from "./author-badge.js"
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

// The history verb: "approved", "requested changes", "commented".
export function responseVerb(state) {
  const s = STATES[state]
  return s ? s.verb : 'responded'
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

const SVG_NS = 'http://www.w3.org/2000/svg'

function svgEl(tag, attrs) {
  const el = document.createElementNS(SVG_NS, tag)
  for (const [k, v] of Object.entries(attrs)) el.setAttribute(k, v)
  return el
}

// The verdict icon (same SVG as the dialog rows). Its colour comes from the
// parent's `--crit-response-verdict`.
export function buildVerdictIcon(state) {
  const svg = svgEl('svg', { class: 'crit-response-icon', viewBox: '0 0 16 16', width: '16', height: '16', 'aria-hidden': 'true' })
  if (state === 'approved' || state === 'changes_requested') {
    svg.appendChild(svgEl('circle', { cx: '8', cy: '8', r: '7', fill: 'currentColor' }))
    const d = state === 'approved' ? 'M5 8.3l2 2 4-4.4' : 'M5.6 5.6l4.8 4.8M10.4 5.6l-4.8 4.8'
    const ink = { class: 'crit-response-icon-ink', d, fill: 'none', 'stroke-width': '1.7', 'stroke-linecap': 'round' }
    if (state === 'approved') ink['stroke-linejoin'] = 'round'
    svg.appendChild(svgEl('path', ink))
  } else {
    svg.appendChild(svgEl('path', {
      d: 'M3 2.75h10A1.25 1.25 0 0 1 14.25 4v6.5A1.25 1.25 0 0 1 13 11.75H7.5L4.5 14v-2.25H3A1.25 1.25 0 0 1 1.75 10.5V4A1.25 1.25 0 0 1 3 2.75z',
      fill: 'none', stroke: 'currentColor', 'stroke-width': '1.5', 'stroke-linejoin': 'round',
    }))
  }
  return svg
}

// The author of a history entry: the name, plus the bot label for a
// service account (name without "[bot]", full name in the title).
function buildHistoryAuthor(r) {
  const login = (r && r.author) || 'Reviewer'
  const name = document.createElement('span')
  name.className = 'crit-author-name'
  name.textContent = isBotAuthor(r) ? botDisplayName(login) : login
  return withBotLabel(name, r, login)
}

// Icon, then "<author> <verb> round N <time>", then the summary.
export function buildHistoryItem(r) {
  const state = r.state || 'unknown'
  const li = document.createElement('li')
  li.className = 'crit-response-item crit-response-item--' + state
  li.dataset.responseId = r.id || ''
  li.appendChild(buildVerdictIcon(state))

  // Parts are separated by a space text node, so the head reads "Ana
  // approved round 3" for screen readers and textContent (flex ignores it).
  const parts = [buildHistoryAuthor(r)]

  const verb = document.createElement('span')
  verb.className = 'crit-response-verb crit-response-verb--' + state
  verb.textContent = responseVerb(state)
  parts.push(verb)

  if (r.review_round >= 1) {
    const round = document.createElement('span')
    round.className = 'crit-response-round'
    round.textContent = 'round ' + r.review_round
    parts.push(round)
  }

  if (r.submitted_at) {
    const time = document.createElement('time')
    time.className = 'crit-response-time'
    time.dateTime = r.submitted_at
    const d = new Date(r.submitted_at)
    time.title = isNaN(d.getTime()) ? r.submitted_at : d.toLocaleString()
    time.textContent = formatTime(r.submitted_at)
    parts.push(time)
  }

  const head = document.createElement('p')
  head.className = 'crit-response-item-head'
  parts.forEach((part, i) => {
    if (i > 0) head.appendChild(document.createTextNode(' '))
    head.appendChild(part)
  })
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
// `newId` marks a response that just arrived, so it slides in.
export function renderHistory(section, responses, newId) {
  if (!section) return
  const list = section.querySelector('.crit-response-list')
  if (!list) return
  const ordered = newestFirst(responses)
  list.replaceChildren(...ordered.map(r => {
    const li = buildHistoryItem(r)
    if (newId != null && String(r.id) === String(newId)) li.classList.add('is-new')
    return li
  }))
  section.hidden = ordered.length === 0
  const count = section.querySelector('.crit-response-history-count')
  if (count) count.textContent = String(ordered.length)
}

// ---- Pending badge ----------------------------------------------------------

export function appendPendingBadge(container, comment) {
  if (!comment || comment.pending !== true) return
  const badge = document.createElement('span')
  badge.className = 'crit-pending-badge'
  badge.title = 'Only you can see this until you finish your review'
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
