// Which review round a new comment's line numbers belong to.
//
// The author can share a new round while a page is open. Line numbers picked
// on the old text point at the wrong lines in the new one, so the server
// rejects a line comment whose round is not current. A form keeps the round
// of the page it was opened on, even after a reconnect re-renders the page
// with the new round.

// Stamp the round once, when the form opens.
export function stampRound(form, currentRound) {
  if (form.reviewRound == null) form.reviewRound = currentRound
  return form
}

// The round to send with add_comment. File and review forms carry no line
// numbers; the page's round is fine for them.
export function roundForPayload(form, currentRound) {
  return form.reviewRound ?? currentRound
}

// A saved line draft from another round. Drafts saved before rounds were
// stored have no round: treat them as current.
export function isStaleDraft(draft, currentRound) {
  return Number.isInteger(draft.round) && draft.round !== currentRound
}
