// Comment and response times: local "HH:MM". Shared by the comment cards
// (comments-panel.js) and the response history (responses.js).
export function formatTime(isoStr) {
  if (!isoStr) return ""
  const d = new Date(isoStr)
  if (isNaN(d.getTime())) return ""
  return d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })
}
