function copyWithTextarea(text) {
  const previous = document.activeElement
  const ta = document.createElement('textarea')
  ta.value = text
  ta.setAttribute('readonly', '')
  ta.style.position = 'fixed'
  ta.style.opacity = '0'
  document.body.appendChild(ta)
  try {
    ta.select()
    if (!document.execCommand('copy')) throw new Error('copy failed')
  } finally {
    ta.remove()
    if (previous && previous.focus) previous.focus({ preventScroll: true })
  }
}

// navigator.clipboard needs a secure context; fall back to execCommand
// outside one (a self-hosted instance on plain http) and when it refuses.
// Resolves when the text was copied, rejects when both ways failed.
export function copyText(text) {
  if (navigator.clipboard && window.isSecureContext) {
    return navigator.clipboard.writeText(text).catch(() => copyWithTextarea(text))
  }
  return new Promise(resolve => { copyWithTextarea(text); resolve() })
}
