// A comment written by a service account (an org's agent) gets a "bot"
// badge after its author name. The name itself already ends in "[bot]".

export function isBotAuthor(c) {
  return !!c && c.author_type === 'service_account'
}

export function buildBotBadge() {
  const badge = document.createElement('span')
  badge.className = 'crit-author-badge crit-author-badge--bot'
  badge.title = 'Service account'
  badge.textContent = 'bot'
  return badge
}

export function appendBotBadge(container, c) {
  if (isBotAuthor(c)) container.appendChild(buildBotBadge())
}
