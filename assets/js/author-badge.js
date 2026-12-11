// A comment written by a service account (an org's agent) shows like a GitHub
// bot: "@name" without the "[bot]" suffix, then an outlined "bot" label.
// The full name (with "[bot]") stays in the unit's title, and author colours
// still come from it, so they do not change.

// crit-web sends author_type; a name ending in "[bot]" also counts (people
// can't pick one, see Crit.DisplayName). Same rule as crit.
export function isBotAuthor(c) {
  if (!c) return false
  if (c.author_type === 'service_account') return true
  return /\[bot\]$/i.test(c.author_display_name || c.author || '')
}

// "ci-agent[bot]" -> "ci-agent"
export function botDisplayName(name) {
  return String(name || '').replace(/\s*\[bot\]$/i, '')
}

// The "@name" text of a comment's author chip.
export function authorHandle(c) {
  const name = isBotAuthor(c) ? botDisplayName(c.author_display_name) : c.author_display_name
  return '@' + name
}

// Visible "bot", read as "service account" by screen readers.
export function buildBotLabel() {
  const label = document.createElement('span')
  label.className = 'crit-bot-label'
  const visible = document.createElement('span')
  visible.setAttribute('aria-hidden', 'true')
  visible.textContent = 'bot'
  const sr = document.createElement('span')
  sr.className = 'crit-sr-only'
  sr.textContent = 'service account'
  label.appendChild(visible)
  label.appendChild(sr)
  return label
}

// Wraps the author element in the bot unit for a service account. Returns the
// element to insert: the unit for a bot, `nameEl` itself for anyone else.
// `login` defaults to the comment's author name; a response passes its own.
export function withBotLabel(nameEl, c, login = c && c.author_display_name) {
  if (!isBotAuthor(c)) return nameEl
  const unit = document.createElement('span')
  unit.className = 'crit-author crit-author--bot'
  unit.title = login + ' \u00b7 service account'
  unit.appendChild(nameEl)
  unit.appendChild(buildBotLabel())
  return unit
}
