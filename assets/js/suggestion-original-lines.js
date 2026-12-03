// The lines a ```suggestion fence replaces. Prefer the quote, then the
// anchor (the lines' text when the comment was made), and only then the
// current file: once the agent applies the suggestion, the file holds the
// new text (crit#1258). Same order as crit's suggestionOriginalLines in
// web/crit-comment-card-helpers.js. Undefined for comments that are not on
// new-side lines.
export function suggestionOriginalLines(comment, fileContent) {
  if (!comment || !comment.start_line || !comment.end_line || comment.side) return undefined
  if (comment.quote) return comment.quote.split('\n')
  if (comment.anchor) return comment.anchor.split('\n')
  if (!fileContent) return undefined
  return fileContent.split('\n').slice(comment.start_line - 1, comment.end_line)
}
