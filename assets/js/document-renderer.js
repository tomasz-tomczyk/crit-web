import markdownit from "markdown-it"
import { makeDiff, cleanupSemantic, DIFF_DELETE, DIFF_EQUAL, DIFF_INSERT } from "@sanity/diff-match-patch"
import { sanitizeCommentHtml } from "./comment-html"
import { installDocumentSanitizer, sanitizeRenderedHtml } from "./document-html"
import { applyAutoTextDirection } from "./text-direction"
import { copyText } from "./clipboard"
import { authorHandle, withBotLabel } from "./author-badge"
import { appendPendingBadge, appendResponse, buildHistorySection, buildSubmitButtons, hasPendingComments, primaryMode, renderHistory, syncPrimaryLabels, upsertComments } from "./responses"
import { suggestionOriginalLines } from "./suggestion-original-lines"
import {
  commentMd,
  escapeHtml,
  formatTime,
  authorColorIndex,
  linkifyCommentRefsInDom,
  renderMarkdown,
  renderReplyList as sharedRenderReplyList,
  createReplyInput as sharedCreateReplyInput,
  renderCommentCard,
  attachSidebarResizeHandle,
  captureReplyFocus,
  restoreReplyFocus,
} from "./comments-panel"
import { createSettingsPanel } from "./settings-panel"
import { actionForEvent, eventToBinding, getBinding, groupsForMode, isReservedBinding } from "./shortcut-registry"
import { pushMutation, mutationErrorMessage } from "./liveview-mutation"
import { isStaleDraft, roundForPayload, stampRound } from "./comment-round"
import {
  changeRendererSetting,
  codeHighlight,
  configureCodeHighlight,
  displayOptions,
  loadPierre,
  onRendererChange,
  themeType,
  watchCodeBlocks,
  workerPool,
} from "./pierre-runtime"
import { annotationsForCodeFile, createCodeFileView, isOutdatedLineComment, lineCount } from "./code-file-view"
import pierreDOM from "../vendor/crit/crit-pierre-dom.js"
// Pluggable renderers, in crit's load order: the registry needs the glob
// matcher, and the mermaid renderer registers itself with the registry.
import "../vendor/crit/crit-glob-match.js"
import renderers from "../vendor/crit/crit-renderers.js"
import diagramOverlay from "../vendor/crit/crit-diagram-overlay.js"
import "../vendor/crit/crit-renderer-mermaid.js"
import "../vendor/crit/crit-renderer-excalidraw.js"
import remoteImages from "../vendor/crit/crit-remote-images.js"
import selectionToolbar from "../vendor/crit/crit-selection-toolbar.js"
import commentTemplates from "../vendor/crit/crit-comment-templates.js"
import { getSetting, setSetting, themeChoice } from "./review-settings"

// Excalidraw loads rough/freehand/fonts from origin root. This file is
// bundled, so document.currentScript is null; the renderer reads the override
// lazily on first render (after this module body runs).
window.crit = window.crit || {}
window.crit.excalidrawAssetBase = "/"

// The selection toolbar's Comment icon: the blue "+" of the line gutter, as in crit.
const ADD_ICON = '<span class="crit-selection-toolbar-add">+</span>'

// Comment templates come from crit's shared module (vendored), on this page's
// localStorage and files-mode shortcut registry.
commentTemplates.configure({
  storage: {
    get: (key) => { try { return localStorage.getItem(key) } catch (_) { return null } },
    set: (key, value) => { try { localStorage.setItem(key, value) } catch (_) { /* storage blocked or full */ } },
  },
  shortcuts: {
    eventToBinding: eventToBinding,
    // Why a template may not take `binding`: Crit keeps it, or it already
    // does something in files mode.
    refusal: (binding) => {
      if (isReservedBinding(binding)) return binding + ' is reserved by Crit.'
      for (const group of groupsForMode('files')) {
        for (const shortcut of group.shortcuts) {
          if ((shortcut.id ? getBinding(shortcut.id) : shortcut.binding) === binding) {
            return binding + ' already does: ' + shortcut.action + '.'
          }
        }
      }
      return ''
    },
  },
  toast: (message) => showToast(message, 4000),
  // Why a template cannot show in the selection toolbar right now, or ''.
  toolbarBlocked: () => {
    if (getSetting('selectionToolbarEnabled', true) === false) {
      return 'Turn on "Enable selection toolbar" in Settings > Selection toolbar first.'
    }
    if (getSetting('selectionToolbarTemplates', true) === false) {
      return 'Turn off "Hide comment templates" in Settings > Selection toolbar > Advanced first.'
    }
    return ''
  },
})

// ---- Helpers ----------------------------------------------------------------

// Byte-order path compare matching Go sort.Strings and GitHub PR file order.
// localeCompare puts '_' before '.' (foo_test.go before foo.go).
function pathCompare(a, b) {
  const min = Math.min(a.length, b.length)
  for (let i = 0; i < min; i++) {
    const diff = a.charCodeAt(i) - b.charCodeAt(i)
    if (diff !== 0) return diff
  }
  return a.length - b.length
}

// File order for the review list and file tree: folders before files at each
// depth, then byte order per path segment, matching crit's fileSortComparator
// in git mode and GitHub PR diffs. crit-web has no CLI argument order to keep.
function fileSortComparator(a, b) {
  const pa = a.path.split('/'), pb = b.path.split('/')
  const min = Math.min(pa.length, pb.length)
  for (let i = 0; i < min - 1; i++) {
    if (pa[i] !== pb[i]) return pathCompare(pa[i], pb[i])
  }
  if (pa.length !== pb.length) return pb.length - pa.length
  return pathCompare(pa[pa.length - 1], pb[pa.length - 1])
}

const IDENTITY_HUES = [200, 140, 30, 260, 350, 90, 175, 315, 55, 220, 0, 160]

function identityHue(identity) {
  if (!identity) return 200
  let hash = 0
  for (let i = 0; i < identity.length; i++) {
    hash = Math.imul(31, hash) + identity.charCodeAt(i) | 0
  }
  return IDENTITY_HUES[Math.abs(hash) % IDENTITY_HUES.length]
}

function isOwnComment(c, ctx) {
  if (ctx.userId) {
    return c.user_id != null && String(c.user_id) === String(ctx.userId)
  }
  return c.author_identity != null && c.author_identity !== "" && c.author_identity === ctx.identity
}

function canDeleteComment(c, ctx) {
  return isOwnComment(c, ctx) || ctx.isAdmin === true
}

function isReviewOwner(ctx) {
  return ctx.userId !== "" && ctx.reviewOwnerId !== "" && String(ctx.userId) === String(ctx.reviewOwnerId)
}

function slugifyHeading(text) {
  return text
    .toLowerCase()
    .replace(/[^\p{Alphabetic}\p{M}\p{Nd}\p{Pc} -]/gu, "")
    .replace(/ /g, "-")
}

function headingText(inline) {
  return (inline.children || [])
    .filter(child => child.type === "text" || child.type === "code_inline")
    .map(child => child.content)
    .join("")
}

// Scroll/expand/flash a comment card located anywhere in the document, given just its id.
// The comments panel keeps its own copy of each card, even while closed, so
// the card in the document (or review conversation) comes first. When that
// copy is hidden (hide resolved), fall back to the panel copy if the panel is
// open; otherwise there is nothing visible to scroll to.
const COMMENT_LINK_CANCEL_EVENTS = ['wheel', 'touchstart', 'pointerdown', 'keydown']

// Bumped by every comment jump, so a link's settle loop (goToLinkedComment)
// stops when a newer jump starts. (crit: pierreJumpSeq)
let commentJumpSeq = 0

function scrollToCommentRef(id, behavior = 'smooth') {
  commentJumpSeq++
  // A ref may name crit's id (c_…), kept here as external_id.
  id = cardIdForCommentRef(id) || id
  const cards = Array.from(document.querySelectorAll(`.comment-card[data-comment-id="${CSS.escape(id)}"]`))
  const inline = cards.find(c => !c.closest('#commentsPanel'))
  let card = inline && !isHiddenByStyle(inline) ? inline : null
  if (!card) card = cards.find(c => c.closest('#commentsPanel.comments-panel-open')) || null
  if (!card) return
  // Open every closed <details> around the card (file section, and any
  // <details> in the document itself).
  for (let node = card.parentElement; node; node = node.parentElement) {
    if (node.tagName === 'DETAILS' && !node.open) node.open = true
  }
  if (card.classList.contains('collapsed')) {
    card.classList.remove('collapsed')
    commentCollapseOverrides[id] = false
  }
  card.scrollIntoView({ behavior, block: 'center' })
  restartFlash(card, 'comment-ref-flash')
}

// ---- Comment links (crit #1218) ---------------------------------------------
// A comment's link is the page URL with its id as the fragment. The id is
// crit's (c_1a2b3c, external_id here) when the comment came from crit, so a
// link written locally or by an agent works on the share too. Cards carry
// this server's id, so a link's id is looked up before use.
// (crit: commentLinkURL / goToLinkedComment / createCommentLinkButton)

function cardIdForCommentRef(ref) {
  const comments = (__activeCtx && __activeCtx.comments) || []
  const c = comments.find(x => x.id === ref || (x.external_id && x.external_id === ref))
  return c ? c.id : null
}

function commentLinkId(comment) {
  return comment.external_id || comment.id
}

function commentLinkURL(linkId) {
  return location.href.split('#')[0] + '#' + encodeURIComponent(linkId)
}

// Go to the comment a link names. Returns false when no comment has that id,
// so the caller can treat the fragment as a heading instead. On page load,
// code files mount their cards a little later and grow as they highlight,
// which would cut a smooth scroll short. So wait for the card, jump
// instantly, and re-centre it until its position holds still.
function goToLinkedComment(ref) {
  const id = cardIdForCommentRef(ref)
  if (!id) return false
  const inlineCard = () => Array.from(document.querySelectorAll(`.comment-card[data-comment-id="${CSS.escape(id)}"]`))
    .find(c => !c.closest('#commentsPanel'))
  let frames = 0
  let seq = null
  let lastTop = null
  let still = 0
  let cancelled = false
  // The reader scrolling or clicking takes over, as in crit.
  const cancel = () => { cancelled = true }
  const stop = () => COMMENT_LINK_CANCEL_EVENTS.forEach(t => window.removeEventListener(t, cancel, true))
  COMMENT_LINK_CANCEL_EVENTS.forEach(t => window.addEventListener(t, cancel, { capture: true, passive: true }))
  const waitSeq = ++commentJumpSeq
  const step = () => {
    if (cancelled) { stop(); return }
    const card = inlineCard()
    if (seq === null) {
      if (waitSeq !== commentJumpSeq) { stop(); return }
      if (!card && frames++ < 120) { requestAnimationFrame(step); return }
      scrollToCommentRef(id, 'instant')
      seq = commentJumpSeq
      if (!card || isHiddenByStyle(card)) { stop(); return }
    } else if (seq !== commentJumpSeq) {
      stop()
      return
    } else if (card) {
      const top = card.getBoundingClientRect().top
      still = lastTop !== null && Math.abs(top - lastTop) < 1 ? still + 1 : 0
      lastTop = top
      if (still === 0) card.scrollIntoView({ behavior: 'instant', block: 'center' })
    }
    if (card && still < 10 && frames++ < 180) requestAnimationFrame(step)
    else stop()
  }
  step()
  return true
}

const ICON_COMMENT_LINK = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71"/><path d="M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71"/></svg>'
const ICON_COMMENT_LINK_COPIED = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M20 6L9 17l-5-5"/></svg>'

function setCommentLinkButtonState(btn, copied) {
  const label = copied ? 'Link copied' : 'Copy link to comment'
  btn.classList.toggle('comment-link-copied', copied)
  btn.innerHTML = copied ? ICON_COMMENT_LINK_COPIED : ICON_COMMENT_LINK
  btn.title = label
  btn.setAttribute('aria-label', label)
}

function createCommentLinkButton(comment) {
  const linkId = commentLinkId(comment)
  const btn = document.createElement('button')
  btn.type = 'button'
  btn.className = 'comment-link-btn'
  setCommentLinkButtonState(btn, false)
  btn.addEventListener('click', function(e) {
    e.stopPropagation()
    // The address bar shows the link too, for copying by hand.
    history.replaceState(history.state, '', '#' + encodeURIComponent(linkId))
    copyText(commentLinkURL(linkId)).then(() => {
      setCommentLinkButtonState(btn, true)
      setTimeout(() => setCommentLinkButtonState(btn, false), 1500)
    }).catch(() => {})
  })
  return btn
}

// A markdown link to a comment inside a comment body ([see](#c_1a2b3c))
// jumps in-page, also when clicked twice. A comment-ref chip inside the link
// has already handled the click.
document.addEventListener('click', (e) => {
  if (e.defaultPrevented) return
  const a = e.target.closest && e.target.closest('.comment-body a[href^="#"]')
  if (!a) return
  let ref
  try { ref = decodeURIComponent(a.getAttribute('href').slice(1)) } catch { return }
  if (!goToLinkedComment(ref)) return
  e.preventDefault()
  history.replaceState(history.state, '', '#' + encodeURIComponent(ref))
})

// Play a one-shot highlight animation on `el`. Removing the class and
// forcing a reflow restarts the animation when it is already running
// (crit: restartFlash).
function restartFlash(el, className) {
  el.classList.remove(className)
  void el.offsetWidth
  el.classList.add(className)
  el.addEventListener('animationend', function() {
    el.classList.remove(className)
  }, { once: true })
}

// Is el inside an element hidden with display: none (hide resolved, the
// hidden review conversation)? A closed <details> doesn't count: opening it
// shows the card.
function isHiddenByStyle(el) {
  for (let node = el; node && node !== document.body; node = node.parentElement) {
    if (node.hidden) return true
    if (node.tagName !== 'DETAILS' && getComputedStyle(node).display === 'none') return true
  }
  return false
}

// Links between comments and text: a comment reference chip goes to its
// comment, a quoted comment's line label goes to its quote (goToQuote).
// (crit: COMMENT_LINK / followCommentLink)
const COMMENT_LINK = '.comment-ref, .comment-line-ref[role="link"]'
function followCommentLink(link) {
  if (link.dataset.refId) scrollToCommentRef(link.dataset.refId)
  else goToQuote(link.closest('.comment-card').dataset.commentId)
}

document.addEventListener('click', (e) => {
  const link = e.target.closest && e.target.closest(COMMENT_LINK)
  if (link) {
    e.preventDefault()
    followCommentLink(link)
    return
  }
  // A quote highlight goes to its comment. Deferred so a double or triple
  // click that selects text inside the highlight doesn't jump. A link in
  // the highlight keeps its own click, and the innermost highlight wins, so
  // a draft's highlight inside a saved one doesn't jump away from the form.
  if (e.defaultPrevented || e.detail !== 1 || !e.target.closest) return
  if (e.target.closest('a[href]')) return
  const mark = e.target.closest('mark.quote-highlight')
  const quoteId = mark ? (!mark.dataset.commentId.startsWith('draft-') && mark.dataset.commentId) : pierreQuoteAt(e)
  if (quoteId) {
    setTimeout(() => {
      if (window.getSelection().isCollapsed) scrollToCommentRef(quoteId)
    }, 300)
  }
})

// Code files paint quotes inside Pierre's shadow roots as ranges, not
// elements: find the saved comment whose quote is under the pointer from the
// ranges' boxes. An open form's quote has no comment. (crit: pierreQuoteAt)
function pierreQuoteAt(e) {
  const host = pierreHostOf(e)
  return host ? pierreDecorations.quoteAt(host, e.clientX, e.clientY) : null
}
// The Pierre host an event happened in, or null. Call it while the event is
// dispatching: composedPath() is empty afterwards.
function pierreHostOf(e) {
  const inner = e.composedPath ? e.composedPath()[0] : null
  if (!inner || inner.nodeType !== 1 || inner.closest('a[href], button')) return null
  const root = inner.getRootNode()
  return (root && root.host) || null
}

// A highlight pseudo can't set a cursor, so the host under the pointer gets
// data-crit-quote-hover while a saved quote is under it (crit-pierre-dom.js
// unsafeCSS). The ranges are checked at most once a frame, for the latest move.
let quoteHoverHost = null
let quoteHoverMove = null
document.addEventListener('pointermove', (e) => {
  if (e.pointerType === 'touch') return
  if (!quoteHoverMove) {
    requestAnimationFrame(() => {
      const move = quoteHoverMove
      quoteHoverMove = null
      const host = move.host && pierreDecorations.quoteAt(move.host, move.x, move.y) ? move.host : null
      if (host === quoteHoverHost) return
      if (quoteHoverHost) quoteHoverHost.removeAttribute('data-crit-quote-hover')
      if (host) host.setAttribute('data-crit-quote-hover', '')
      quoteHoverHost = host
    })
  }
  quoteHoverMove = { host: pierreHostOf(e), x: e.clientX, y: e.clientY }
}, { passive: true })

document.addEventListener('keydown', (e) => {
  if (e.key !== 'Enter' && e.key !== ' ') return
  const link = e.target.closest && e.target.closest(COMMENT_LINK)
  if (!link) return
  e.preventDefault()
  followCommentLink(link)
})

// Scroll to and flash a comment's quote. In a rendered document the quote is
// a highlight element (a diagram label's is an SVG <tspan>, so match any
// element). In a code file (or markdown source) it is a range in Pierre's
// shadow DOM (goToPierreQuote).
function goToQuote(commentId) {
  const marks = Array.from(document.querySelectorAll(`.quote-highlight[data-comment-id="${CSS.escape(commentId)}"]`))
    .filter(m => !m.closest('#commentsPanel'))
  if (marks.length === 0) {
    goToPierreQuote(commentId)
    return
  }
  for (let node = marks[0].parentElement; node; node = node.parentElement) {
    if (node.tagName === 'DETAILS' && !node.open) node.open = true
  }
  marks.forEach(m => restartFlash(m, 'comment-ref-flash'))
  marks[0].scrollIntoView({ behavior: 'smooth', block: 'center' })
}

// Code files render every line (no virtualization), so a comment's quote is
// drawn whenever its file section is. (crit: goToPierreQuote)
function goToPierreQuote(commentId) {
  const range = pierreDecorations.quoteRange(commentId)
  if (!range) return
  const node = range.startContainer
  const el = node.nodeType === 1 ? node : node.parentElement
  el.scrollIntoView({ behavior: 'smooth', block: 'center' })
  pierreDecorations.flashQuote(commentId)
}

// A quoted comment's line label links to its quote, in a rendered document
// and in a code file. A resolved comment has no quote drawn, and a drifted
// one's quote is gone.
function linkLineRefToQuote(label, comment) {
  if (!comment.quote || comment.resolved || comment.drifted) return
  if (comment.scope === 'file' || comment.scope === 'review') return
  label.tabIndex = 0
  label.setAttribute('role', 'link')
  label.title = 'Go to the quoted text'
}

// ===== Word-Level Diff =====

// Split a line into tokens: words (alphanumeric + underscore) and individual non-word characters.
function tokenize(line) {
  var tokens = []
  var re = /[\w]+|[^\w]/g
  var match
  while ((match = re.exec(line)) !== null) {
    tokens.push(match[0])
  }
  return tokens
}

// Compute word-level diff between two lines using diff-match-patch.
// Returns { oldRanges, newRanges } where each range is [startCharIdx, endCharIdx] in the raw text.
// Returns null if lines are too long, identical, or completely different.
function wordDiff(oldLine, newLine) {
  // Skip for very long lines (perf guard)
  if (oldLine.length > 500 || newLine.length > 500) return null
  // Skip for lines with no spaces and >200 chars (likely minified/binary)
  if (oldLine.length > 200 && !oldLine.includes(' ')) return null
  if (newLine.length > 200 && !newLine.includes(' ')) return null

  // Lines are identical — nothing to highlight
  if (oldLine === newLine) return null

  const diffs = cleanupSemantic(makeDiff(oldLine, newLine))

  // If the diff is a single delete+insert with no equal parts, everything changed
  const hasEqual = diffs.some(d => d[0] === DIFF_EQUAL)
  if (!hasEqual) return null

  // Build character ranges for deletions (oldRanges) and insertions (newRanges)
  const oldRanges = []
  const newRanges = []
  let oldIdx = 0
  let newIdx = 0

  for (const [op, text] of diffs) {
    const len = text.length
    if (op === DIFF_EQUAL) {
      oldIdx += len
      newIdx += len
    } else if (op === DIFF_DELETE) {
      oldRanges.push([oldIdx, oldIdx + len])
      oldIdx += len
    } else if (op === DIFF_INSERT) {
      newRanges.push([newIdx, newIdx + len])
      newIdx += len
    }
  }

  // If no actual changes detected, skip
  if (oldRanges.length === 0 && newRanges.length === 0) return null

  return { oldRanges, newRanges }
}

// Overlay word-diff highlight ranges onto syntax-highlighted HTML.
// Walks the HTML string, tracking visible character position (skipping HTML tags),
// and inserts <span class="cssClass"> wrappers around the character ranges.
function applyWordDiffToHtml(html, ranges, cssClass) {
  if (!ranges || ranges.length === 0) return html

  var result = ''
  var charIdx = 0       // visible character index
  var rangeIdx = 0      // which range we're processing
  var inRange = false   // currently inside a word-diff span
  var i = 0             // position in html string

  while (i < html.length) {
    // Skip HTML tags (don't count them as visible characters).
    // Keep any open word-diff span across tags — closing/reopening at each tag
    // boundary creates empty highlight spans inside nested token markup.
    if (html[i] === '<') {
      var tagEnd = html.indexOf('>', i)
      if (tagEnd === -1) { result += html.slice(i); break }
      result += html.slice(i, tagEnd + 1)
      i = tagEnd + 1
      continue
    }

    // Handle HTML entities (e.g., &amp; &lt; &gt; &quot;) as single visible characters
    var visibleChar
    if (html[i] === '&') {
      var semiIdx = html.indexOf(';', i)
      if (semiIdx !== -1 && semiIdx - i < 10) {
        visibleChar = html.slice(i, semiIdx + 1)
        i = semiIdx + 1
      } else {
        visibleChar = html[i]
        i++
      }
    } else {
      visibleChar = html[i]
      i++
    }

    // Check if we need to open a word-diff span
    if (!inRange && rangeIdx < ranges.length && charIdx >= ranges[rangeIdx][0]) {
      result += '<span class="' + cssClass + '">'
      inRange = true
    }

    result += visibleChar
    charIdx++

    // Check if we need to close a word-diff span
    if (inRange && rangeIdx < ranges.length && charIdx >= ranges[rangeIdx][1]) {
      result += '</span>'
      inRange = false
      rangeIdx++
      // Check if immediately entering next range
      if (rangeIdx < ranges.length && charIdx >= ranges[rangeIdx][0]) {
        result += '<span class="' + cssClass + '">'
        inRange = true
      }
    }
  }

  if (inRange) result += '</span>'
  return result
}

// ===== Suggestion Diff Renderer =====
function renderSuggestionDiff(suggestionContent, originalLines) {
  let sugLines = suggestionContent.replace(/\n$/, '').split('\n')
  let html = '<div class="suggestion-diff">'
  html += '<div class="suggestion-header">Suggested change</div>'

  const origLen = (originalLines && originalLines.length > 0) ? originalLines.length : 0
  const isEmptySuggestion = sugLines.length === 1 && sugLines[0] === '' && origLen > 0
  const sugLen = isEmptySuggestion ? 0 : sugLines.length
  const pairedLen = Math.min(origLen, sugLen)
  // Compute word-level diffs for paired lines
  const delContents = []
  const addContents = []
  for (let i = 0; i < pairedLen; i++) {
    const wd = wordDiff(originalLines[i], sugLines[i])
    if (wd) {
      delContents.push(applyWordDiffToHtml(escapeHtml(originalLines[i]), wd.oldRanges, 'diff-word-del'))
      addContents.push(applyWordDiffToHtml(escapeHtml(sugLines[i]), wd.newRanges, 'diff-word-add'))
    } else {
      delContents.push(escapeHtml(originalLines[i]))
      addContents.push(escapeHtml(sugLines[i]))
    }
  }

  // All deletion lines first (paired + unpaired)
  for (let j = 0; j < origLen; j++) {
    const dc = j < pairedLen ? delContents[j] : escapeHtml(originalLines[j])
    html += '<div class="suggestion-line suggestion-line-del">'
      + '<span class="suggestion-line-sign">\u2212</span>'
      + '<span class="suggestion-line-content">' + dc + '</span></div>'
  }

  // All addition lines (paired + unpaired)
  for (let k = 0; k < sugLen; k++) {
    const ac = k < pairedLen ? addContents[k] : escapeHtml(sugLines[k])
    html += '<div class="suggestion-line suggestion-line-add">'
      + '<span class="suggestion-line-sign">+</span>'
      + '<span class="suggestion-line-content">' + ac + '</span></div>'
  }

  html += '</div>'
  return html
}

;(function() {
  const defaultFence = commentMd.renderer.rules.fence
  commentMd.renderer.rules.fence = function(tokens, idx, options, env, self) {
    const token = tokens[idx]
    const info = token.info ? token.info.trim() : ''
    if (info === 'suggestion') {
      return renderSuggestionDiff(token.content, env && env.originalLines)
    }
    if (defaultFence) {
      return defaultFence(tokens, idx, options, env, self)
    }
    return self.renderToken(tokens, idx, options)
  }
})()

function ensureToastHost() {
  let host = document.querySelector('.mini-toast-host')
  if (host) return host
  host = document.createElement('div')
  host.className = 'mini-toast-host'
  document.body.appendChild(host)
  return host
}

function showToast(message, duration = 3000) {
  const host = ensureToastHost()
  const toast = document.createElement('div')
  toast.className = 'mini-toast'
  toast.textContent = message
  host.appendChild(toast)
  requestAnimationFrame(() => toast.classList.add('mini-toast-visible'))
  trackedSetTimeout(__activeCtx, () => {
    toast.classList.remove('mini-toast-visible')
    trackedSetTimeout(__activeCtx, () => toast.remove(), 300)
  }, duration)
}

function pushCommentMutation(ctx, event, payload, options = {}) {
  return pushMutation(ctx, event, payload, {
    ...options,
    onError(error) {
      // A stale-round reply carries its own text (the lines moved under the
      // reader); any other failure keeps the generic retry message.
      showToast(error?.code === 'stale_round' ? error.message : mutationErrorMessage(), 5000)
      if (options.onError) options.onError(error)
    },
  })
}

function setFormSubmitting(ctx, formObj, submitting) {
  formObj.submitting = submitting
  const form = ctx.el.querySelector('.comment-form[data-form-key="' + formObj.formKey + '"]')
  if (!form) return
  form.setAttribute('aria-busy', String(submitting))
  form.querySelectorAll('button').forEach(button => { button.disabled = submitting })
}

// ---- Multi-form helpers -----------------------------------------------------

function formKey(form) {
  if (form.editingId) return 'edit:' + form.editingId
  const prefix = form.filePath ? form.filePath + ':' : ''
  return prefix + form.startLine + ':' + form.endLine
}

function addForm(ctx, form) {
  form.formKey = formKey(form)
  stampRound(form, ctx.reviewRound)
  const idx = ctx.activeForms.findIndex(f => f.formKey === form.formKey)
  if (idx >= 0) {
    ctx.activeForms[idx] = form
  } else {
    ctx.activeForms.push(form)
  }
}

function removeForm(ctx, key) {
  ctx.activeForms = ctx.activeForms.filter(f => f.formKey !== key)
}

function findFormForEdit(ctx, commentId) {
  return ctx.activeForms.find(f => f.editingId === commentId)
}

// ===== Text Selection → Line Range Mapping =====

// Bottom of the chrome stuck to the top of the viewport (page header and a
// stuck file header), which the selection toolbar must not cover.
function selectionToolbarTopBoundary() {
  const header = document.querySelector('.crit-header')
  let bottom = header ? header.getBoundingClientRect().bottom : 0
  document.querySelectorAll('.file-header').forEach((el) => {
    const rect = el.getBoundingClientRect()
    if (rect.height > 0 && rect.top <= bottom + 1 && rect.bottom > bottom) bottom = rect.bottom
  })
  return bottom
}

function getLineRangeFromSelection(selection) {
  if (!selection || selection.isCollapsed || !selection.toString().trim()) return null
  if (selection.rangeCount === 0) return null
  const range = selection.getRangeAt(0)

  // Walk every commentable element and keep those the range intersects.
  // Direction-agnostic: avoids relying on anchorNode/focusNode, which can
  // snap to non-commentable parent containers when a selection crosses a
  // blank-line boundary (especially in backward drags).
  const candidates = []
  document.querySelectorAll('.line-block[data-file-path]').forEach(function(el) {
    if (el.closest('.comment-form-wrapper') || el.closest('.comment-card')) return
    if (!range.intersectsNode(el)) return
    candidates.push({
      filePath: el.dataset.filePath,
      startLine: parseInt(el.dataset.startLine),
      endLine: parseInt(el.dataset.endLine),
      blockIndex: el.dataset.blockIndex != null ? parseInt(el.dataset.blockIndex) : null,
    })
  })

  if (candidates.length === 0) return null

  const filePath = candidates[0].filePath
  for (let i = 1; i < candidates.length; i++) {
    if (candidates[i].filePath !== filePath) return null
  }

  let startLine = Infinity
  let endLine = -Infinity
  let afterBlockIndex = null
  for (const c of candidates) {
    if (c.startLine < startLine) startLine = c.startLine
    if (c.endLine > endLine) endLine = c.endLine
    if (c.blockIndex != null && (afterBlockIndex == null || c.blockIndex > afterBlockIndex)) {
      afterBlockIndex = c.blockIndex
    }
  }

  return { filePath, startLine, endLine, afterBlockIndex }
}

function closeEmptyForms(ctx, exceptKey) {
  const toClose = []
  ctx.activeForms.forEach(function(f) {
    if (f.formKey === exceptKey) return
    if (f.editingId) return
    const ta = ctx.el.querySelector('.comment-form[data-form-key="' + f.formKey + '"] textarea')
    const text = ta ? ta.value : (f.draftBody || '')
    if (!text.trim()) toClose.push(f)
  })
  toClose.forEach(function(f) { removeForm(ctx, f.formKey) })
}

function openForm(ctx, newForm) {
  rememberKeyboardFocusFromForm(ctx, newForm)
  const fk = formKey(newForm)
  const existing = ctx.activeForms.find(f => f.formKey === fk)
  if (existing) {
    // Picking the same lines again on the page as it is now moves the form
    // onto the current round, as crit does with the file hash.
    existing.reviewRound = ctx.reviewRound
    ctx.selectionStart = newForm.startLine
    ctx.selectionEnd = newForm.endLine
    render(ctx)
    focusCommentTextarea(ctx, existing.formKey)
    return
  }
  closeEmptyForms(ctx, fk)
  closeEmptyReviewForm(ctx)
  addForm(ctx, newForm)
  ctx.selectionStart = newForm.startLine
  ctx.selectionEnd = newForm.endLine
  render(ctx)
  focusCommentTextarea(ctx, newForm.formKey)
  // A new form can open below an existing thread; flash once it is on screen
  // (crit: flash after pierreRevealForm settles).
  if (!newForm.editingId) revealAndFlashNewForm(ctx, newForm.formKey)
}

// A softer accent pulse than a comment-ref jump, so the new form is easy to
// spot without looking like a reference target (crit: flashNewCommentForm).
function flashNewCommentForm(formEl) {
  if (formEl) restartFlash(formEl, 'comment-form-flash')
}

// Wait until the form is mounted, open collapsed <details>, scroll into view
// if needed, then flash. crit ties this to pierreRevealForm's onRevealed;
// crit-web has no Pierre reveal helper.
function revealAndFlashNewForm(ctx, formKey) {
  let frames = 0
  ;(function poll() {
    const form = ctx.el.querySelector('.comment-form[data-form-key="' + CSS.escape(formKey) + '"]')
    const r = form && form.getBoundingClientRect()
    if (r && r.height > 0) {
      for (let node = form.parentElement; node; node = node.parentElement) {
        if (node.tagName === 'DETAILS' && !node.open) node.open = true
      }
      const box = form.getBoundingClientRect()
      if (box.bottom <= 0 || box.top >= window.innerHeight) {
        form.scrollIntoView({ block: 'nearest' })
      }
      flashNewCommentForm(form)
      return
    }
    if (++frames < 60) requestAnimationFrame(poll)
  })()
}

function focusCommentTextarea(ctx, targetFormKey) {
  requestAnimationFrame(() => {
    if (targetFormKey) {
      const ta = ctx.el.querySelector('.comment-form[data-form-key="' + targetFormKey + '"] textarea')
      if (ta) { ta.focus(); return }
    }
    const forms = ctx.el.querySelectorAll('.comment-form textarea')
    if (forms.length > 0) forms[forms.length - 1].focus()
  })
}

function saveOpenFormContent(ctx) {
  for (const formObj of ctx.activeForms) {
    const ta = ctx.el.querySelector('.comment-form[data-form-key="' + formObj.formKey + '"] textarea')
    if (ta) formObj.draftBody = ta.value
  }
}

// ---- Draft autosave ---------------------------------------------------------

let commentCollapseOverrides = {}
let draftTimers = {}

const REVIEW_FORM_KEY = 'review:general'

function isReviewComposeForm(formObj) {
  return formObj.scope === 'review' && !formObj.editingId
}

function getDraftKey(reviewToken, formObj) {
  if (isReviewComposeForm(formObj)) return `crit-draft-${reviewToken}-review`
  const prefix = formObj.filePath ? formObj.filePath + ':' : ''
  return `crit-draft-${reviewToken}-${prefix}${formObj.startLine}-${formObj.endLine}`
}

function saveDraft(reviewToken, body, formObj) {
  const key = getDraftKey(reviewToken, formObj)
  localStorage.setItem(key, JSON.stringify({ body, savedAt: Date.now(), startLine: formObj.startLine, endLine: formObj.endLine, filePath: formObj.filePath || null, scope: formObj.scope || 'line', round: formObj.reviewRound ?? null }))
}

// `round`: the round the form's lines belong to. A draft from another round
// is not offered: its lines may hold other text now.
function loadDraft(reviewToken, formObj, round = null) {
  const key = getDraftKey(reviewToken, formObj)
  const raw = localStorage.getItem(key)
  if (!raw) return null
  try {
    const draft = JSON.parse(raw)
    if (Date.now() - draft.savedAt > 24 * 60 * 60 * 1000) {
      localStorage.removeItem(key)
      return null
    }
    if (round != null && isStaleDraft(draft, round)) return null
    return draft.body
  } catch (_) {
    localStorage.removeItem(key)
    return null
  }
}

function clearDraft(reviewToken, formObj) {
  const key = getDraftKey(reviewToken, formObj)
  if (draftTimers[key]) {
    clearTimeout(draftTimers[key])
    delete draftTimers[key]
  }
  localStorage.removeItem(key)
}

function scheduleDraftSave(reviewToken, body, formObj) {
  const key = getDraftKey(reviewToken, formObj)
  clearTimeout(draftTimers[key])
  draftTimers[key] = setTimeout(() => { saveDraft(reviewToken, body, formObj) }, 500)
}

function flushDrafts(ctx) {
  for (const formObj of ctx.activeForms) {
    const el = ctx.el.querySelector('.comment-form[data-form-key="' + formObj.formKey + '"] textarea')
    if (el && el.value.trim()) {
      saveDraft(ctx.reviewToken, el.value, formObj)
    }
  }
}

// Settings may have reordered, edited or removed templates: redraw the
// template bars of the forms already on the page, Pierre's shadow roots too.
function refreshTemplateBars() {
  const roots = [document, ...Array.from(document.querySelectorAll('diffs-container'))
    .map((host) => host.shadowRoot).filter(Boolean)]
  for (const root of roots) {
    root.querySelectorAll('.comment-template-bar').forEach((bar) => {
      if (typeof bar._populate === 'function') bar._populate()
    })
  }
}

function restoreDrafts(ctx) {
  const prefix = `crit-draft-${ctx.reviewToken}-`
  let restored = false
  const stale = []
  for (let i = 0; i < localStorage.length; i++) {
    const key = localStorage.key(i)
    if (!key || !key.startsWith(prefix)) continue
    try {
      const raw = localStorage.getItem(key)
      if (!raw) continue
      const draft = JSON.parse(raw)

      if (Date.now() - draft.savedAt > 24 * 60 * 60 * 1000) {
        localStorage.removeItem(key)
        continue
      }

      // The general comment box's own draft reopens the box.
      if (draft.scope === 'review') {
        if (ctx.canComment !== false && draft.body && draft.body.trim() && !ctx.activeForms.some(f => f.formKey === REVIEW_FORM_KEY)) {
          ctx.activeForms.push(newReviewComposeForm(draft.body))
          restored = true
        }
        continue
      }

      const startLine = draft.startLine
      const endLine = draft.endLine
      if (!startLine || !endLine) continue

      // A form still open for this draft (reconnect) keeps its own state.
      const openKey = formKey({ startLine, endLine, filePath: draft.filePath || null })
      if (ctx.activeForms.some(form => form.formKey === openKey)) continue

      // Lines picked in an older round may point at other text now.
      if (isStaleDraft(draft, ctx.reviewRound)) {
        if (draft.body && draft.body.trim()) stale.push({ key, body: draft.body })
        continue
      }

      let lineBlocks, totalLines
      if (ctx.multiFile && draft.filePath) {
        const file = ctx.files.find(f => f.path === draft.filePath)
        if (!file) { localStorage.removeItem(key); continue }
        lineBlocks = file.lineBlocks
        totalLines = file.content.split('\n').length
      } else {
        lineBlocks = ctx.lineBlocks
        totalLines = ctx.rawContent.split('\n').length
      }

      if (startLine < 1 || endLine > totalLines) {
        localStorage.removeItem(key)
        continue
      }

      let afterBlockIndex = -1
      for (let bi = 0; bi < lineBlocks.length; bi++) {
        if (lineBlocks[bi].startLine >= startLine && lineBlocks[bi].endLine <= endLine) {
          afterBlockIndex = bi
        }
      }
      if (afterBlockIndex < 0) {
        localStorage.removeItem(key)
        continue
      }

      const formObj = {
        afterBlockIndex,
        startLine,
        endLine,
        editingId: null,
        draftBody: draft.body || '',
        filePath: draft.filePath || null,
      }
      // A reconnect can deliver init while this exact form is still open or
      // awaiting acknowledgement; that case is skipped above, keeping its
      // richer in-memory state (quote, scope, submitting flag) and the
      // durable draft until the mutation's acknowledged success clears it.
      addForm(ctx, formObj)
      restored = true
    } catch (_) {
      localStorage.removeItem(key)
    }
  }
  if (restored) {
    render(ctx)
    showToast('Draft restored')
  }
  if (stale.length > 0) moveStaleDraftsToReviewForm(ctx, stale)
}

function newReviewComposeForm(draftBody = '') {
  return { formKey: REVIEW_FORM_KEY, scope: 'review', filePath: null, startLine: null, endLine: null, editingId: null, draftBody }
}

// Line drafts from an older round don't reopen on their lines: those lines
// may hold other text now. Their text moves into the general comment box,
// whose own saved draft takes it over, and the line drafts are removed. One
// hand-over, so nothing is deleted later that the reader has not seen.
function moveStaleDraftsToReviewForm(ctx, stale) {
  if (ctx.canComment === false) return
  let form = ctx.activeForms.find(f => f.formKey === REVIEW_FORM_KEY)
  if (!form) {
    form = newReviewComposeForm()
    ctx.activeForms.push(form)
  }
  const section = document.getElementById('reviewConversation')
  const ta = section && section.querySelector('.comment-form textarea')
  const saved = loadDraft(ctx.reviewToken, form) || ''
  const current = ta ? ta.value : (saved || form.draftBody || '')
  form.draftBody = [current, ...stale.map(d => d.body)].filter(t => t && t.trim()).join('\n\n')
  saveDraft(ctx.reviewToken, form.draftBody, form)
  stale.forEach(d => localStorage.removeItem(d.key))
  renderReviewConversation(ctx)
  showToast('This review changed since you wrote a draft. Its lines may have moved, so the text is in the general comment box.', 6000)
}

// ===== Keyboard rows =====
// j/k move through rows in page order: rendered document blocks (.line-block)
// and code-file lines (one row per line; the lines live in Pierre's shadow
// DOM). Collapsed files are skipped, as in crit. A row:
//   { filePath, startLine, endLine, blockIndex, el }   document block
//   { filePath, startLine, endLine, code: true }        code line
function documentRows(root, filePath, rows) {
  root.querySelectorAll('.line-block').forEach(el => {
    rows.push({
      el,
      filePath: el.dataset.filePath || filePath || '',
      startLine: parseInt(el.dataset.startLine),
      endLine: parseInt(el.dataset.endLine),
      blockIndex: el.dataset.blockIndex !== undefined ? parseInt(el.dataset.blockIndex) : null,
    })
  })
}

function codeRows(ctx, filePath, rows) {
  const view = ctx._codeViews && ctx._codeViews.get(filePath)
  if (!view || !view.element.isConnected) return
  for (let n = 1; n <= view.lineTotal; n++) {
    rows.push({ code: true, filePath, startLine: n, endLine: n, blockIndex: null })
  }
}

function navRows(ctx) {
  const rows = []
  if (!ctx.multiFile) {
    if (showsCodeView(ctx, ctx.singleFilePath)) codeRows(ctx, ctx.singleFilePath, rows)
    else documentRows(ctx.el, ctx.singleFilePath, rows)
    return rows
  }
  for (const file of ctx.files) {
    if (file.collapsed) continue
    if (!file.orphaned && showsCodeView(ctx, file.path)) {
      codeRows(ctx, file.path, rows)
    } else {
      const section = document.getElementById('file-section-' + CSS.escape(file.path))
      if (section) documentRows(section, file.path, rows)
    }
  }
  return rows
}

// Is a comment on the given row's file? Single-file reviews have one file,
// whatever path (or none) a comment carries.
function sameFile(ctx, commentPath, rowPath) {
  if (!ctx.multiFile) return true
  return (commentPath || null) === (rowPath || null)
}

function targetFromRow(row) {
  const target = { filePath: row.filePath || '' }
  if (row.code) target.code = true
  if (row.blockIndex !== null && row.blockIndex !== undefined) target.blockIndex = String(row.blockIndex)
  target.startLine = String(row.startLine)
  target.endLine = String(row.endLine)
  return target
}

// Stable j/k position across re-renders (row indices alone are not enough).
function rememberKeyboardFocusTarget(ctx, target) {
  if (!target || !target.filePath) return
  ctx.keyboardFocusTarget = target
}

function rememberKeyboardFocusFromForm(ctx, formObj) {
  if (!formObj || !formObj.filePath || formObj.scope === 'file') return
  const target = { filePath: formObj.filePath }
  if (formObj.afterBlockIndex !== null && formObj.afterBlockIndex !== undefined) {
    target.blockIndex = String(formObj.afterBlockIndex)
  } else if (showsCodeView(ctx, formObj.filePath)) {
    target.code = true
  }
  // A code form sits after its end line; j/k continue from there.
  if (formObj.startLine) target.startLine = String(target.code ? formObj.endLine : formObj.startLine)
  if (formObj.endLine) target.endLine = String(formObj.endLine)
  rememberKeyboardFocusTarget(ctx, target)
}

function clearKeyboardFocusTarget(ctx) {
  ctx.keyboardFocusTarget = null
}

function getKeyboardFocusTarget(ctx) {
  if (ctx.keyboardFocusTarget) return ctx.keyboardFocusTarget
  if (ctx.focusedBlockIndex < 0) return null
  const row = navRows(ctx)[ctx.focusedBlockIndex]
  return row && row.filePath ? targetFromRow(row) : null
}

function findRowForFocusTarget(rows, target) {
  if (!target || !target.filePath) return -1
  return rows.findIndex(row => {
    if ((row.filePath || '') !== target.filePath) return false
    if (target.code || row.code) {
      return !!row.code && !!target.code && String(row.startLine) === target.startLine
    }
    if (target.blockIndex !== undefined && row.blockIndex !== null && String(row.blockIndex) === target.blockIndex) return true
    return !!target.startLine && String(row.startLine) === target.startLine &&
      String(row.endLine) === (target.endLine || target.startLine)
  })
}

// Remove every focus cue (document .focused class, code line selection).
function clearFocusMarks(ctx) {
  const prev = ctx.el.querySelector('.line-block.focused')
  if (prev) prev.classList.remove('focused')
  if (!ctx.visualMode) hideCodeSelection(ctx)
}

function codeLineElement(ctx, filePath, line) {
  const view = ctx._codeViews && ctx._codeViews.get(filePath)
  return view ? view.lineElement(line) : null
}

function scrollRowIntoView(el) {
  if (!el) return
  const header = document.querySelector('.crit-header')
  const offset = header ? header.offsetHeight + 16 : 68
  const rect = el.getBoundingClientRect()
  if (rect.top < offset || rect.bottom > window.innerHeight) {
    window.scrollTo({ top: rect.top + window.scrollY - offset, behavior: 'smooth' })
  }
}

// Draw focus on a row: .focused on a document block, Pierre's line selection
// on a code line.
function showRowFocus(ctx, row, scroll) {
  clearFocusMarks(ctx)
  if (row.code) {
    if (!ctx.visualMode) showCodeSelection(ctx, row.filePath, row.startLine, row.endLine)
    if (scroll) scrollRowIntoView(codeLineElement(ctx, row.filePath, row.startLine))
  } else {
    row.el.classList.add('focused')
    if (scroll) scrollRowIntoView(row.el)
  }
}

function restoreKeyboardFocus(ctx) {
  const target = getKeyboardFocusTarget(ctx)
  if (!target) return
  const rows = navRows(ctx)
  const index = findRowForFocusTarget(rows, target)
  if (index < 0) return
  const row = rows[index]
  ctx.focusedBlockIndex = index
  if (ctx.multiFile && row.filePath) ctx.focusedFilePath = row.filePath
  clearFocusMarks(ctx)
  // Keep j/k position while a comment form is open, but don't show the highlight
  // behind the form (textarea focus is the active affordance).
  if (ctx.activeForms.length > 0) return
  showRowFocus(ctx, row, false)
}

function focusBlock(ctx, index, rows = navRows(ctx)) {
  if (index < 0 || index >= rows.length) return
  const row = rows[index]
  ctx.focusedBlockIndex = index
  // Track which file has focus in multi-file mode
  if (ctx.multiFile && row.filePath) ctx.focusedFilePath = row.filePath
  rememberKeyboardFocusTarget(ctx, targetFromRow(row))
  ctx._mouseMovedSinceFocus = false
  showRowFocus(ctx, row, true)
}

function clearFocus(ctx) {
  ctx.focusedBlockIndex = -1
  clearKeyboardFocusTarget(ctx)
  clearFocusMarks(ctx)
  hideCodeSelection(ctx)
}

// The focused row, if any.
function focusedRow(ctx) {
  if (ctx.focusedBlockIndex < 0) return null
  return navRows(ctx)[ctx.focusedBlockIndex] || null
}

function changeNavAnchor(ctx) {
  if (ctx.currentChangeIdx < 0 || ctx.currentChangeIdx >= ctx.changeGroups.length) return null
  const group = ctx.changeGroups[ctx.currentChangeIdx]
  let fileGroupIdx = 0
  for (let i = 0; i < ctx.currentChangeIdx; i++) {
    if (ctx.changeGroups[i].filePath === group.filePath) fileGroupIdx++
  }
  return { filePath: group.filePath, fileGroupIdx }
}

function changeIndexForAnchor(ctx, anchor) {
  if (!anchor) return -1
  let fileGroupIdx = 0
  let last = -1
  for (let i = 0; i < ctx.changeGroups.length; i++) {
    if (ctx.changeGroups[i].filePath !== anchor.filePath) continue
    if (fileGroupIdx === anchor.fileGroupIdx) return i
    fileGroupIdx++
    last = i
  }
  return last
}

function nextLogicalChangeSibling(node) {
  if (node.nextElementSibling) return node.nextElementSibling
  const section = node.parentElement
  if (!section || section.tagName !== 'THEAD') return null
  const table = section.closest('table.native-table')
  return table && table.tBodies.length ? table.tBodies[0].firstElementChild : null
}

function areConsecutiveChangeSiblings(a, b) {
  let node = nextLogicalChangeSibling(a)
  while (node && node !== b) {
    if (node.classList.contains('line-block') &&
        !node.classList.contains('line-block-added') &&
        !node.classList.contains('line-block-modified') &&
        !node.classList.contains('diff-added') &&
        !node.classList.contains('diff-removed')) return false
    if (node.classList.contains('deletion-marker')) {
      node = nextLogicalChangeSibling(node)
      continue
    }
    node = nextLogicalChangeSibling(node)
  }
  return node === b
}

function buildChangeGroups(ctx) {
  const anchor = changeNavAnchor(ctx)
  const documentChanges = Array.from(ctx.el.querySelectorAll(
    '.line-block-added, .line-block-modified, .deletion-marker'
  )).map(el => el.closest('.native-table-annotation') || el)
    .filter((el, index, elements) => elements.indexOf(el) === index)
  const diffChanges = Array.from(ctx.el.querySelectorAll(
    '.diff-view .line-block.diff-added, .diff-view .line-block.diff-removed, .diff-view-unified .line-block.diff-added, .diff-view-unified .line-block.diff-removed'
  ))
  const changes = documentChanges.length > 0 ? documentChanges : diffChanges

  ctx.changeGroups = []
  let group = null
  changes.forEach(el => {
    const filePath = el.dataset.filePath || ''
    if (!group || group.filePath !== filePath || !areConsecutiveChangeSiblings(group.elements[group.elements.length - 1], el)) {
      group = { elements: [el], filePath }
      ctx.changeGroups.push(group)
    } else {
      group.elements.push(el)
    }
  })
  ctx.currentChangeIdx = changeIndexForAnchor(ctx, anchor)
}

function navigateToChange(ctx, direction) {
  if (ctx.changeGroups.length === 0) return

  ctx.el.querySelectorAll('.change-flash').forEach(el => el.classList.remove('change-flash'))

  const viewportCenter = window.innerHeight / 2
  const threshold = 50
  let targetIdx = -1
  const current = ctx.changeGroups[ctx.currentChangeIdx]
  const currentRect = current?.elements[0].getBoundingClientRect()
  const currentCenter = currentRect ? (currentRect.top + currentRect.bottom) / 2 : null

  if (currentCenter !== null && Math.abs(currentCenter - viewportCenter) < threshold * 3) {
    targetIdx = (ctx.currentChangeIdx + direction + ctx.changeGroups.length) % ctx.changeGroups.length
  } else if (direction > 0) {
    targetIdx = ctx.changeGroups.findIndex(group => {
      const rect = group.elements[0].getBoundingClientRect()
      return (rect.top + rect.bottom) / 2 > viewportCenter + threshold
    })
    if (targetIdx === -1) targetIdx = 0
  } else {
    for (let i = ctx.changeGroups.length - 1; i >= 0; i--) {
      const rect = ctx.changeGroups[i].elements[0].getBoundingClientRect()
      if ((rect.top + rect.bottom) / 2 < viewportCenter - threshold) {
        targetIdx = i
        break
      }
    }
    if (targetIdx === -1) targetIdx = ctx.changeGroups.length - 1
  }

  ctx.currentChangeIdx = targetIdx
  const target = ctx.changeGroups[targetIdx]
  target.elements[0].scrollIntoView({ block: 'center', behavior: 'instant' })
  target.elements.forEach(el => el.classList.add('change-flash'))

  // Keep j/k/c keyboard focus aligned with the landed change (crit local parity).
  const focusRoot = target.elements[0]
  const blockEl = focusRoot.classList.contains('line-block')
    ? focusRoot
    : focusRoot.querySelector('.line-block')
  if (blockEl) {
    const rows = navRows(ctx)
    const index = rows.findIndex(row => row.el === blockEl)
    if (index >= 0) {
      clearFocusMarks(ctx)
      ctx.focusedBlockIndex = index
      ctx.focusedFilePath = target.filePath || blockEl.dataset.filePath || ctx.focusedFilePath
      if (ctx.activeForms.length === 0) blockEl.classList.add('focused')
      rememberKeyboardFocusTarget(ctx, targetFromRow(rows[index]))
    }
  } else if (target.filePath) {
    ctx.focusedFilePath = target.filePath
  }
}

// Vim-style visual line mode: anchor on the focused row, extend with j/k.
// Document blocks show the range with .selected; code lines with Pierre's
// line selection (crit: pierreVisualAnchor).
function enterVisualMode(ctx) {
  const row = focusedRow(ctx)
  if (!row) return
  ctx.visualMode = {
    anchorStartLine: row.startLine,
    anchorEndLine: row.endLine,
    filePath: row.filePath || null,
    code: !!row.code,
  }
  ctx.selectionStart = row.startLine
  ctx.selectionEnd = row.endLine
  document.body.classList.add('visual-mode')
  refreshVisualSelectionVisuals(ctx)
}

function exitVisualMode(ctx, clearSelection) {
  if (!ctx.visualMode) return
  const wasCode = ctx.visualMode.code
  ctx.visualMode = null
  document.body.classList.remove('visual-mode')
  if (clearSelection) {
    ctx.selectionStart = null
    ctx.selectionEnd = null
    refreshVisualSelectionVisuals(ctx)
  }
  // Back to the single focused line.
  if (wasCode) {
    hideCodeSelection(ctx)
    const row = focusedRow(ctx)
    if (row && row.code) showRowFocus(ctx, row, false)
  }
}

function extendVisualSelection(ctx) {
  const row = ctx.visualMode && focusedRow(ctx)
  if (!row) return
  if ((row.filePath || null) !== (ctx.visualMode.filePath || null)) {
    // Crossed file boundary — exit visual mode.
    exitVisualMode(ctx, true)
    return
  }
  ctx.selectionStart = Math.min(ctx.visualMode.anchorStartLine, row.startLine)
  ctx.selectionEnd = Math.max(ctx.visualMode.anchorEndLine, row.endLine)
  refreshVisualSelectionVisuals(ctx)
}

// Mark the active visual selection without re-rendering the whole tree. A
// full render replaces .line-block nodes and breaks the row contract j/k
// relies on.
function refreshVisualSelectionVisuals(ctx) {
  const visual = ctx.visualMode
  const hasRange = ctx.selectionStart !== null && ctx.selectionEnd !== null
  if (visual && visual.code) {
    if (hasRange) showCodeSelection(ctx, visual.filePath, ctx.selectionStart, ctx.selectionEnd)
    return
  }
  const blocks = ctx.el.querySelectorAll('.line-block')
  const fp = visual ? (visual.filePath || null) : null
  for (let i = 0; i < blocks.length; i++) {
    const lb = blocks[i]
    const lbFp = lb.dataset.filePath || null
    const sLine = parseInt(lb.dataset.startLine)
    const eLine = parseInt(lb.dataset.endLine)
    const matches = hasRange
      && (fp === null || lbFp === fp)
      && sLine >= ctx.selectionStart && eLine <= ctx.selectionEnd
    lb.classList.toggle('selected', matches)
  }
}

// ---- Code file detection ----------------------------------------------------

// View hints a crit `languages` config rule set on the shared file: `lang`
// (highlight grammar) and `fileType` ("markdown" | "code"). Keyed by path and
// held at module scope because isCodeFile is asked by path from many places
// that have no ctx; a page hosts one review, and init replaces the map.
let fileHints = new Map()

function setFileHints(files) {
  fileHints = new Map((files || []).map(f => [f.path, { lang: f.lang || null, fileType: f.file_type || null }]))
}

function fileLang(filePath) {
  const hints = fileHints.get(filePath)
  return (hints && hints.lang) || null
}

// A stored file_type wins. Otherwise crit's detectFileType: .md/.markdown/
// .mdown files are rendered markdown; everything else is a code file (Pierre
// picks the grammar from the name).
function isCodeFile(filePath) {
  if (!filePath) return false
  const hints = fileHints.get(filePath)
  if (hints && hints.fileType === 'markdown') return false
  if (hints && hints.fileType === 'code') return true
  return !/\.(?:md|markdown|mdown)$/i.test(filePath)
}

// ---- Pluggable renderers ----------------------------------------------------

// crit's renderer registry, built-in mermaid renderer and fullscreen diagram
// overlay are vendored verbatim (scripts/sync-pierre.sh, crit
// docs/renderers.md). ```mermaid fences render as diagrams in documents and
// comments; .mermaid / .mmd files open on a Diagram / Source toggle.

// The vendored mermaid renderer injects a mermaid.min.js <script> when
// window.mermaid is missing. crit-web bundles mermaid as a lazy chunk, so it
// sets window.mermaid first. Reviews without a diagram never load it.
let mermaidLoading = null

function loadMermaid() {
  if (window.mermaid) return Promise.resolve(window.mermaid)
  if (!mermaidLoading) {
    mermaidLoading = import("mermaid").then(({ default: mermaid }) => {
      window.mermaid = mermaid
      return mermaid
    }, err => {
      mermaidLoading = null
      throw err
    })
  }
  return mermaidLoading
}

// Render every fence/file target that is not rendered in the current theme
// and palette (new targets, or all of them after a theme change). Either way
// the detached fullscreen clone is stale, so close it (crit:
// renderPluggableBlocks).
async function renderPluggableBlocks() {
  if (!renderers.needsRender(document)) return
  diagramOverlay.close()
  try {
    await loadMermaid()
  } catch (err) {
    // The chunk failed to load (e.g. a stale hash after a deploy). Without
    // window.mermaid the vendored renderer would request crit's
    // mermaid.min.js, which crit-web does not serve. A stub that rejects with
    // the real cause puts it in crit's error box; it is removed once these
    // renders settle, so the next render retries the import.
    const cause = err && err.message ? err.message : String(err)
    const stub = {
      initialize() {},
      render() { return Promise.reject(new Error("Could not load mermaid (" + cause + "). Reload the page to retry.")) },
    }
    window.mermaid = stub
    await renderers.renderAll(document)
    if (window.mermaid === stub) delete window.mermaid
    return
  }
  renderers.renderAll(document)
}

// Targets appear wherever markdown is inserted: documents, comment cards,
// the comments panel, the review conversation. One observer renders them
// when an inserted element is or holds one (a render target, or a bare fence
// that renderAll wraps), like watchCodeBlocks. Theme changes re-render
// through their own handlers. Returns a disconnect function.
const RENDER_TARGET_SELECTOR = '.crit-render, pre > code[class*="language-"]'

function addsRenderTarget(records) {
  for (const record of records) {
    for (const node of record.addedNodes) {
      if (node.nodeType !== 1) continue
      if (node.matches(RENDER_TARGET_SELECTOR) || node.querySelector(RENDER_TARGET_SELECTOR)) return true
    }
  }
  return false
}

function watchRenderTargets(root) {
  let queued = false
  const observer = new MutationObserver(records => {
    if (queued || !addsRenderTarget(records)) return
    queued = true
    queueMicrotask(() => {
      queued = false
      renderPluggableBlocks()
    })
  })
  observer.observe(root, { childList: true, subtree: true })
  renderPluggableBlocks()
  return () => observer.disconnect()
}

// A click on a diagram part that its renderer maps to source lines opens a
// comment on those lines (crit: installRenderAnchorComments).
function onRenderAnchor(ctx, e) {
  const d = e.detail || {}
  const lineBlock = e.target.closest(".line-block[data-block-index]")
  if (!lineBlock || ctx.canComment === false) return
  const filePath = lineBlock.dataset.filePath || null
  if ((d.path || null) !== filePath) return
  openForm(ctx, {
    filePath,
    afterBlockIndex: parseInt(lineBlock.dataset.blockIndex, 10),
    startLine: d.startLine,
    endLine: d.endLine,
    editingId: null,
    quote: d.quote || null,
    quoteOffset: null,
  })
}

// The file renderer claiming this code file (*.mmd -> mermaid), or null.
function fileRendererFor(filePath) {
  return isCodeFile(filePath) ? renderers.forFile(filePath) : null
}

// Did the reviewer pick Source on the file's view toggle?
function showsSourceView(ctx, filePath) {
  return !!(ctx.sourceViewPaths && ctx.sourceViewPaths.has(filePath))
}

// Does the file show its renderer's view? Files open on it, like crit's
// files mode; the toggle's Source button switches to the code view.
function showsRenderedFile(ctx, filePath) {
  return !!fileRendererFor(filePath) && !showsSourceView(ctx, filePath)
}

// Markdown shown as source: the whole file in the code view (crit #1106).
// The round diff shows the document, so the toggle is hidden while it is on.
function showsMarkdownSource(ctx, filePath) {
  return !!filePath && !isCodeFile(filePath) && !ctx.showRoundDiff && showsSourceView(ctx, filePath)
}

// Is the file drawn by the code view (a code file, or Source picked)?
function showsCodeView(ctx, filePath) {
  if (isCodeFile(filePath)) return !showsRenderedFile(ctx, filePath)
  return showsMarkdownSource(ctx, filePath)
}

// Does the file get a view toggle: "<renderer label> / Source" for a file a
// renderer claims (*.mmd), "Document / Source" for markdown. crit shows the
// markdown one in files mode only; a shared review has no git mode, so every
// markdown file gets it.
function hasFileViewToggle(ctx, filePath) {
  if (fileRendererFor(filePath)) return true
  return !isCodeFile(filePath) && !ctx.showRoundDiff
}

// The rendered view: one block spanning the whole file, so comments on any
// line sit below the rendering and the gutter comments on every line
// (crit: renderedFileBlocks).
function renderedFileBlocks(filePath, content) {
  const renderer = fileRendererFor(filePath)
  const lines = renderers.lineCount(content || "")
  if (!renderer || !lines) return []
  return [{
    startLine: 1, endLine: lines, isEmpty: false, cssClass: "render-block",
    html: renderers.targetHTML(renderer.name, "file", content, { startLine: 1, endLine: lines }),
  }]
}

// "<label> / Source" toggle for a file a renderer claims, "Document /
// Source" for markdown. Source is the file's code view.
function renderFileViewToggle(ctx, filePath) {
  const renderer = fileRendererFor(filePath)
  const rendered = !showsSourceView(ctx, filePath)
  const toggle = document.createElement("div")
  toggle.className = "crit-diff-mode-toggle file-header-toggle"
  toggle.setAttribute("role", "group")
  toggle.setAttribute("aria-label", "View for " + filePath)
  const modes = [["rendered", renderer ? renderer.label : "Document"], ["source", "Source"]]
  for (const [mode, label] of modes) {
    const on = (mode === "rendered") === rendered
    const btn = document.createElement("button")
    btn.type = "button"
    btn.className = "crit-toggle-btn" + (on ? " crit-toggle-btn--active" : "")
    btn.dataset.mode = mode
    btn.setAttribute("aria-pressed", String(on))
    btn.textContent = label
    toggle.appendChild(btn)
  }
  toggle.addEventListener("click", e => {
    const btn = e.target.closest(".crit-toggle-btn")
    if (!btn) return
    // Inside the file header <summary>: don't collapse the file.
    e.preventDefault()
    e.stopPropagation()
    if ((btn.dataset.mode === "rendered") === !showsSourceView(ctx, filePath)) return
    if (!ctx.sourceViewPaths) ctx.sourceViewPaths = new Set()
    if (btn.dataset.mode === "source") ctx.sourceViewPaths.add(filePath)
    else ctx.sourceViewPaths.delete(filePath)
    // Line forms belong to the view they were opened in.
    ctx.activeForms = ctx.activeForms.filter(f =>
      f.scope === "file" || f.scope === "review" || !sameFile(ctx, f.filePath, filePath))
    ctx.selectionStart = null
    ctx.selectionEnd = null
    render(ctx)
  })
  return toggle
}

// ---- Markdown parsing & line-block building ---------------------------------

// Turn valid document frontmatter into a YAML fence without shifting maps.
// Callers retain the original content for source line display.
function rewriteFrontmatterAsYamlFence(content) {
  const lines = content.split("\n")
  if (!/^\uFEFF?---[ \t]*\r?$/.test(lines[0])) return content

  for (let i = 1; i < lines.length; i++) {
    if (/^(?:---|\.\.\.)[ \t]*\r?$/.test(lines[i])) {
      lines[0] = "```yaml" + (lines[0].endsWith("\r") ? "\r" : "")
      lines[i] = "```" + (lines[i].endsWith("\r") ? "\r" : "")
      return lines.join("\n")
    }
  }

  return content
}

// Fenced code blocks of markdown documents, for codeHighlight.prime. Same
// parse as buildLineBlocks (frontmatter becomes a yaml fence); fences a
// renderer claims (mermaid) render as diagrams, not highlighted.
function fencesIn(md, content) {
  return md.parse(rewriteFrontmatterAsYamlFence(content || ""), {})
    .filter(t => t.type === "fence")
    .map(t => ({ code: t.content, lang: t.info.trim().split(/\s+/)[0] }))
    .filter(f => f.lang && !renderers.forFence(f.lang))
}

// Tokenize every fence of the given documents in Pierre's workers, so the
// synchronous buildLineBlocks that follows renders them highlighted.
function primeFences(ctx, contents) {
  const fences = []
  for (const content of contents) {
    if (typeof content === "string" && content) fences.push(...fencesIn(ctx.md, content))
  }
  return codeHighlight.prime(fences)
}

// Rebuild every rendered document's line blocks after the theme changed:
// fence token colours belong to the theme, so fences are re-primed first.
// Diagrams pick up the new palette on the same render.
async function rebuildDocuments(ctx) {
  const seq = ctx._rebuildSeq = (ctx._rebuildSeq || 0) + 1
  const documents = ctx.multiFile
    ? ctx.files.filter(f => f.fileType !== 'code' && !f.orphaned)
    : (isCodeFile(ctx.singleFilePath) ? [] : [{ content: ctx.rawContent }])
  const snapshots = Object.entries(ctx.prevRoundSnapshots || {}).filter(([path]) => !isCodeFile(path)).map(([, content]) => content)
  await primeFences(ctx, documents.map(d => d.content).concat(snapshots))
  if (seq !== ctx._rebuildSeq || ctx._destroyed) return
  if (ctx.multiFile) {
    for (const file of documents) file.lineBlocks = buildLineBlocks(ctx.md, file.content)
  } else if (documents.length) {
    ctx.lineBlocks = buildLineBlocks(ctx.md, ctx.rawContent)
  }
  render(ctx)
}

function buildLineBlocks(md, rawContent) {
  // Reset per-render heading-slug dedup state (see heading_open rule). Scoping
  // the counter to one buildLineBlocks() call prevents collisions accumulating
  // across renders and keeps prev/current diff renders independent.
  md.__headingSlugCounter = new Map()
  const tokens = md.parse(rewriteFrontmatterAsYamlFence(rawContent), {})
  const sourceLines = rawContent.split("\n")
  const totalLines = sourceLines.length
  const blocks = []
  let coveredUpTo = 0

  function addGapLines(upTo) {
    for (let ln = coveredUpTo; ln < upTo; ln++) {
      blocks.push({
        startLine: ln + 1,
        endLine: ln + 1,
        html: sourceLines[ln].trim() === "" ? "" : escapeHtml(sourceLines[ln]),
        isEmpty: sourceLines[ln].trim() === "",
      })
    }
    if (upTo > coveredUpTo) coveredUpTo = upTo
  }

  // Same as addGapLines, but for lines inside a blockquote's source range. A
  // line there that belongs to no child token carries no rendered content: a
  // bare ">" separating paragraphs, or a link reference definition. Render it
  // as an empty quote so the quote reads as one block instead of leaking the
  // escaped source (a literal ">"). The line keeps its own commentable block.
  function addBlockquoteGapLines(upTo) {
    for (let ln = coveredUpTo; ln < upTo; ln++) {
      const blank = sourceLines[ln].trim() === ""
      blocks.push({
        startLine: ln + 1,
        endLine: ln + 1,
        html: blank ? "" : "<blockquote></blockquote>",
        isEmpty: blank,
      })
    }
    if (upTo > coveredUpTo) coveredUpTo = upTo
  }

  function findClose(startIdx) {
    let depth = 1
    for (let j = startIdx + 1; j < tokens.length; j++) {
      depth += tokens[j].nesting
      if (depth === 0) return j
    }
    return startIdx
  }

  // Find direct-child nested lists within a list item (not lists nested
  // inside paragraphs etc.). Returns array of {openIdx, closeIdx}.
  function findDirectNestedLists(itemOpenIdx, itemCloseIdx) {
    const result = []
    let depth = 0
    for (let k = itemOpenIdx + 1; k < itemCloseIdx; k++) {
      const t = tokens[k]
      if (t.nesting === 1) {
        if (depth === 0 && (t.type === "bullet_list_open" || t.type === "ordered_list_open")) {
          const closeIdx = findClose(k)
          result.push({ openIdx: k, closeIdx: closeIdx })
          k = closeIdx
          continue
        }
        depth++
      } else if (t.nesting === -1) {
        if (depth > 0) depth--
      }
    }
    return result
  }

  function escapeAttr(s) {
    return String(s).replace(/&/g, "&amp;").replace(/"/g, "&quot;")
  }

  // Recursively split a list (between listOpenIdx and listCloseIdx) into blocks.
  // `wrap(innerHtml)` wraps the innermost item HTML with any enclosing list/li
  // chrome from outer (parent) lists, preserving semantic nesting.
  function splitListInto(listOpenIdx, listCloseIdx, wrap) {
    const listOpen = tokens[listOpenIdx]
    const listTag = listOpen.type === "bullet_list_open" ? "ul" : "ol"
    let j = listOpenIdx + 1

    while (j < listCloseIdx) {
      if (tokens[j].type !== "list_item_open") { j++; continue }
      const itemOpenIdx = j
      const itemCloseIdx = findClose(j)
      const itemMap = tokens[itemOpenIdx].map

      if (!itemMap) { j = itemCloseIdx + 1; continue }

      addGapLines(itemMap[0])

      // Find direct-child nested lists within this item.
      const nestedRanges = findDirectNestedLists(itemOpenIdx, itemCloseIdx)

      // For ordered lists, preserve numbering across split blocks via start=N.
      // markdown-it stores the numeric marker on the list_item_open token's info.
      const itemStartAttr = (listTag === "ol" && tokens[itemOpenIdx].info)
        ? ' start="' + tokens[itemOpenIdx].info + '"'
        : ""

      // The "lead" portion: tokens between item_open and the first nested list (or item_close).
      const firstNested = nestedRanges.length > 0 ? nestedRanges[0] : null
      const leadEndTokenIdx = firstNested ? firstNested.openIdx : itemCloseIdx

      const leadStartLine = itemMap[0] + 1
      let leadEndLine
      if (firstNested) {
        const nestedFirstMap = tokens[firstNested.openIdx].map
        leadEndLine = nestedFirstMap ? nestedFirstMap[0] : itemMap[1]
      } else {
        leadEndLine = itemMap[1]
        // Trim trailing blank lines (markdown-it often claims a trailing blank).
        while (leadEndLine > leadStartLine && sourceLines[leadEndLine - 1].trim() === "") {
          leadEndLine--
        }
      }

      const leadInnerTokens = tokens.slice(itemOpenIdx + 1, leadEndTokenIdx)
      const leadInnerHtml = md.renderer.render(leadInnerTokens, md.options, {})
      const leadLiClass = tokens[itemOpenIdx].attrGet && tokens[itemOpenIdx].attrGet("class")
      const leadLiAttr = leadLiClass ? ' class="' + escapeAttr(leadLiClass) + '"' : ""
      const leadInnerWrapped = "<" + listTag + itemStartAttr + ">" +
        "<li" + leadLiAttr + ">" + leadInnerHtml + "</li>" +
        "</" + listTag + ">"

      if (leadEndLine > leadStartLine - 1) {
        blocks.push({
          startLine: leadStartLine,
          endLine: leadEndLine,
          html: wrap(leadInnerWrapped),
          isEmpty: false,
        })
        coveredUpTo = leadEndLine
      }

      // Recurse into each nested list. Outer wrappers use .crit-list-wrapper
      // so CSS suppresses their phantom bullets/markers.
      for (let n = 0; n < nestedRanges.length; n++) {
        const nested = nestedRanges[n]
        const childWrap = function(innerHtml) {
          return wrap(
            '<' + listTag + ' class="crit-list-wrapper">' +
            '<li class="crit-list-wrapper">' + innerHtml + "</li>" +
            "</" + listTag + ">"
          )
        }
        splitListInto(nested.openIdx, nested.closeIdx, childWrap)
      }

      // Trailing content after last nested list (rare).
      if (nestedRanges.length > 0) {
        const lastNested = nestedRanges[nestedRanges.length - 1]
        const trailStartTokenIdx = lastNested.closeIdx + 1
        if (trailStartTokenIdx < itemCloseIdx) {
          const trailStartLine = coveredUpTo
          let trailEndLine = itemMap[1]
          while (trailEndLine > trailStartLine && sourceLines[trailEndLine - 1].trim() === "") {
            trailEndLine--
          }
          if (trailEndLine > trailStartLine) {
            const trailInnerTokens = tokens.slice(trailStartTokenIdx, itemCloseIdx)
            const trailInnerHtml = md.renderer.render(trailInnerTokens, md.options, {})
            const trailWrapped = "<" + listTag + ">" +
              "<li>" + trailInnerHtml + "</li>" +
              "</" + listTag + ">"
            blocks.push({
              startLine: trailStartLine + 1,
              endLine: trailEndLine,
              html: wrap(trailWrapped),
              isEmpty: false,
            })
            coveredUpTo = trailEndLine
          }
        }
      }

      j = itemCloseIdx + 1
    }
  }

  let i = 0
  while (i < tokens.length) {
    const token = tokens[i]
    if (token.nesting === -1 || !token.map) { i++; continue }

    const blockStart = token.map[0]
    const blockEnd = token.map[1]
    addGapLines(blockStart)

    // Lists: split into individual items, recursing into nested lists so each
    // nested item is independently commentable. Nested-item blocks preserve
    // semantic nesting (e.g. <ul><li><ul><li>content</li></ul></li></ul>) with
    // outer wrappers marked .crit-list-wrapper so CSS suppresses their bullets.
    if (token.type === "bullet_list_open" || token.type === "ordered_list_open") {
      const listCloseIdx = findClose(i)
      splitListInto(i, listCloseIdx, function(html) { return html })
      i = listCloseIdx + 1
      addGapLines(blockEnd)
      continue
    }

    // Code fences: split per line
    if (token.type === "fence") {
      const lang = token.info ? token.info.trim().split(/\s+/)[0] : ""
      const code = token.content

      // Fences a renderer claims (mermaid, any case): one block, not split
      // per line. The source lines sit between the fence markers.
      const fenceRenderer = renderers.forFence(lang)
      if (fenceRenderer) {
        const contentLines = renderers.lineCount(code)
        blocks.push({
          startLine: blockStart + 1,
          endLine: blockEnd,
          html: renderers.targetHTML(fenceRenderer.name, "fence", code, {
            lang,
            startLine: contentLines ? blockStart + 2 : 0,
            endLine: blockStart + 1 + contentLines,
          }),
          isEmpty: false,
          cssClass: "render-block",
        })
        i++
        coveredUpTo = blockEnd
        continue
      }

      // Shiki lines primed before this synchronous build (primeFences);
      // plain text for unknown languages. Copy: the cache owns its array.
      const codeLines = ((lang && codeHighlight.lines(code, lang)) || code.split("\n").map(escapeHtml)).slice()
      while (codeLines.length > 0 && codeLines[codeLines.length - 1].replace(/<[^>]*>/g, "").trim() === "") {
        codeLines.pop()
      }

      const fenceOpen = blockStart
      const fenceClose = blockEnd - 1

      blocks.push({
        startLine: fenceOpen + 1, endLine: fenceOpen + 1,
        html: '<span class="fence-marker">' + escapeHtml(sourceLines[fenceOpen]) + "</span>",
        isEmpty: false, cssClass: "code-line code-first",
      })

      for (let ci = 0; ci < codeLines.length; ci++) {
        blocks.push({
          startLine: fenceOpen + 2 + ci, endLine: fenceOpen + 2 + ci,
          html: '<code class="crit-code">' + (codeLines[ci] || "&nbsp;") + "</code>",
          isEmpty: false, cssClass: "code-line code-mid",
        })
      }

      blocks.push({
        startLine: fenceClose + 1, endLine: fenceClose + 1,
        html: '<span class="fence-marker">' + escapeHtml(sourceLines[fenceClose]) + "</span>",
        isEmpty: false, cssClass: "code-line code-last",
      })

      i++
      coveredUpTo = blockEnd
      continue
    }

    // Keep source rows independently commentable, but group them so document
    // view can render every row in one native browser-laid-out table.
    if (token.type === "table_open") {
      const tableCloseIdx = findClose(i)
      const tableId = "table-" + (token.map ? token.map[0] : i)
      const preferredWidths = []
      const alignments = []
      let columnIndex = 0
      const inlineVisibleLength = inlineToken => {
        if (!inlineToken.children || inlineToken.children.length === 0) {
          return Array.from(inlineToken.content || "").length
        }
        return inlineToken.children.reduce((length, child) => {
          if (child.nesting !== 0) return length
          let content = child.content || ""
          if (child.type === "html_inline") content = content.replace(/<[^>]*>/g, "")
          return length + Array.from(content).length
        }, 0)
      }
      for (let widthIdx = i + 1; widthIdx < tableCloseIdx; widthIdx++) {
        const tableToken = tokens[widthIdx]
        if (tableToken.type === "tr_open") {
          columnIndex = 0
        } else if (tableToken.type === "th_open" || tableToken.type === "td_open") {
          let contentLength = 0
          for (let contentIdx = widthIdx + 1; contentIdx < tableCloseIdx &&
               tokens[contentIdx].type !== "th_close" && tokens[contentIdx].type !== "td_close"; contentIdx++) {
            if (tokens[contentIdx].type === "inline") contentLength += inlineVisibleLength(tokens[contentIdx])
          }
          preferredWidths[columnIndex] = Math.max(preferredWidths[columnIndex] || 0, contentLength)
          if (tableToken.type === "th_open") alignments[columnIndex] = tableToken.attrGet("style") || ""
          columnIndex++
        }
      }
      const weights = preferredWidths.map(length => Math.max(4, Math.min(48, length)))
      const totalWeight = weights.reduce((total, weight) => total + weight, 0)
      const fallbackColgroup = preferredWidths.length === 0 ? "" : "<colgroup>" + weights.map((weight, index) => {
        let alignment = alignments[index] || ""
        if (alignment && !alignment.endsWith(";")) alignment += ";"
        return '<col style="' + escapeAttr(alignment) + "width:" +
          (weight / totalWeight * 100).toFixed(2) + '%">'
      }).join("") + "</colgroup>"

      let rowIndex = 0
      let bodyRowIndex = 0
      let inThead = false
      let j = i + 1
      while (j < tableCloseIdx) {
        if (tokens[j].type === "thead_open") { inThead = true; j++; continue }
        if (tokens[j].type === "thead_close") { inThead = false; j++; continue }
        if (tokens[j].type === "tbody_open" || tokens[j].type === "tbody_close") { j++; continue }

        if (tokens[j].type === "tr_open") {
          const trCloseIdx = findClose(j)
          const trMap = tokens[j].map
          if (trMap) {
            for (let ln = coveredUpTo; ln < trMap[0]; ln++) {
              const lineText = sourceLines[ln].trim()
              if (/^\|[\s\-:|]+\|$/.test(lineText) || /^[-:|][\s\-:|]*$/.test(lineText)) {
                blocks.push({ startLine: ln + 1, endLine: ln + 1, html: "", isEmpty: false, cssClass: "table-separator", tableId, tableSection: "tbody" })
              } else {
                blocks.push({ startLine: ln + 1, endLine: ln + 1, html: lineText === "" ? "" : escapeHtml(lineText), isEmpty: lineText === "" })
              }
            }
            coveredUpTo = trMap[0]

            const trTokens = tokens.slice(j, trCloseIdx + 1)
            const section = inThead ? "thead" : "tbody"
            const nativeRowHtml = md.renderer.render(trTokens, md.options, {})
            const rowHtml = '<table class="split-table" data-table-id="' + escapeAttr(tableId) + '">' +
              fallbackColgroup + '<' + section + ">" +
              nativeRowHtml + "</" + section + "></table>"

            let cls = "table-row"
            if (rowIndex === 0) cls += " table-first"
            if (!inThead && bodyRowIndex % 2 === 1) cls += " table-even"
            blocks.push({
              startLine: trMap[0] + 1,
              endLine: trMap[1],
              html: rowHtml,
              nativeRowHtml,
              isEmpty: false,
              cssClass: cls,
              tableId,
              tableSection: section,
            })
            coveredUpTo = trMap[1]
            rowIndex++
            if (!inThead) bodyRowIndex++
          }
          j = trCloseIdx + 1
        } else {
          j++
        }
      }
      if (blocks.length > 0 && blocks[blocks.length - 1].cssClass?.includes("table-row")) {
        blocks[blocks.length - 1].cssClass += " table-last"
      }
      i = tableCloseIdx + 1
      addGapLines(blockEnd)
      continue
    }

    // Blockquotes: split into child blocks
    if (token.type === "blockquote_open") {
      const bqCloseIdx = findClose(i)
      let j = i + 1
      let hasChildren = false
      while (j < bqCloseIdx) {
        if (tokens[j].nesting === -1 || !tokens[j].map) { j++; continue }
        hasChildren = true
        const childMap = tokens[j].map
        let childCloseIdx = j
        if (tokens[j].nesting === 1) childCloseIdx = findClose(j)
        addBlockquoteGapLines(childMap[0])
        const childTokens = tokens.slice(j, childCloseIdx + 1)
        const childHtml = "<blockquote>" + md.renderer.render(childTokens, md.options, {}) + "</blockquote>"
        blocks.push({ startLine: childMap[0] + 1, endLine: childMap[1], html: childHtml, isEmpty: false })
        coveredUpTo = childMap[1]
        j = childCloseIdx + 1
      }
      if (!hasChildren) {
        const bqTokens = tokens.slice(i, bqCloseIdx + 1)
        blocks.push({ startLine: blockStart + 1, endLine: blockEnd, html: md.renderer.render(bqTokens, md.options, {}), isEmpty: false })
        coveredUpTo = blockEnd
      }
      i = bqCloseIdx + 1
      addBlockquoteGapLines(blockEnd)
      continue
    }

    // Default: single block
    let closeIdx = token.nesting === 1 ? findClose(i) : i
    const blockTokens = tokens.slice(i, closeIdx + 1)
    let html
    try { html = md.renderer.render(blockTokens, md.options, {}) }
    catch (_) { html = escapeHtml(blockTokens.map(t => t.content || "").join("")) }

    blocks.push({ startLine: blockStart + 1, endLine: blockEnd, html, isEmpty: false })
    i = closeIdx + 1
    coveredUpTo = blockEnd
  }

  addGapLines(totalLines)
  return blocks
}

function processTaskLists(html) {
  return html
    .replace(/(<li[^>]*class="task-list-item"[^>]*>)\s*<p>\[([ x])\]\s*/gi, (_, liTag, checked) =>
      liTag + "<p>" + (checked === "x" ? '<input type="checkbox" checked disabled>' : '<input type="checkbox" disabled>'))
    .replace(/(<li[^>]*class="task-list-item"[^>]*>)\[([ x])\]\s*/gi, (_, liTag, checked) =>
      liTag + (checked === "x" ? '<input type="checkbox" checked disabled>' : '<input type="checkbox" disabled>'))
}

function resolveImagePath(filePath, src) {
  const fileDir = filePath.includes("/") ? filePath.replace(/\/[^/]*$/, "") : ""
  const combined = fileDir ? fileDir + "/" + src : src
  const parts = combined.split("/")
  const stack = []
  for (let i = 0; i < parts.length; i++) {
    const p = parts[i]
    if (!p || p === ".") continue
    if (p === "..") { if (stack.length) stack.pop() }
    else stack.push(p)
  }
  return stack.join("/")
}

// The src comes from serialized HTML, so it is HTML-escaped (a&amp;b.png),
// and markdown-it has already percent-encoded it (my%20image.png). Undo
// both before each segment is encoded once for the raw route.
function decodeImageSrc(src) {
  const textarea = document.createElement("textarea")
  textarea.innerHTML = src
  return textarea.value
}

function encodePathSegment(segment) {
  try { segment = decodeURIComponent(segment) } catch (_) { /* keep a stray % as is */ }
  return encodeURIComponent(segment)
}

// Relative images load from the raw route next to the reviewed file. Remote
// ones become click-to-load placeholders (crit-remote-images.js) unless their
// host is in the <meta name="crit-remote-images"> allowlist; the page CSP
// blocks them otherwise.
function rewriteImageSrcs(html, filePath, reviewToken) {
  html = html.replace(/(<img\s[^>]*src=")([^"]+)(")/gi, function(match, pre, src, post) {
    if (/^https?:\/\/|^data:|^\//.test(src)) return match
    const resolved = resolveImagePath(filePath || "", decodeImageSrc(src))
    const href = "/r/" + encodeURIComponent(reviewToken) + "/raw/" +
      resolved.split("/").map(encodePathSegment).join("/")
    return pre + href + post
  })
  return remoteImages.rewriteHtml(html)
}

// ---- Viewed state (localStorage) --------------------------------------------

function viewedStorageKey(ctx) {
  const paths = ctx.files.map(f => f.path).sort().join('\n')
  let hash = 0
  for (let i = 0; i < paths.length; i++) {
    hash = ((hash << 5) - hash + paths.charCodeAt(i)) | 0
  }
  return 'crit-viewed-' + (hash >>> 0).toString(36)
}

function saveViewedState(ctx) {
  const viewed = {}
  for (const f of ctx.files) {
    if (f.viewed) viewed[f.path] = true
  }
  try { localStorage.setItem(viewedStorageKey(ctx), JSON.stringify(viewed)) } catch (_) {}
}

function restoreViewedState(ctx) {
  if (!ctx.multiFile) return
  try {
    const data = JSON.parse(localStorage.getItem(viewedStorageKey(ctx)) || '{}')
    for (const f of ctx.files) {
      f.viewed = !!data[f.path]
      if (f.viewed) f.collapsed = true
    }
  } catch (_) {}
}

function toggleViewed(ctx, filePath) {
  const file = ctx.files.find(f => f.path === filePath)
  if (!file) return
  file.viewed = !file.viewed
  saveViewedState(ctx)
  updateFileTree(ctx)
  updateViewedCount(ctx)

  const section = document.getElementById('file-section-' + CSS.escape(filePath))
  if (section) {
    const cb = section.querySelector('.file-header-viewed input')
    if (cb) cb.checked = file.viewed
    if (file.viewed && section.open) setFileSectionOpen(section, file, false)
  }
}

// Open or close a file section. Closing a file scrolled past its top first
// brings its header back into view, so the page doesn't jump to the next
// file.
function setFileSectionOpen(section, file, open) {
  if (!open && section.open && section.getBoundingClientRect().top < 0) {
    section.scrollIntoView({ behavior: 'instant' })
  }
  section.open = open
  file.collapsed = !open
}

// Tooltip for a file header control, naming its shortcut when bound
// (crit: shortcutTitle).
function shortcutTitle(label, id) {
  const keys = getBinding(id)
  return keys ? label + ' (' + keys + ')' : label
}

// Polite screen reader note for actions with no other visible text
// (crit writes these to #copyStatus).
function announceStatus(message) {
  const el = document.getElementById('critStatus')
  if (!el) return
  el.textContent = ''
  // A new text node after clearing, so repeating a message is read again.
  requestAnimationFrame(() => { el.textContent = message })
}

// File for the a / o shortcuts: whichever pointed at a file last wins, the
// keyboard focus (while its file is on screen) or the file under the mouse.
// The other is the fallback (crit: the toggle_viewed handler).
function fileForFileShortcut(ctx) {
  const target = getKeyboardFocusTarget(ctx)
  let keyboardFile = null
  if (target && target.filePath && ctx.files.some(f => f.path === target.filePath)) {
    const section = document.getElementById('file-section-' + CSS.escape(target.filePath))
    if (section && isOnScreen(section)) keyboardFile = target.filePath
  }
  const hovered = ctx._mouseInList ? ctx.el.querySelector('.file-section:hover') : null
  const mouseFile = hovered ? hovered.dataset.filePath : null
  return ctx._mouseMovedSinceFocus ? (mouseFile || keyboardFile) : (keyboardFile || mouseFile)
}

function isOnScreen(el) {
  const box = el.getBoundingClientRect()
  return box.bottom > 0 && box.top < window.innerHeight
}

function toggleFileFromShortcut(ctx, filePath, markViewed) {
  const file = ctx.files.find(f => f.path === filePath)
  const section = document.getElementById('file-section-' + CSS.escape(filePath))
  if (!file || !section) return
  // Collapsing the file would strand a visual range inside it.
  if (ctx.visualMode && (ctx.visualMode.filePath || null) === filePath) exitVisualMode(ctx, true)
  if (markViewed) {
    toggleViewed(ctx, filePath)
    announceStatus((file.viewed ? 'Marked ' : 'Unmarked ') + filePath + ' viewed')
  } else {
    setFileSectionOpen(section, file, file.collapsed)
    announceStatus((file.collapsed ? 'Collapsed ' : 'Expanded ') + filePath)
  }
  // The focused row's file closed: drop the highlight (the focus target
  // stays, so o opens the same file again). Any other change moves rows
  // around (a file above closed or opened), so find the focused row again.
  const target = getKeyboardFocusTarget(ctx)
  if (file.collapsed && target && target.filePath === filePath) {
    clearFocusMarks(ctx)
    ctx.focusedBlockIndex = -1
  } else {
    restoreKeyboardFocus(ctx)
  }
}

// ---- File tree panel --------------------------------------------------------

function buildFileTree(fileList) {
  const root = { children: {}, files: [] }
  for (const f of fileList) {
    const parts = f.path.split('/')
    let node = root
    for (let j = 0; j < parts.length - 1; j++) {
      const dirName = parts[j]
      if (!node.children[dirName]) {
        node.children[dirName] = { children: {}, files: [] }
      }
      node = node.children[dirName]
    }
    node.files.push(f)
  }
  return root
}

function collapseCommonPrefixes(tree) {
  const dirs = Object.keys(tree.children)
  const result = { children: {}, files: tree.files }
  for (const dir of dirs) {
    let name = dir
    let child = collapseCommonPrefixes(tree.children[dir])
    let childDirs = Object.keys(child.children)
    while (childDirs.length === 1 && child.files.length === 0) {
      name = name + '/' + childDirs[0]
      child = collapseCommonPrefixes(child.children[childDirs[0]])
      childDirs = Object.keys(child.children)
    }
    result.children[name] = child
  }
  return result
}

function renderTreeNode(ctx, container, node, depth, pathPrefix) {
  const folderSVG = '<svg viewBox="0 0 16 16" fill="currentColor"><path d="M1.75 1A1.75 1.75 0 0 0 0 2.75v10.5C0 14.216.784 15 1.75 15h12.5A1.75 1.75 0 0 0 16 13.25v-8.5A1.75 1.75 0 0 0 14.25 3H7.5a.25.25 0 0 1-.2-.1l-.9-1.2C6.07 1.26 5.55 1 5 1H1.75Z"/></svg>'
  const fileSVG = '<svg viewBox="0 0 16 16" fill="currentColor"><path fill-rule="evenodd" d="M3.75 1.5a.25.25 0 0 0-.25.25v11.5c0 .138.112.25.25.25h8.5a.25.25 0 0 0 .25-.25V6H9.75A1.75 1.75 0 0 1 8 4.25V1.5H3.75zm5.75.56v2.19c0 .138.112.25.25.25h2.19L9.5 2.06zM2 1.75C2 .784 2.784 0 3.75 0h5.086c.464 0 .909.184 1.237.513l3.414 3.414c.329.328.513.773.513 1.237v8.086A1.75 1.75 0 0 1 12.25 15h-8.5A1.75 1.75 0 0 1 2 13.25V1.75z"/></svg>'

  // Render subdirectories. Sort on the first segment like fileSortComparator,
  // so a collapsed 'a/b' still precedes its sibling 'a.c' as in the list.
  const dirs = Object.keys(node.children).sort(function(a, b) {
    return pathCompare(a.split('/')[0], b.split('/')[0])
  })
  for (const dirName of dirs) {
    const fullPath = pathPrefix ? pathPrefix + '/' + dirName : dirName
    const child = node.children[dirName]
    const isCollapsed = ctx.treeFolderState[fullPath] === true

    const folder = document.createElement('div')
    folder.className = 'tree-folder' + (isCollapsed ? ' collapsed' : '')
    folder.dataset.folderPath = fullPath

    const row = document.createElement('div')
    row.className = 'tree-folder-row'
    row.style.paddingLeft = (8 + depth * 16) + 'px'

    row.innerHTML =
      '<span class="tree-folder-chevron">&#9662;</span>' +
      '<span class="tree-folder-icon">' + folderSVG + '</span>' +
      '<span class="tree-folder-name">' + escapeHtml(dirName) + '</span>'

    ;(function(fp, folderEl) {
      row.addEventListener('click', function() {
        ctx.treeFolderState[fp] = !ctx.treeFolderState[fp]
        folderEl.classList.toggle('collapsed')
      })
    })(fullPath, folder)

    folder.appendChild(row)

    const childContainer = document.createElement('div')
    childContainer.className = 'tree-folder-children'
    renderTreeNode(ctx, childContainer, child, depth + 1, fullPath)
    folder.appendChild(childContainer)

    container.appendChild(folder)
  }

  // Render files
  const sortedFiles = node.files.slice().sort(function(a, b) { return pathCompare(a.path, b.path) })
  for (const f of sortedFiles) {
    const fileName = f.path.split('/').pop()
    const fileEl = document.createElement('div')
    fileEl.className = 'tree-file' + (f.viewed ? ' viewed' : '')
    fileEl.dataset.path = f.path
    fileEl.style.paddingLeft = (24 + depth * 16) + 'px'

    let innerHtml =
      '<span class="tree-file-icon">' + fileSVG + '</span>' +
      '<span class="tree-file-name">' + escapeHtml(fileName) + '</span>'

    if (f.viewed) {
      innerHtml += '<span class="tree-viewed-check" title="Viewed">&#10003;</span>'
    }
    const unresolvedCount = f.comments.filter(c => !c.resolved).length
    if (unresolvedCount > 0) {
      innerHtml += '<span class="tree-comment-badge">' + unresolvedCount + '</span>'
    }

    fileEl.innerHTML = innerHtml

    ;(function(path) {
      fileEl.addEventListener('click', function() {
        const section = document.getElementById('file-section-' + CSS.escape(path))
        if (section) {
          if (!section.open) section.open = true
          section.scrollIntoView({ behavior: 'smooth', block: 'start' })
        }
      })
    })(f.path)

    container.appendChild(fileEl)
  }
}

function renderMobileFilePicker(ctx) {
  const bar = document.getElementById('mobileFilePickerBar')
  const select = document.getElementById('mobileFilePicker')
  if (!bar || !select) return

  if (ctx.files.length <= 1) {
    bar.classList.add('mobile-file-picker-hidden')
    return
  }
  bar.classList.remove('mobile-file-picker-hidden')

  // Sticky top is set via CSS: top: var(--crit-header-height).
  // The CSS variable is maintained by updateHeaderHeight() in renderMultiFile,
  // which also handles resize events. Do NOT set bar.style.top here — an
  // inline style would override the CSS variable and go stale on resize /
  // orientation change / mobile-browser-chrome toggle, causing the bar to
  // slip under the header.

  const currentValue = select.value
  select.innerHTML = ''
  for (let i = 0; i < ctx.files.length; i++) {
    const opt = document.createElement('option')
    opt.value = ctx.files[i].path
    opt.textContent = ctx.files[i].path
    select.appendChild(opt)
  }

  if (currentValue && ctx.files.some(function(f) { return f.path === currentValue })) {
    select.value = currentValue
  }

  if (!select._mobilePickerBound) {
    select._mobilePickerBound = true
    select.addEventListener('change', function() {
      const sectionEl = document.getElementById('file-section-' + CSS.escape(select.value))
      if (sectionEl) {
        if (!sectionEl.open) sectionEl.open = true
        sectionEl.scrollIntoView({ block: 'start', behavior: 'smooth' })
      }
    })
  }
}

function renderFileTree(ctx) {
  const panel = document.getElementById('fileTreePanel')
  if (!panel || !ctx.multiFile) {
    syncSidebarToggleVisibility(ctx)
    return
  }

  panel.style.display = ''
  syncSidebarToggleVisibility(ctx)

  const stats = document.getElementById('fileTreeStats')
  const viewedCount = ctx.files.filter(f => f.viewed).length
  stats.textContent = viewedCount + '/' + ctx.files.length + ' viewed'

  // Collapse/expand all button
  const headerEl = panel.querySelector('.tree-header')
  let existingBtn = headerEl.querySelector('.file-tree-collapse-btn')
  if (existingBtn) existingBtn.remove()
  if (ctx.files.length > 1) {
    const collapseBtn = document.createElement('button')
    collapseBtn.className = 'file-tree-collapse-btn'
    collapseBtn.title = 'Collapse all files'
    collapseBtn.innerHTML = '<svg width="16" height="16" viewBox="0 0 16 16" fill="currentColor"><path d="M4.22 3.22a.75.75 0 0 1 1.06 0L8 5.94l2.72-2.72a.75.75 0 1 1 1.06 1.06l-3.25 3.25a.75.75 0 0 1-1.06 0L4.22 4.28a.75.75 0 0 1 0-1.06zm0 5a.75.75 0 0 1 1.06 0L8 10.94l2.72-2.72a.75.75 0 1 1 1.06 1.06l-3.25 3.25a.75.75 0 0 1-1.06 0L4.22 9.28a.75.75 0 0 1 0-1.06z"/></svg>'
    collapseBtn.addEventListener('click', function() {
      const sections = document.querySelectorAll('.file-section')
      const anyExpanded = Array.from(sections).some(s => s.open)
      sections.forEach(function(s) { s.open = !anyExpanded })
      collapseBtn.title = anyExpanded ? 'Expand all files' : 'Collapse all files'
      collapseBtn.classList.toggle('all-collapsed', anyExpanded)
    })
    headerEl.appendChild(collapseBtn)
  }

  // Review conversation pseudo-row sits in its own section above FILES.
  const conversationSection = document.getElementById('treeConversationSection')
  if (conversationSection) {
    conversationSection.innerHTML = ''
    conversationSection.appendChild(buildReviewConversationTreeRow(ctx))
  }

  // Build and render tree
  const tree = collapseCommonPrefixes(buildFileTree(ctx.files))
  const body = document.getElementById('fileTreeBody')
  body.innerHTML = ''
  renderTreeNode(ctx, body, tree, 0, '')
}

function updateFileTree(ctx) {
  renderFileTree(ctx)
}

function updateViewedCount(ctx) {
  const el = document.getElementById('viewedCount')
  if (!el || !ctx.multiFile) return
  const viewed = ctx.files.filter(f => f.viewed).length
  el.style.display = ''
  el.textContent = viewed + ' / ' + ctx.files.length + ' files viewed'
  el.classList.toggle('all-viewed', viewed === ctx.files.length)
}

// ---- Render dispatcher ------------------------------------------------------

let __activeCtx = null

// ---- hide-resolved cache ----------------------------------------------------
// Cache the localStorage value on ctx to avoid repeated reads in render paths.

function readHideResolved() {
  return localStorage.getItem('crit-hide-resolved') === 'true'
}

function isHideResolved(ctx) {
  if (!ctx) return readHideResolved()
  if (typeof ctx._hideResolved !== 'boolean') {
    ctx._hideResolved = readHideResolved()
  }
  return ctx._hideResolved
}

function setHideResolved(ctx, value) {
  const next = !!value
  if (ctx) ctx._hideResolved = next
  localStorage.setItem('crit-hide-resolved', next ? 'true' : 'false')
  applyHideResolved(ctx)
  if (ctx) {
    refreshCommentHighlights(ctx)
    // Code files drop resolved threads (and their line tints) from Pierre.
    if (ctx._codeViews) {
      for (const view of ctx._codeViews.values()) refreshCodeFile(ctx, view.path)
    }
  }
}

// ---- Tracked timers ---------------------------------------------------------
// Wraps setTimeout so destroyed() can clear pending callbacks. Avoids late
// callbacks running against a torn-down hook (and any DOM nodes it owned).

function trackedSetTimeout(ctx, fn, ms) {
  if (!ctx) return setTimeout(fn, ms)
  if (!ctx._timers) ctx._timers = new Set()
  const id = setTimeout(() => {
    if (ctx._timers) ctx._timers.delete(id)
    fn()
  }, ms)
  ctx._timers.add(id)
  return id
}

function render(ctx) {
  __activeCtx = ctx
  if (ctx.multiFile) {
    renderMultiFile(ctx)
  } else {
    renderDocument(ctx)
  }
  renderReviewConversation(ctx)
  applyHideResolved(ctx)
  pruneCodeViews(ctx)
  syncCodeRanges(ctx)
  restoreKeyboardFocus(ctx)
  buildChangeGroups(ctx)
}

// ---- Multi-file rendering ---------------------------------------------------

function renderMultiFile(ctx) {
  saveOpenFormContent(ctx)
  const container = ctx.el
  container.classList.add('multi-file')

  // Measure actual header height and set CSS variable for sticky positioning.
  // Uses getBoundingClientRect (sub-pixel accurate) and updates on resize so
  // the mobile browser chrome appearing/disappearing doesn't create a gap.
  const header = document.querySelector('.crit-header')
  function updateHeaderHeight() {
    if (header) {
      document.documentElement.style.setProperty('--crit-header-height', header.getBoundingClientRect().height + 'px')
    }
  }
  updateHeaderHeight()
  // renderMultiFile runs on every render(ctx) — remove any prior handler
  // before re-binding so listeners don't accumulate across re-renders.
  // destroyed() removes the latest one stored on ctx._resizeHandler.
  if (ctx._resizeHandler) {
    window.removeEventListener('resize', ctx._resizeHandler)
  }
  ctx._resizeHandler = updateHeaderHeight
  window.addEventListener('resize', updateHeaderHeight)

  // Remove only the files container, preserving loading text on first render
  const existing = container.querySelector('.files-container')
  if (existing) {
    existing.remove()
  } else {
    // First render — clear the loading placeholder
    container.innerHTML = ''
  }

  const filesContainer = document.createElement('div')
  filesContainer.className = 'files-container'
  filesContainer.id = 'filesContainer'

  for (const file of ctx.files) {
    filesContainer.appendChild(renderFileSection(ctx, file))
  }

  container.appendChild(filesContainer)

  // Attach delegated mouse + touch handlers for comment initiation (one each
  // per container, instead of per-block listeners that are O(n) on large diffs)
  attachGutterMouseHandler(filesContainer, ctx)
  attachGutterTouchHandler(filesContainer, ctx)

  // Update comment count
  updateCommentCount(ctx)
  // Update file tree
  renderFileTree(ctx)
  // Update mobile file picker
  renderMobileFilePicker(ctx)
  // Hide TOC only in multi-file mode (file tree replaces it)
  if (ctx.files.length > 1) {
    const tocToggle = document.getElementById('crit-toc-toggle')
    if (tocToggle) tocToggle.style.display = 'none'
    const tocPanel = document.getElementById('crit-toc')
    if (tocPanel) tocPanel.style.display = 'none'
  }
  // Update viewed counter in header
  updateViewedCount(ctx)
}

// ---- Round diff helpers (ported from crit local) ----------------------------

// <template> content is inert: parsing a remote <img> here fetches nothing,
// where a detached <div> would start loading it.
function htmlToText(html) {
  const tmp = document.createElement('template')
  tmp.innerHTML = html
  return tmp.content.textContent || ''
}

function lineSimilarity(a, b) {
  if (a === b) return 1
  if (!a || !b) return 0
  const wordRe = /^\w+$/
  const tokA = tokenize(a).filter(t => wordRe.test(t))
  const tokB = tokenize(b).filter(t => wordRe.test(t))
  if (tokA.length === 0 && tokB.length === 0) return 1
  if (tokA.length === 0 || tokB.length === 0) return 0
  const counts = {}
  for (let i = 0; i < tokA.length; i++) {
    counts[tokA[i]] = (counts[tokA[i]] || 0) + 1
  }
  let common = 0
  for (let i = 0; i < tokB.length; i++) {
    if (counts[tokB[i]] > 0) { common++; counts[tokB[i]]-- }
  }
  return (2 * common) / (tokA.length + tokB.length)
}

function bestWordDiffPairing(delTexts, addTexts) {
  const delCount = delTexts.length
  const addCount = addTexts.length
  const pairCount = Math.min(delCount, addCount)
  if (pairCount === 0) return []
  if (delCount + addCount > 8) return []
  if (delCount === 1 && addCount === 1) {
    return lineSimilarity(delTexts[0], addTexts[0]) >= 0.4 ? [[0, 0]] : []
  }
  const candidates = []
  for (let d = 0; d < delCount; d++) {
    for (let a = 0; a < addCount; a++) {
      candidates.push({ d, a, score: lineSimilarity(delTexts[d], addTexts[a]) })
    }
  }
  candidates.sort((x, y) => y.score - x.score)
  const usedDels = {}
  const usedAdds = {}
  const pairs = []
  for (let i = 0; i < candidates.length; i++) {
    const c = candidates[i]
    if (usedDels[c.d] || usedAdds[c.a]) continue
    if (c.score < 0.4) break
    pairs.push([c.d, c.a])
    usedDels[c.d] = true
    usedAdds[c.a] = true
    if (pairs.length === pairCount) break
  }
  return pairs
}

function applyWordDiffPairBlocks(oldBlock, newBlock) {
  const oldText = htmlToText(oldBlock.html).replace(/\n/g, ' ')
  const newText = htmlToText(newBlock.html).replace(/\n/g, ' ')
  const wd = wordDiff(oldText, newText)
  if (!wd) return
  const oldChangedChars = wd.oldRanges.reduce((s, r) => s + r[1] - r[0], 0)
  const newChangedChars = wd.newRanges.reduce((s, r) => s + r[1] - r[0], 0)
  if (oldText.length > 0 && oldChangedChars / oldText.length > 0.7) return
  if (newText.length > 0 && newChangedChars / newText.length > 0.7) return
  oldBlock.wordDiffHtml = applyWordDiffToHtml(oldBlock.html, wd.oldRanges, 'diff-word-del')
  newBlock.wordDiffHtml = applyWordDiffToHtml(newBlock.html, wd.newRanges, 'diff-word-add')
}

function classifyBlock(block, changedLines) {
  for (let ln = block.startLine; ln <= block.endLine; ln++) {
    if (changedLines.has(ln)) return true
  }
  return false
}

function annotateBlocksWithDiff(blocks, changedLines) {
  return blocks.map(b => Object.assign({}, b, { isDiff: classifyBlock(b, changedLines) }))
}

// Build sets of added/removed line numbers by diffing prev vs current content line by line.
// Uses a simple LCS approach on the line arrays to detect which lines changed.
function buildRoundDiffLineSets(prevContent, currContent) {
  const prevLines = prevContent.split('\n')
  const currLines = currContent.split('\n')

  // Build LCS table
  const m = prevLines.length
  const n = currLines.length
  // Use rolling two-row DP to reduce memory
  let prev = new Uint16Array(n + 1)
  let curr = new Uint16Array(n + 1)
  for (let i = 1; i <= m; i++) {
    for (let j = 1; j <= n; j++) {
      if (prevLines[i - 1] === currLines[j - 1]) {
        curr[j] = prev[j - 1] + 1
      } else {
        curr[j] = Math.max(prev[j], curr[j - 1])
      }
    }
    // Swap rows
    const tmp = prev
    prev = curr
    curr = tmp
    curr.fill(0)
  }

  // Backtrack — need full DP for this, rebuild with a more compact approach
  // Actually for backtracking we need the full table. Use a column-based approach.
  const dp = []
  for (let i = 0; i <= m; i++) dp[i] = new Uint16Array(n + 1)
  for (let i = 1; i <= m; i++) {
    for (let j = 1; j <= n; j++) {
      if (prevLines[i - 1] === currLines[j - 1]) {
        dp[i][j] = dp[i - 1][j - 1] + 1
      } else {
        dp[i][j] = Math.max(dp[i - 1][j], dp[i][j - 1])
      }
    }
  }

  const removedSet = new Set()
  const addedSet = new Set()
  let i = m, j = n
  while (i > 0 && j > 0) {
    if (prevLines[i - 1] === currLines[j - 1]) {
      i--; j--
    } else if (dp[i - 1][j] >= dp[i][j - 1]) {
      removedSet.add(i) // 1-based line number in prev
      i--
    } else {
      addedSet.add(j) // 1-based line number in curr
      j--
    }
  }
  while (i > 0) { removedSet.add(i); i-- }
  while (j > 0) { addedSet.add(j); j-- }

  return { added: addedSet, removed: removedSet }
}

function renderRoundDiffBlock(ctx, block, diffClass, file, commentable, blockIndex, commentsMap, commentedLineSet) {
  const frag = document.createDocumentFragment()
  const lineBlockEl = document.createElement('div')
  lineBlockEl.className = 'line-block'
  lineBlockEl.dataset.filePath = file.path
  if (commentable) {
    lineBlockEl.dataset.blockIndex = blockIndex
    lineBlockEl.dataset.startLine = block.startLine
    lineBlockEl.dataset.endLine = block.endLine
  }
  if (diffClass) lineBlockEl.classList.add(diffClass)

  let blockComments = null
  if (commentable) {
    blockComments = getCommentsForBlock(block, commentsMap)
    if (blockHasComment(block, commentedLineSet)) lineBlockEl.classList.add('has-comment')

    const hasFormForBlock = ctx.activeForms.some(f =>
      !f.editingId && block.startLine >= f.startLine && block.endLine <= f.endLine &&
      (f.filePath || null) === (file.path || null)
    )
    const inCurrentSelection = ctx.selectionStart !== null && ctx.selectionEnd !== null &&
      block.startLine >= ctx.selectionStart && block.endLine <= ctx.selectionEnd
    if (inCurrentSelection) lineBlockEl.classList.add('selected')
    if (hasFormForBlock && !inCurrentSelection) lineBlockEl.classList.add('form-selected')
    // Match crit/Pierre: one gutter utility at the bottom of the selected range.
    if (inCurrentSelection && ctx.dragState &&
        (ctx.dragState.filePath || null) === (file.path || null) &&
        block.startLine <= ctx.selectionEnd && block.endLine >= ctx.selectionEnd) {
      lineBlockEl.classList.add('drag-endpoint')
    }

    // Comment gutter
    const commentGutter = document.createElement('div')
    commentGutter.className = 'line-comment-gutter'
    commentGutter.dataset.startLine = block.startLine
    commentGutter.dataset.endLine = block.endLine
    commentGutter.dataset.filePath = file.path
    if (ctx.canComment !== false) {
      const lineAdd = document.createElement('span')
      lineAdd.className = 'line-add'
      lineAdd.textContent = '+'
      commentGutter.appendChild(lineAdd)
      // mousedown handled by delegated attachGutterMouseHandler on the container
    }
    lineBlockEl.appendChild(commentGutter)
  } else {
    const roGutter = document.createElement('div')
    roGutter.className = 'line-comment-gutter diff-no-comment'
    lineBlockEl.appendChild(roGutter)
  }

  // Line number gutter
  const gutter = document.createElement('div')
  gutter.className = 'line-gutter'
  const lineNum = document.createElement('span')
  lineNum.className = 'line-num' + (commentable ? '' : ' line-no-comment')
  lineNum.textContent = block.startLine
  gutter.appendChild(lineNum)
  lineBlockEl.insertBefore(gutter, lineBlockEl.firstChild)

  // Content
  const contentEl = document.createElement('div')
  let contentClasses = 'line-content'
  if (block.isEmpty) contentClasses += ' empty-line'
  if (block.cssClass) contentClasses += ' ' + block.cssClass
  contentEl.className = contentClasses
  // Word-diff spans are spliced into already-sanitized HTML as a string, so
  // clean the result again before it reaches the page.
  let html = block.wordDiffHtml ? sanitizeRenderedHtml(block.wordDiffHtml) : block.html
  html = processTaskLists(html)
  html = rewriteImageSrcs(html, file.path, ctx.reviewToken)
  contentEl.innerHTML = html
  applyAutoTextDirection(contentEl)
  lineBlockEl.appendChild(contentEl)

  frag.appendChild(lineBlockEl)

  // Comments after block (only on commentable/new side)
  if (commentable && blockComments) {
    for (const comment of blockComments) {
      frag.appendChild(createCommentElement(comment, ctx))
    }
    const formsHere = ctx.activeForms.filter(f =>
      !f.editingId && f.afterBlockIndex === blockIndex &&
      (f.filePath || null) === (file.path || null)
    )
    for (const formObj of formsHere) {
      frag.appendChild(createCommentForm(formObj, ctx))
    }
  }

  return frag
}

function renderRenderedDiffSplit(ctx, md, file, prevContent) {
  const container = document.createElement('div')
  container.className = 'diff-view'

  const prevBlocks = buildLineBlocks(md, prevContent)
  const currBlocks = file.lineBlocks
  const lineSets = buildRoundDiffLineSets(prevContent, file.content)
  const prevAnnotated = annotateBlocksWithDiff(prevBlocks, lineSets.removed)
  const currAnnotated = annotateBlocksWithDiff(currBlocks, lineSets.added)

  // Word-level diffs for paired changed blocks
  const prevDiffBlocks = prevAnnotated.filter(b => b.isDiff)
  const currDiffBlocks = currAnnotated.filter(b => b.isDiff)
  const pairCount = Math.min(prevDiffBlocks.length, currDiffBlocks.length)
  for (let p = 0; p < pairCount; p++) {
    applyWordDiffPairBlocks(prevDiffBlocks[p], currDiffBlocks[p])
  }

  // Labels row
  const leftLabel = document.createElement('div')
  leftLabel.className = 'diff-view-side-label'
  leftLabel.textContent = 'Previous round'
  container.appendChild(leftLabel)
  const rightLabel = document.createElement('div')
  rightLabel.className = 'diff-view-side-label'
  rightLabel.textContent = 'Current round'
  container.appendChild(rightLabel)

  // Two-pointer merge for horizontal alignment
  const commentsMap = buildCommentsMap(file.comments)
  const commentedLineSet = buildCommentedLineSet(file.comments, ctx)
  let oldIdx = 0, newIdx = 0

  while (oldIdx < prevAnnotated.length || newIdx < currAnnotated.length) {
    const leftCell = document.createElement('div')
    leftCell.className = 'diff-view-cell'
    const rightCell = document.createElement('div')
    rightCell.className = 'diff-view-cell'

    if (oldIdx >= prevAnnotated.length) {
      rightCell.appendChild(renderRoundDiffBlock(ctx, currAnnotated[newIdx], 'diff-added', file, true, newIdx, commentsMap, commentedLineSet))
      newIdx++
    } else if (newIdx >= currAnnotated.length) {
      leftCell.appendChild(renderRoundDiffBlock(ctx, prevAnnotated[oldIdx], 'diff-removed', file, false, oldIdx, null, null))
      oldIdx++
    } else if (prevAnnotated[oldIdx].isDiff && currAnnotated[newIdx].isDiff) {
      leftCell.appendChild(renderRoundDiffBlock(ctx, prevAnnotated[oldIdx], 'diff-removed', file, false, oldIdx, null, null))
      rightCell.appendChild(renderRoundDiffBlock(ctx, currAnnotated[newIdx], 'diff-added', file, true, newIdx, commentsMap, commentedLineSet))
      oldIdx++
      newIdx++
    } else if (prevAnnotated[oldIdx].isDiff) {
      leftCell.appendChild(renderRoundDiffBlock(ctx, prevAnnotated[oldIdx], 'diff-removed', file, false, oldIdx, null, null))
      oldIdx++
    } else if (currAnnotated[newIdx].isDiff) {
      rightCell.appendChild(renderRoundDiffBlock(ctx, currAnnotated[newIdx], 'diff-added', file, true, newIdx, commentsMap, commentedLineSet))
      newIdx++
    } else {
      leftCell.appendChild(renderRoundDiffBlock(ctx, prevAnnotated[oldIdx], null, file, false, oldIdx, null, null))
      rightCell.appendChild(renderRoundDiffBlock(ctx, currAnnotated[newIdx], null, file, true, newIdx, commentsMap, commentedLineSet))
      oldIdx++
      newIdx++
    }

    container.appendChild(leftCell)
    container.appendChild(rightCell)
  }

  return container
}

function renderRenderedDiffUnified(ctx, md, file, prevContent) {
  const container = document.createElement('div')
  container.className = 'diff-view-unified'

  const prevBlocks = buildLineBlocks(md, prevContent)
  const currBlocks = file.lineBlocks
  const lineSets = buildRoundDiffLineSets(prevContent, file.content)

  const commentsMap = buildCommentsMap(file.comments)
  const commentedLineSet = buildCommentedLineSet(file.comments, ctx)

  let oldIdx = 0, newIdx = 0

  while (oldIdx < prevBlocks.length || newIdx < currBlocks.length) {
    if (oldIdx >= prevBlocks.length) {
      container.appendChild(renderRoundDiffBlock(ctx, currBlocks[newIdx], 'diff-added', file, true, newIdx, commentsMap, commentedLineSet))
      newIdx++
    } else if (newIdx >= currBlocks.length) {
      container.appendChild(renderRoundDiffBlock(ctx, prevBlocks[oldIdx], 'diff-removed', file, false, oldIdx, null, null))
      oldIdx++
    } else if (classifyBlock(prevBlocks[oldIdx], lineSets.removed)) {
      // Collect consecutive removed blocks
      const removedRun = []
      while (oldIdx < prevBlocks.length && classifyBlock(prevBlocks[oldIdx], lineSets.removed)) {
        removedRun.push(oldIdx)
        oldIdx++
      }
      // Collect consecutive added blocks
      const addedRun = []
      while (newIdx < currBlocks.length && classifyBlock(currBlocks[newIdx], lineSets.added)) {
        addedRun.push(newIdx)
        newIdx++
      }
      // Pair removed/added blocks by similarity for word diff
      const rmTexts = removedRun.map(idx => htmlToText(prevBlocks[idx].html))
      const adTexts = addedRun.map(idx => htmlToText(currBlocks[idx].html))
      const mdPairs = bestWordDiffPairing(rmTexts, adTexts)
      for (const [rIdx, aIdx] of mdPairs) {
        applyWordDiffPairBlocks(prevBlocks[removedRun[rIdx]], currBlocks[addedRun[aIdx]])
      }
      // Emit all removed then all added
      for (const ri of removedRun) {
        container.appendChild(renderRoundDiffBlock(ctx, prevBlocks[ri], 'diff-removed', file, false, ri, null, null))
      }
      for (const ai of addedRun) {
        container.appendChild(renderRoundDiffBlock(ctx, currBlocks[ai], 'diff-added', file, true, ai, commentsMap, commentedLineSet))
      }
    } else if (classifyBlock(currBlocks[newIdx], lineSets.added)) {
      container.appendChild(renderRoundDiffBlock(ctx, currBlocks[newIdx], 'diff-added', file, true, newIdx, commentsMap, commentedLineSet))
      newIdx++
    } else {
      container.appendChild(renderRoundDiffBlock(ctx, currBlocks[newIdx], null, file, true, newIdx, commentsMap, commentedLineSet))
      newIdx++
      oldIdx++
    }
  }

  return container
}

// ===== Code files (Pierre) =====
// Code files render through Pierre's File component (code-file-view.js), as
// crit renders files-mode code files: Shiki highlighting, line numbers, the
// hover "+" and gutter range selection, comment threads and open forms as line
// annotations. Views are kept per path across render(ctx): a render moves each
// view's element into the new section and re-publishes its annotations, so a
// comment or form change never re-highlights the file.

// Shadow-root decorations shared by every code view: comment-range and
// open-form line tints (one adopted stylesheet), quote highlights, labels.
const pierreDecorations = pierreDOM.createDecorations()

function codeViewOptions(ctx) {
  return { display: displayOptions(), themeType: themeType(), commentable: ctx.canComment !== false }
}

function commentsForPath(ctx, filePath) {
  if (!ctx.multiFile) return ctx.comments
  const file = ctx.files.find(f => f.path === filePath)
  return file ? file.comments : []
}

// Forms opened on a file. Single-file reviews may hold forms without a path
// (opened before the path was known); they belong to the one file.
function formsForPath(ctx, filePath) {
  return ctx.activeForms.filter(f => (f.filePath || (ctx.multiFile ? null : ctx.singleFilePath)) === filePath)
}

function codeFileAnnotations(ctx, view) {
  return annotationsForCodeFile({
    comments: commentsForPath(ctx, view.path),
    forms: formsForPath(ctx, view.path),
    lineTotal: view.lineTotal,
    hideResolved: isHideResolved(ctx),
  })
}

function buildCodeAnnotation(ctx, filePath, metadata) {
  let el = null
  if (metadata.kind === 'thread') {
    const comment = commentsForPath(ctx, filePath).find(c => c.id === metadata.id)
    const editForm = findFormForEdit(ctx, metadata.id)
    if (editForm && editForm.codeAnnotation) return editForm.codeAnnotation
    if (comment) el = createCommentElement(comment, ctx)
    if (editForm) editForm.codeAnnotation = el
  } else if (metadata.kind === 'form') {
    const form = ctx.activeForms.find(f => f.formKey === metadata.id)
    if (form) el = createCommentForm(form, ctx)
  }
  if (el) el.classList.add('pierre-annotation')
  return el
}

// Quoted text of comments and open forms, highlighted inside the file's
// shadow root (CSS Custom Highlight API, crit-pierre-dom.js).
function codeQuotes(ctx, filePath) {
  const quoted = commentsForPath(ctx, filePath)
    .filter(c => c.quote && !c.resolved && c.scope !== 'file' && c.scope !== 'review')
    .map(c => ({ id: c.id, start: c.start_line, end: c.end_line, side: '', quote: c.quote, offset: c.quote_offset }))
  for (const f of formsForPath(ctx, filePath)) {
    if (f.quote && !f.editingId) quoted.push({ start: f.startLine, end: f.endLine, side: '', quote: f.quote, offset: f.quoteOffset })
  }
  return quoted
}

// An outdated comment's line is past the end of the file, so its quote is not
// drawn either.
function unlinkLineRef(card) {
  const label = card.querySelector('.comment-line-ref[role="link"]')
  if (!label) return
  label.removeAttribute('tabindex')
  label.removeAttribute('role')
  label.removeAttribute('title')
}

// Destroy a code view and drop it as the keyboard-selection target, so a
// later hideCodeSelection / showCodeSelection never calls into a dead view.
function destroyCodeView(ctx, view) {
  if (ctx._codeSelectionView === view) ctx._codeSelectionView = null
  view.destroy()
}

function codeViewFor(ctx, filePath, content) {
  const P = window.PierreDiffs
  if (!P) return null
  if (!ctx._codeViews) ctx._codeViews = new Map()
  let view = ctx._codeViews.get(filePath)
  if (view && view.content !== content) {
    destroyCodeView(ctx, view)
    view = null
  }
  if (view) return view
  view = createCodeFileView({
    P,
    pool: workerPool(),
    path: filePath,
    content,
    lang: fileLang(filePath),
    options: codeViewOptions(ctx),
    handlers: {
      buildAnnotation: metadata => buildCodeAnnotation(ctx, filePath, metadata),
      onGutterRange: range => openForm(ctx, {
        filePath, afterBlockIndex: null, startLine: range.startLine, endLine: range.endLine, editingId: null,
      }),
      onTouchLine: line => openForm(ctx, {
        filePath, afterBlockIndex: null, startLine: line, endLine: line, editingId: null,
      }),
      // Pierre pins its hover "+" to a selected line, so keyboard focus drawn
      // with the line selection hides while the mouse is over code (crit:
      // pierreLineEnter). The focus itself stays; j/k continue from it.
      onLineEnter: props => {
        if (props.event && props.event.pointerType === 'mouse' && !ctx.visualMode) hideCodeSelection(ctx)
      },
      onPostRender: (host, phase) => {
        if (!host) return
        if (phase === 'unmount') pierreDecorations.unmount(host)
        else pierreDecorations.mount(host, filePath, codeQuotes(ctx, filePath))
      },
    },
  })
  ctx._codeViews.set(filePath, view)
  return view
}

function codeRendererError() {
  const el = document.createElement('div')
  el.className = 'diff-deleted-placeholder crit-code-load-error'
  el.setAttribute('role', 'alert')
  el.textContent = 'The code renderer failed to load. Reload the page to try again.'
  return el
}

// Mount a code file's view into `body` and publish its annotations.
function renderCodeBody(ctx, filePath, content, body) {
  const view = codeViewFor(ctx, filePath, content)
  if (!view) {
    body.appendChild(codeRendererError())
    return
  }
  body.appendChild(view.element)
  view.update(codeFileAnnotations(ctx, view))
}

// Re-publish one code file's annotations (comment added/removed/resolved).
// Returns false when the path is not a rendered code file.
function refreshCodeFile(ctx, filePath) {
  const view = ctx._codeViews && ctx._codeViews.get(filePath || (ctx.multiFile ? null : ctx.singleFilePath))
  if (!view || !view.element.isConnected) return false
  const focused = document.activeElement
  const editing = focused && view.element.contains(focused) && focused.matches('.comment-form textarea')
  view.update(codeFileAnnotations(ctx, view))
  // Removing an earlier annotation can change Pierre's slot index. The
  // cached editor survives, but its brief detachment drops browser focus.
  if (editing) requestAnimationFrame(() => {
    if (focused.isConnected && document.activeElement === document.body) focused.focus({ preventScroll: true })
  })
  syncCodeRanges(ctx)
  return true
}

// Views whose file is no longer on the page (review reloaded with other
// files) are torn down after a render.
function pruneCodeViews(ctx) {
  if (!ctx._codeViews) return
  for (const [path, view] of ctx._codeViews) {
    if (!view.element.isConnected) {
      destroyCodeView(ctx, view)
      ctx._codeViews.delete(path)
    }
  }
}

// Line tints like the document's .has-comment / .form-selected blocks: lines a
// comment covers, and the range of each open form. Pierre has no per-line
// decoration option, so this is CSS in its shadow roots keyed on the host's
// data-crit-path (crit: pierreCommentRangeCSS).
function syncCodeRanges(ctx) {
  const hideResolved = isHideResolved(ctx)
  const commented = []
  const forming = []
  for (const view of (ctx._codeViews ? ctx._codeViews.values() : [])) {
    const file = { path: view.path }
    const commentRanges = commentsForPath(ctx, view.path)
      .filter(c => c.scope !== 'file' && c.scope !== 'review' && c.start_line && c.end_line && !(hideResolved && c.resolved))
      .map(c => ({ start: c.start_line, end: c.end_line }))
    const formRanges = formsForPath(ctx, view.path)
      .filter(f => !f.editingId && f.scope !== 'file' && f.scope !== 'review' && f.startLine)
      .map(f => ({ start: f.startLine, end: f.endLine }))
    commented.push(...pierreDOM.pierreLineSelectors(file, commentRanges, false, true, []))
    forming.push(...pierreDOM.pierreLineSelectors(file, formRanges, false, true, []))
  }
  let css = ''
  if (commented.length) css += Array.from(new Set(commented)).join(',\n') + ' { background-color: var(--crit-comment-range-bg); }'
  if (forming.length) css += Array.from(new Set(forming)).join(',\n') + ' { background-color: var(--crit-brand-subtle); }'
  pierreDecorations.setRangeCSS(css)
}

// Display settings, theme or theme type changed: every code view re-renders
// with the current options.
function refreshCodeViewOptions(ctx) {
  if (!ctx._codeViews) return
  const options = codeViewOptions(ctx)
  for (const view of ctx._codeViews.values()) view.setOptions(options)
}

// Keyboard focus in code is drawn with Pierre's line selection.
function showCodeSelection(ctx, filePath, start, end) {
  const view = ctx._codeViews && ctx._codeViews.get(filePath)
  if (!view) return null
  if (ctx._codeSelectionView && ctx._codeSelectionView !== view) ctx._codeSelectionView.setSelectedLines(null)
  view.setSelectedLines({ start, end })
  ctx._codeSelectionView = view
  return view
}

function hideCodeSelection(ctx) {
  if (!ctx._codeSelectionView) return
  ctx._codeSelectionView.setSelectedLines(null)
  ctx._codeSelectionView = null
}

// Comments on lines past the end of a code file, shown with the file-level
// comments (crit: the "outdated" block).
function buildOutdatedComments(ctx, comments) {
  const section = document.createElement('div')
  section.className = 'outdated-diff-comments'
  for (const c of comments) {
    const el = createCommentElement(c, ctx)
    el.classList.add('outdated-comment')
    unlinkLineRef(el)
    const headerLeft = el.querySelector('.comment-header-left')
    if (headerLeft) {
      const badge = document.createElement('span')
      badge.className = 'outdated-badge'
      badge.textContent = 'Outdated'
      headerLeft.appendChild(badge)
    }
    section.appendChild(el)
  }
  return section
}

function renderFileSection(ctx, file) {
  const section = document.createElement('details')
  section.className = 'file-section'
  section.id = 'file-section-' + CSS.escape(file.path)
  section.dataset.filePath = file.path
  if (!file.collapsed) section.open = true

  const header = document.createElement('summary')
  header.className = 'file-header'

  // Scroll correction on collapse
  header.addEventListener('click', function(e) {
    if (e.target.closest('.file-header-viewed') || e.target.closest('.file-comment-btn') || e.target.closest('.file-header-toggle')) {
      e.preventDefault()
      return
    }
    if (e.target.closest('.crit-round-diff-btn')) {
      // Allow the link to navigate; never call e.preventDefault() here.
      return
    }
    if (section.open) {
      e.preventDefault()
      setFileSectionOpen(section, file, false)
    }
  })
  section.addEventListener('toggle', function() {
    file.collapsed = !section.open
  })

  const fileComments = file.comments.filter(c => c.scope === 'file')
  const dirParts = file.path.split('/')
  const fileName = dirParts.pop()
  const dirPath = dirParts.length > 0 ? dirParts.join('/') + '/' : ''

  const rawHref = '/r/' + encodeURIComponent(ctx.reviewToken) + '/raw/' +
    file.path.split('/').map(encodeURIComponent).join('/')

  header.innerHTML =
    '<div class="file-header-chevron" title="' + escapeHtml(shortcutTitle('Collapse or expand', 'toggle_collapse')) + '"><svg width="16" height="16" viewBox="0 0 16 16" fill="currentColor"><path d="M12.78 5.22a.749.749 0 0 1 0 1.06l-4.25 4.25a.749.749 0 0 1-1.06 0L3.22 6.28a.749.749 0 1 1 1.06-1.06L8 8.939l3.72-3.719a.749.749 0 0 1 1.06 0Z"/></svg></div>' +
    '<svg class="file-header-icon" viewBox="0 0 16 16" fill="var(--crit-editor-fg-muted)"><path fill-rule="evenodd" d="M3.75 1.5a.25.25 0 0 0-.25.25v11.5c0 .138.112.25.25.25h8.5a.25.25 0 0 0 .25-.25V6H9.75A1.75 1.75 0 0 1 8 4.25V1.5H3.75zm5.75.56v2.19c0 .138.112.25.25.25h2.19L9.5 2.06zM2 1.75C2 .784 2.784 0 3.75 0h5.086c.464 0 .909.184 1.237.513l3.414 3.414c.329.328.513.773.513 1.237v8.086A1.75 1.75 0 0 1 12.25 15h-8.5A1.75 1.75 0 0 1 2 13.25V1.75z"/></svg>' +
    '<span class="file-header-name"><span class="dir">' + escapeHtml(dirPath) + '</span><span class="filename">' + escapeHtml(fileName) + '</span>' +
      '<button type="button" class="file-header-copy-path" aria-label="Copy file path"><svg width="14" height="14" viewBox="0 0 16 16" fill="currentColor"><path fill-rule="evenodd" d="M0 6.75C0 5.784.784 5 1.75 5h1.5a.75.75 0 0 1 0 1.5h-1.5a.25.25 0 0 0-.25.25v7.5c0 .138.112.25.25.25h7.5a.25.25 0 0 0 .25-.25v-1.5a.75.75 0 0 1 1.5 0v1.5A1.75 1.75 0 0 1 9.25 16h-7.5A1.75 1.75 0 0 1 0 14.25v-7.5z"/><path fill-rule="evenodd" d="M5 1.75C5 .784 5.784 0 6.75 0h7.5C15.216 0 16 .784 16 1.75v7.5A1.75 1.75 0 0 1 14.25 11h-7.5A1.75 1.75 0 0 1 5 9.25v-7.5zm1.75-.25a.25.25 0 0 0-.25.25v7.5c0 .138.112.25.25.25h7.5a.25.25 0 0 0 .25-.25v-7.5a.25.25 0 0 0-.25-.25h-7.5z"/></svg></button>' +
    '</span>' +
    (file.orphaned ? '<span class="file-header-badge removed">Removed</span>' : '') +
    '<a class="crit-round-diff-btn" href="' + rawHref + '" target="_blank" rel="noopener" title="View raw">Raw</a>'

  ;(function(filePath) {
    const copyPathBtn = header.querySelector('.file-header-copy-path')
    const clipboardSVG = copyPathBtn.innerHTML
    const checkSVG = '<svg width="14" height="14" viewBox="0 0 16 16" fill="currentColor"><path d="M13.78 4.22a.75.75 0 0 1 0 1.06l-7.25 7.25a.75.75 0 0 1-1.06 0L2.22 9.28a.751.751 0 0 1 .018-1.042.751.751 0 0 1 1.042-.018L6 10.94l6.72-6.72a.75.75 0 0 1 1.06 0z"/></svg>'
    copyPathBtn.addEventListener('click', function(e) {
      e.preventDefault()
      e.stopPropagation()
      copyText(filePath).then(function() {
        copyPathBtn.innerHTML = checkSVG
        setTimeout(function() { copyPathBtn.innerHTML = clipboardSVG }, 1500)
      }).catch(function() { /* copy failed: keep the clipboard icon */ })
    })
  })(file.path)

  // Diagram / Source toggle for a file a renderer claims (*.mmd), Document /
  // Source for markdown.
  if (!file.orphaned && hasFileViewToggle(ctx, file.path)) header.appendChild(renderFileViewToggle(ctx, file.path))

  // File comment button — not for orphaned files (no point adding comments to removed files).
  // Also gated on canComment: when policy disallows new comments, don't create the
  // affordance or its click handler.
  if (!file.orphaned && ctx.canComment !== false) {
    const fileCommentBtn = document.createElement('button')
    fileCommentBtn.className = 'file-comment-btn'
    fileCommentBtn.title = 'Add file comment'
    fileCommentBtn.innerHTML = '<svg viewBox="0 0 16 16" fill="currentColor"><path d="M1 2.75C1 1.784 1.784 1 2.75 1h10.5c.966 0 1.75.784 1.75 1.75v7.5A1.75 1.75 0 0 1 13.25 12H9.06l-2.573 2.573A1.458 1.458 0 0 1 4 13.543V12H2.75A1.75 1.75 0 0 1 1 10.25Zm1.75-.25a.25.25 0 0 0-.25.25v7.5c0 .138.112.25.25.25h2a.75.75 0 0 1 .75.75v2.19l2.72-2.72a.749.749 0 0 1 .53-.22h4.5a.25.25 0 0 0 .25-.25v-7.5a.25.25 0 0 0-.25-.25Z"/></svg>'
    fileCommentBtn.addEventListener('click', function(e) {
      e.preventDefault()
      e.stopPropagation()
      openFileCommentForm(ctx, file.path)
    })
    header.appendChild(fileCommentBtn)
  }

  // Viewed checkbox
  const viewedLabel = document.createElement('label')
  viewedLabel.className = 'file-header-viewed'
  viewedLabel.title = shortcutTitle('Viewed', 'toggle_viewed')
  viewedLabel.innerHTML = '<input type="checkbox"' + (file.viewed ? ' checked' : '') + '><span>Viewed</span>'
  viewedLabel.addEventListener('click', function(e) {
    e.stopPropagation()
  })
  viewedLabel.querySelector('input').addEventListener('change', function() {
    toggleViewed(ctx, file.path)
  })
  header.appendChild(viewedLabel)

  section.appendChild(header)

  // File-level comments (between header and body)
  // For orphaned files, render ALL comments here (no line blocks to anchor to)
  const isOrphaned = file.orphaned
  const displayComments = isOrphaned ? file.comments : fileComments
  // Code-file comments on lines the file no longer has
  const outdatedComments = (!isOrphaned && showsCodeView(ctx, file.path))
    ? file.comments.filter(c => isOutdatedLineComment(c, lineCount(file.content)) && !(c.resolved && isHideResolved(ctx)))
    : []
  if (displayComments.length > 0 || outdatedComments.length > 0 || (!isOrphaned && ctx.activeForms.some(f => f.scope === 'file' && f.filePath === file.path))) {
    const fileCommentsContainer = document.createElement('div')
    fileCommentsContainer.className = 'file-comments'
    for (const c of displayComments) {
      const card = renderPanelCard(ctx, c, file.path)
      card.style.cursor = ''
      fileCommentsContainer.appendChild(card)
    }
    // Render file comment form if active (not for orphaned files)
    if (!isOrphaned) {
      const fileForm = ctx.activeForms.find(f => f.scope === 'file' && f.filePath === file.path)
      if (fileForm) {
        fileCommentsContainer.appendChild(renderCommentFormUI(ctx, fileForm))
      }
    }
    if (outdatedComments.length > 0) {
      fileCommentsContainer.appendChild(buildOutdatedComments(ctx, outdatedComments))
    }
    section.appendChild(fileCommentsContainer)
  }

  // File body — render using renderBlock per block, or diff view if round diff is active
  const body = document.createElement('div')
  const renderedFile = !file.orphaned && showsRenderedFile(ctx, file.path)
  const codeView = !file.orphaned && showsCodeView(ctx, file.path)
  body.className = 'file-body' + (codeView ? ' crit-code-body' : '')

  if (file.orphaned) {
    // Orphaned files show a placeholder instead of content
    const placeholder = document.createElement('div')
    placeholder.className = 'diff-deleted-placeholder orphaned-placeholder'
    placeholder.textContent = 'This file is no longer part of the review.'
    body.appendChild(placeholder)
  } else if (renderedFile) {
    appendDocumentBlocks(ctx, body, renderedFileBlocks(file.path, file.content),
      buildCommentsMap(file.comments), buildCommentedLineSet(file.comments, ctx), file.path)
  } else if (codeView) {
    renderCodeBody(ctx, file.path, file.content, body)
  } else {
    const prevContent = ctx.prevRoundSnapshots[file.path]
    if (ctx.showRoundDiff && prevContent != null) {
      // Round diff mode — render split or unified diff view
      const isSplit = ctx.diffMode === 'split'
      body.classList.toggle('diff-split', isSplit)
      const diffContainer = isSplit
        ? renderRenderedDiffSplit(ctx, ctx.md, file, prevContent)
        : renderRenderedDiffUnified(ctx, ctx.md, file, prevContent)
      body.appendChild(diffContainer)
    } else {
      const commentsMap = buildCommentsMap(file.comments)
      const commentedLineSet = buildCommentedLineSet(file.comments, ctx)
      appendDocumentBlocks(ctx, body, file.lineBlocks, commentsMap, commentedLineSet, file.path)
    }
    replaceBrokenImages(body)
  }

  section.appendChild(body)
  highlightQuotesInSection(section, file, ctx.activeForms)
  return section
}

// ===== Quote Highlighting in Document/Diff Body =====

// onlyContent limits the pass to one .line-content (a block re-rendered
// after the first pass, e.g. a diagram drawn later).
function highlightQuotesInSection(sectionEl, file, activeForms, onlyContent) {
  var quotedComments = file.comments.filter(function(c) { return c.quote && !c.resolved })

  // Include quotes from open comment forms (shown before the comment is saved)
  if (activeForms) {
    activeForms.forEach(function(f) {
      if (f.quote && !f.editingId && (f.filePath || null) === (file.path || null)) {
        quotedComments.push({
          quote: f.quote,
          start_line: f.startLine,
          end_line: f.endLine,
          id: f.formKey,
          resolved: false,
          side: f.side,
        })
      }
    })
  }

  if (quotedComments.length === 0) return

  // Index content elements once per mount. The old code ran a
  // full-section querySelectorAll scan per quoted line (O(Q × L) DOM
  // queries), which dominated mount time on large files with quoted
  // comments. One pass here, O(1) map lookups per quoted line below.
  var pathEsc = CSS.escape(file.path)
  var docLineMap = new Map() // source line -> .line-content elements
  sectionEl.querySelectorAll('.line-block[data-file-path="' + pathEsc + '"]').forEach(function(el) {
    var s = parseInt(el.dataset.startLine)
    var e = parseInt(el.dataset.endLine)
    // Native table rows have one content element per cell. Other
    // blocks have one content div.
    var contents = []
    el.querySelectorAll('.line-content').forEach(function(content) {
      contents.push(content)
    })
    if (contents.length === 0) return
    for (var ln = s; ln <= e; ln++) {
      var arr = docLineMap.get(ln)
      if (!arr) {
        arr = []
        docLineMap.set(ln, arr)
      }
      for (var ci = 0; ci < contents.length; ci++) {
        if (arr.indexOf(contents[ci]) === -1) arr.push(contents[ci])
      }
    }
  })
  var diffLineMap = new Map() // lineNum + side -> .diff-content elements
  sectionEl.querySelectorAll('[data-diff-file-path="' + pathEsc + '"]').forEach(function(el) {
    // Elements without data-diff-side never matched (undefined !== any
    // comment side string), so they are left out of the index entirely.
    if (el.dataset.diffSide === undefined) return
    var key = el.dataset.diffLineNum + '' + el.dataset.diffSide
    var content = el.querySelector('.diff-content')
    if (!content) return
    var arr = diffLineMap.get(key)
    if (!arr) {
      arr = []
      diffLineMap.set(key, arr)
    }
    if (arr.indexOf(content) === -1) arr.push(content)
  })

  quotedComments.forEach(function(comment) {
    // Find the content elements in this comment's line range
    var contentEls = []
    // Filter by side to avoid matching the wrong line in unified diff
    // (deleted and added lines can share the same line number)
    var commentSide = comment.side || ''
    for (var ln = comment.start_line; ln <= comment.end_line; ln++) {
      // Document view: line-blocks with data-file-path
      var docEls = docLineMap.get(ln)
      if (docEls) {
        for (var di = 0; di < docEls.length; di++) {
          if (contentEls.indexOf(docEls[di]) === -1) contentEls.push(docEls[di])
        }
      }
      // Diff view: diff lines with data-diff-line-num
      var diffEls = diffLineMap.get(ln + '' + commentSide)
      if (diffEls) {
        for (var fi = 0; fi < diffEls.length; fi++) {
          if (contentEls.indexOf(diffEls[fi]) === -1) contentEls.push(diffEls[fi])
        }
      }
    }

    if (onlyContent) {
      if (contentEls.indexOf(onlyContent) === -1) return
      contentEls = [onlyContent]
    }
    if (contentEls.length === 0) return

    // Preserve a whitespace boundary between cells/line blocks while retaining
    // each real text node's offsets for DOM highlighting.
    var nodeRanges = []
    var fullText = ''
    contentEls.forEach(function(el, contentIndex) {
      if (contentIndex > 0) fullText += ' '
      var walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT, null)
      var node
      while ((node = walker.nextNode())) {
        if (node.textContent.length === 0) continue
        // A rendered block's hidden source is not what the reader sees.
        if (node.parentElement.closest('.crit-render-source[hidden], .crit-render-expand')) continue
        // Nor is a drawn diagram's <style>, <title> or <desc>.
        if (!isVisibleSvgText(node)) continue
        var start = fullText.length
        fullText += node.textContent
        nodeRanges.push({ node: node, start: start, end: fullText.length })
      }
    })

    if (nodeRanges.length === 0) return

    // Build concatenated text and find the quote within it.
    // Normalize the quote: collapse whitespace/newlines so cross-line selections match.
    var normalizedQuote = comment.quote.replace(/\s+/g, ' ')
    var normalizedFull = fullText.replace(/\s+/g, ' ')
    var quoteIdx = -1
    // Use quote_offset when available to disambiguate duplicate substrings
    if (comment.quote_offset != null) {
      var candidateIdx = comment.quote_offset
      if (normalizedFull.substring(candidateIdx, candidateIdx + normalizedQuote.length) === normalizedQuote) {
        quoteIdx = candidateIdx
      }
    }
    if (quoteIdx === -1) {
      quoteIdx = normalizedFull.indexOf(normalizedQuote)
    }
    if (quoteIdx === -1) {
      quoteIdx = normalizedFull.toLowerCase().indexOf(normalizedQuote.toLowerCase())
    }
    if (quoteIdx === -1) return

    // Map the normalized index back to the original fullText position.
    var origIdx = 0, normIdx = 0
    while (normIdx < quoteIdx && origIdx < fullText.length) {
      if (/\s/.test(fullText[origIdx])) {
        while (origIdx < fullText.length && /\s/.test(fullText[origIdx])) origIdx++
        normIdx++
      } else {
        origIdx++
        normIdx++
      }
    }
    quoteIdx = origIdx
    // Find the end position similarly
    var matchLen = 0, ni = 0
    while (ni < normalizedQuote.length && (origIdx + matchLen) < fullText.length) {
      if (/\s/.test(fullText[origIdx + matchLen])) {
        while ((origIdx + matchLen) < fullText.length && /\s/.test(fullText[origIdx + matchLen])) matchLen++
        ni++
      } else {
        matchLen++
        ni++
      }
    }

    // Walk text nodes to find which ones overlap with the quote range.
    var quoteEnd = quoteIdx + matchLen
    for (var i = 0; i < nodeRanges.length; i++) {
      var nodeRange = nodeRanges[i]
      var node = nodeRange.node
      if (nodeRange.end <= quoteIdx) continue
      if (nodeRange.start >= quoteEnd) break

      // This node overlaps with the quote range
      var startInNode = Math.max(0, quoteIdx - nodeRange.start)
      var endInNode = Math.min(node.textContent.length, quoteEnd - nodeRange.start)

      // Skip wrapping whitespace-only matches (e.g. newlines between blocks)
      var matchText = node.textContent.slice(startInNode, endInNode)
      if (!matchText.trim()) continue

      if (startInNode === 0 && endInNode === node.textContent.length) {
        // Wrap entire text node
        var mark = quoteMark(node, comment.id)
        node.parentNode.replaceChild(mark, node)
        mark.appendChild(node)
      } else {
        // Split and wrap partial text
        var before = node.textContent.slice(0, startInNode)
        var middle = node.textContent.slice(startInNode, endInNode)
        var after = node.textContent.slice(endInNode)
        var frag = document.createDocumentFragment()
        if (before) frag.appendChild(document.createTextNode(before))
        var mark = quoteMark(node, comment.id)
        mark.textContent = middle
        frag.appendChild(mark)
        if (after) frag.appendChild(document.createTextNode(after))
        node.parentNode.replaceChild(frag, node)
      }
    }
  })
}

const SVG_NS = 'http://www.w3.org/2000/svg'

// Text directly in an SVG element is visible only in <text>, <tspan> and
// <textPath>; a diagram's <style>, <title> and <desc> hold text too.
function isVisibleSvgText(node) {
  const parent = node.parentElement
  return parent.namespaceURI !== SVG_NS || /^(text|tspan|textPath)$/.test(parent.localName)
}

// The element that wraps a quoted part of textNode. SVG <text> does not draw
// an HTML <mark>, so a diagram label gets an SVG <tspan>.
function quoteMark(textNode, commentId) {
  const inSvg = textNode.parentElement.namespaceURI === SVG_NS
  const mark = inSvg ? document.createElementNS(SVG_NS, 'tspan') : document.createElement('mark')
  mark.setAttribute('class', 'quote-highlight')
  mark.dataset.commentId = commentId
  return mark
}

// A diagram is drawn after the document's first highlight pass, which could
// only see its hidden source: highlight quotes again in the drawn output.
// The renderer caches its clean output before it sends crit:rendered, so
// the marks can go in right away (crit: installRenderedQuoteHighlights).
function onRenderedQuotes(ctx, e) {
  const content = e.target.isConnected && e.target.closest('.line-content')
  const block = content && content.closest('.line-block[data-file-path]')
  if (!block) return
  const file = ctx.multiFile
    ? ctx.files.find(f => f.path === block.dataset.filePath)
    : { path: ctx.singleFilePath, comments: ctx.comments }
  if (!file) return
  content.querySelectorAll('.quote-highlight').forEach(mark => mark.replaceWith(...mark.childNodes))
  content.normalize()
  highlightQuotesInSection(block.closest('.file-section') || ctx.el, file, ctx.activeForms, content)
}

// ---- Render document --------------------------------------------------------

function buildCommentsMap(comments) {
  const map = {}
  for (const c of comments) {
    if (c.scope === 'file' || c.scope === 'review') continue
    if (!c.end_line) continue
    if (!map[c.end_line]) map[c.end_line] = []
    map[c.end_line].push(c)
  }
  return map
}

function buildCommentedLineSet(comments, ctx) {
  const set = new Set()
  const hideResolved = ctx ? isHideResolved(ctx) : readHideResolved()
  for (const c of comments) {
    if (c.scope === 'file' || c.scope === 'review') continue
    if (!c.start_line || !c.end_line) continue
    if (hideResolved && c.resolved) continue
    for (let ln = c.start_line; ln <= c.end_line; ln++) set.add(ln)
  }
  return set
}

function refreshCommentHighlights(ctx) {
  if (!ctx || !ctx.el || !ctx.comments) return
  // Build per-file commented line sets so we can include/exclude file paths.
  const byPath = new Map()
  const hideResolved = isHideResolved(ctx)
  for (const c of ctx.comments) {
    if (c.scope === 'file' || c.scope === 'review') continue
    if (!c.start_line || !c.end_line) continue
    if (hideResolved && c.resolved) continue
    const fp = c.file_path || null
    let set = byPath.get(fp)
    if (!set) { set = new Set(); byPath.set(fp, set) }
    for (let ln = c.start_line; ln <= c.end_line; ln++) set.add(ln)
  }
  ctx.el.querySelectorAll('.line-block').forEach(function(lb) {
    const start = parseInt(lb.dataset.startLine)
    const end = parseInt(lb.dataset.endLine)
    if (Number.isNaN(start) || Number.isNaN(end)) return
    const fp = lb.dataset.filePath || null
    const set = byPath.get(fp)
    let has = false
    if (set) {
      for (let ln = start; ln <= end; ln++) {
        if (set.has(ln)) { has = true; break }
      }
    }
    lb.classList.toggle('has-comment', has)
  })
}

function getCommentsForBlock(block, commentsMap) {
  const result = []
  for (let ln = block.startLine; ln <= block.endLine; ln++) {
    if (commentsMap[ln]) result.push(...commentsMap[ln])
  }
  return result
}

function blockHasComment(block, commentedLineSet) {
  for (let ln = block.startLine; ln <= block.endLine; ln++) {
    if (commentedLineSet.has(ln)) return true
  }
  return false
}

function nativeTableColCount(hint) {
  if (hint && hint.tagName === "TR" && hint.classList.contains("line-block") &&
      !hint.classList.contains("native-table-separator") && hint.cells.length) {
    return hint.cells.length
  }
  const table = hint && hint.closest && hint.closest("table.native-table")
  const sample = table && table.querySelector("tr.line-block:not(.native-table-separator)")
  return (sample && sample.cells.length) || 1
}

function wrapNativeTableAnnotation(element, colHint) {
  const row = document.createElement("tr")
  row.className = "native-table-annotation"
  if (element.dataset.filePath) row.dataset.filePath = element.dataset.filePath
  const cell = document.createElement("td")
  cell.colSpan = nativeTableColCount(colHint)
  cell.appendChild(element)
  row.appendChild(cell)
  return row
}

function renderBlock(ctx, block, index, commentsMap, commentedLineSet, filePath) {
  const fragment = document.createDocumentFragment()
  const isTableBlock = !!block.tableId

  const lineBlockEl = document.createElement(isTableBlock ? "tr" : "div")
  lineBlockEl.className = "line-block"
  if (isTableBlock && block.cssClass) {
    block.cssClass.split(/\s+/).forEach(className => {
      if (className) lineBlockEl.classList.add(className)
    })
  }
  lineBlockEl.dataset.blockIndex = index
  lineBlockEl.dataset.startLine = block.startLine
  lineBlockEl.dataset.endLine = block.endLine
  lineBlockEl.dataset.filePath = filePath || ''

  const blockComments = getCommentsForBlock(block, commentsMap)
  if (blockHasComment(block, commentedLineSet)) lineBlockEl.classList.add("has-comment")

  // Check if any active form covers this block for selection highlighting
  const hasFormForBlock = ctx.activeForms.some(f =>
    !f.editingId && block.startLine >= f.startLine && block.endLine <= f.endLine &&
    (f.filePath || null) === (filePath || null)
  )
  const inCurrentSelection = ctx.selectionStart !== null && ctx.selectionEnd !== null &&
    block.startLine >= ctx.selectionStart && block.endLine <= ctx.selectionEnd
  if (inCurrentSelection) {
    lineBlockEl.classList.add("selected")
  }
  if (hasFormForBlock && !inCurrentSelection) {
    lineBlockEl.classList.add("form-selected")
  }
  // Match crit/Pierre: one gutter utility at the bottom of the selected range.
  if (inCurrentSelection && ctx.dragState &&
      (ctx.dragState.filePath || null) === (filePath || null) &&
      block.startLine <= ctx.selectionEnd && block.endLine >= ctx.selectionEnd) {
    lineBlockEl.classList.add("drag-endpoint")
  }

  // Gutter
  const gutter = document.createElement("div")
  gutter.className = "line-gutter"
  gutter.dataset.startLine = block.startLine
  gutter.dataset.endLine = block.endLine

  const lineNum = document.createElement("span")
  lineNum.className = "line-num" + (ctx.canComment === false ? " line-no-comment" : "")
  lineNum.textContent = block.startLine === block.endLine ? block.startLine : String(block.startLine)

  const commentGutter = document.createElement("div")
  commentGutter.className = "line-comment-gutter"
  if (ctx.canComment !== false) {
    const lineAdd = document.createElement("span")
    lineAdd.className = "line-add"
    lineAdd.textContent = "+"
    commentGutter.appendChild(lineAdd)
  }

  gutter.appendChild(lineNum)
  gutter.appendChild(commentGutter)
  // mousedown handled by delegated attachGutterMouseHandler on the container

  let contentClasses = "line-content"
  if (block.isEmpty) contentClasses += " empty-line"
  if (block.cssClass) contentClasses += " " + block.cssClass
  if (isTableBlock) {
    const gutterCell = document.createElement("td")
    gutterCell.className = "native-table-gutter"
    gutterCell.appendChild(gutter)
    lineBlockEl.appendChild(gutterCell)

    if (block.cssClass?.includes("table-separator")) {
      lineBlockEl.classList.add("native-table-separator")
      const separatorCell = document.createElement("td")
      separatorCell.colSpan = 100
      lineBlockEl.appendChild(separatorCell)
    } else {
      let html = processTaskLists(block.nativeRowHtml || block.html)
      html = rewriteImageSrcs(html, filePath, ctx.reviewToken)
      const scratch = document.createElement("table")
      scratch.innerHTML = "<tbody>" + html + "</tbody>"
      const renderedRow = scratch.querySelector("tr")
      if (renderedRow) {
        while (renderedRow.firstChild) {
          const cell = renderedRow.firstChild
          if (cell.nodeType === 1) {
            cell.className = contentClasses + (cell.className ? " " + cell.className : "")
            applyAutoTextDirection(cell)
          }
          lineBlockEl.appendChild(cell)
        }
      }
    }
  } else {
    const content = document.createElement("div")
    content.className = contentClasses
    let html = processTaskLists(block.html)
    html = rewriteImageSrcs(html, filePath, ctx.reviewToken)
    content.innerHTML = html
    applyAutoTextDirection(content)
    lineBlockEl.appendChild(gutter)
    lineBlockEl.appendChild(content)
  }
  fragment.appendChild(lineBlockEl)

  const appendAnnotation = element => {
    if (!isTableBlock) {
      fragment.appendChild(element)
      return
    }
    fragment.appendChild(wrapNativeTableAnnotation(element, lineBlockEl))
  }

  // Comments after this block
  for (const comment of blockComments) {
    appendAnnotation(createCommentElement(comment, ctx))
  }

  // New comment forms after this block
  const formsHere = ctx.activeForms.filter(f =>
    !f.editingId && f.afterBlockIndex === index &&
    (f.filePath || null) === (filePath || null)
  )
  for (const formObj of formsHere) {
    appendAnnotation(createCommentForm(formObj, ctx))
  }

  return fragment
}

function appendDocumentBlocks(ctx, container, lineBlocks, commentsMap, commentedLineSet, filePath) {
  let activeTableId = null
  let activeTableHead = null
  let activeTableBody = null
  for (let index = 0; index < lineBlocks.length; index++) {
    const block = lineBlocks[index]
    const isTableBlock = !!block.tableId
    if (isTableBlock && block.tableId !== activeTableId) {
      const wrapper = document.createElement("div")
      wrapper.className = "native-table-wrapper"
      const table = document.createElement("table")
      table.className = "native-table"
      activeTableHead = document.createElement("thead")
      activeTableBody = document.createElement("tbody")
      table.appendChild(activeTableHead)
      table.appendChild(activeTableBody)
      wrapper.appendChild(table)
      container.appendChild(wrapper)
      activeTableId = block.tableId
    } else if (!isTableBlock) {
      activeTableId = null
      activeTableHead = null
      activeTableBody = null
    }
    const parent = isTableBlock
      ? (block.tableSection === "thead" ? activeTableHead : activeTableBody)
      : container
    parent.appendChild(renderBlock(ctx, block, index, commentsMap, commentedLineSet, filePath))
  }
}

function renderDocument(ctx) {
  saveOpenFormContent(ctx)
  const container = ctx.el
  container.innerHTML = ""

  // Round diff mode for single-file reviews
  if (ctx.showRoundDiff && ctx.singleFilePath && !isCodeFile(ctx.singleFilePath)) {
    const prevContent = ctx.prevRoundSnapshots[ctx.singleFilePath]
    if (prevContent != null) {
      const file = {
        path: ctx.singleFilePath,
        content: ctx.rawContent,
        fileType: 'markdown',
        lineBlocks: ctx.lineBlocks,
        comments: ctx.comments,
      }
      const isSplit = ctx.diffMode === 'split'
      container.classList.toggle('round-diff-split', isSplit)
      const diffEl = isSplit
        ? renderRenderedDiffSplit(ctx, ctx.md, file, prevContent)
        : renderRenderedDiffUnified(ctx, ctx.md, file, prevContent)
      container.appendChild(diffEl)
      attachGutterMouseHandler(container, ctx)
      attachGutterTouchHandler(container, ctx)
      replaceBrokenImages(container)
      updateCommentCount(ctx)
      return
    }
  }
  container.classList.remove('round-diff-split')

  // Single code file: Pierre File, no line blocks. A file a renderer claims
  // gets the Diagram / Source toggle above it (there is no file header).
  if (isCodeFile(ctx.singleFilePath)) {
    const outdated = ctx.comments.filter(c => isOutdatedLineComment(c, lineCount(ctx.rawContent)) && !(c.resolved && isHideResolved(ctx)))
    if (outdated.length > 0) container.appendChild(buildOutdatedComments(ctx, outdated))
    if (fileRendererFor(ctx.singleFilePath)) {
      const bar = document.createElement('div')
      bar.className = 'crit-file-view-bar'
      bar.appendChild(renderFileViewToggle(ctx, ctx.singleFilePath))
      container.appendChild(bar)
    }
    if (showsRenderedFile(ctx, ctx.singleFilePath)) {
      appendDocumentBlocks(ctx, container, renderedFileBlocks(ctx.singleFilePath, ctx.rawContent),
        buildCommentsMap(ctx.comments), buildCommentedLineSet(ctx.comments, ctx), ctx.singleFilePath)
      attachGutterMouseHandler(container, ctx)
      attachGutterTouchHandler(container, ctx)
      highlightQuotesInSection(container, { path: ctx.singleFilePath, comments: ctx.comments }, ctx.activeForms)
      updateCommentCount(ctx)
      return
    }
    const body = document.createElement('div')
    body.className = 'file-body crit-code-body'
    container.appendChild(body)
    renderCodeBody(ctx, ctx.singleFilePath, ctx.rawContent, body)
    updateCommentCount(ctx)
    return
  }

  const commentsMap = buildCommentsMap(ctx.comments)
  const commentedLineSet = buildCommentedLineSet(ctx.comments, ctx)

  appendDocumentBlocks(
    ctx,
    container,
    ctx.lineBlocks,
    commentsMap,
    commentedLineSet,
    ctx.singleFilePath || null,
  )

  // Attach delegated mouse + touch handlers for comment initiation
  attachGutterMouseHandler(container, ctx)
  attachGutterTouchHandler(container, ctx)

  replaceBrokenImages(container)
  highlightQuotesInSection(container, { path: ctx.singleFilePath, comments: ctx.comments }, ctx.activeForms)
  updateCommentCount(ctx)
}

function replaceBrokenImages(container) {
  container.querySelectorAll("img").forEach(img => {
    const replace = () => {
      const span = document.createElement("span")
      span.className = "img-placeholder"
      span.textContent = img.alt ? `[image: ${img.alt}]` : "[image]"
      img.replaceWith(span)
    }
    if (!img.complete || img.naturalWidth === 0) {
      img.addEventListener("error", replace, { once: true })
    }
  })
}

function updateCommentCount(ctx) {
  const el = document.getElementById('comment-count')
  if (!el) return
  const numEl = document.getElementById('commentCountNumber')
  const unresolvedCount = ctx.comments.filter(c => !c.resolved).length
  const resolvedCount = ctx.comments.filter(c => c.resolved).length
  const total = unresolvedCount + resolvedCount
  if (total === 0) {
    el.title = 'Toggle comments panel'
    el.classList.remove('comment-count-resolved')
    if (numEl) numEl.textContent = ''
  } else if (unresolvedCount > 0) {
    el.classList.remove('comment-count-resolved')
    el.title = unresolvedCount + ' unresolved comment' + (unresolvedCount === 1 ? '' : 's') + ' — toggle panel'
    if (numEl) numEl.textContent = unresolvedCount
  } else {
    el.classList.add('comment-count-resolved')
    el.title = resolvedCount + ' resolved comment' + (resolvedCount === 1 ? '' : 's') + ' — toggle panel'
    if (numEl) numEl.textContent = '\u2713'
  }
  const navGroup = document.getElementById('comment-nav-group')
  if (navGroup) navGroup.classList.toggle('has-comments', total > 0)
}

// ---- Gutter drag selection --------------------------------------------------

function handleGutterMouseDown(e, ctx, gutter, blockEl) {
  e.preventDefault()
  const startLine = parseInt(gutter.dataset.startLine || blockEl.dataset.startLine)
  const endLine = parseInt(gutter.dataset.endLine || blockEl.dataset.endLine)
  const blockIndex = parseInt(blockEl.dataset.blockIndex)
  const filePath = blockEl.dataset.filePath || null

  // Shift+click: extend selection from previous anchor
  if (e.shiftKey && ctx.selectionStart !== null) {
    const lineBlocks = filePath ? (ctx.files.find(f => f.path === filePath)?.lineBlocks || ctx.lineBlocks) : ctx.lineBlocks
    const rangeStart = Math.min(ctx.selectionStart, startLine)
    const rangeEnd = Math.max(ctx.selectionEnd, endLine)
    let lastBlockIndex = 0
    for (let i = 0; i < lineBlocks.length; i++) {
      if (lineBlocks[i].startLine >= rangeStart && lineBlocks[i].endLine <= rangeEnd) {
        lastBlockIndex = i
      }
    }
    openForm(ctx, { afterBlockIndex: lastBlockIndex, startLine: rangeStart, endLine: rangeEnd, editingId: null, filePath: filePath })
    return
  }

  beginGutterDrag(ctx, startLine, endLine, blockIndex, filePath)
}

function beginGutterDrag(ctx, startLine, endLine, blockIndex, filePath) {
  ctx.dragState = {
    anchorStartLine: startLine,
    anchorEndLine: endLine,
    anchorBlockIndex: blockIndex,
    currentStartLine: startLine,
    currentEndLine: endLine,
    currentBlockIndex: blockIndex,
    filePath: filePath,
  }

  ctx.selectionStart = startLine
  ctx.selectionEnd = endLine
  render(ctx)

  document.body.classList.add("dragging")

  const onMove = (e) => handleDragMove(e, ctx)
  const onUp = (_e) => handleDragEnd(_e, ctx, onMove, onUp)
  document.addEventListener("mousemove", onMove)
  document.addEventListener("mouseup", onUp)
  document.addEventListener("pointermove", onMove)
  document.addEventListener("pointerup", onUp)
}

function handleDragMove(e, ctx) {
  if (!ctx.dragState) return
  const el = document.elementFromPoint(e.clientX, e.clientY)
  if (!el) return
  const lineBlock = el.closest(".line-block")
  if (!lineBlock) return

  // Reject cross-file drag selections
  const blockFilePath = lineBlock.dataset.filePath || null
  if (blockFilePath !== (ctx.dragState.filePath || null)) return

  ctx.dragState.currentStartLine = parseInt(lineBlock.dataset.startLine)
  ctx.dragState.currentEndLine = parseInt(lineBlock.dataset.endLine)
  ctx.dragState.currentBlockIndex = parseInt(lineBlock.dataset.blockIndex)

  ctx.selectionStart = Math.min(ctx.dragState.anchorStartLine, ctx.dragState.currentStartLine)
  ctx.selectionEnd = Math.max(ctx.dragState.anchorEndLine, ctx.dragState.currentEndLine)
  render(ctx)
}

function handleDragEnd(_e, ctx, onMove, onUp) {
  document.removeEventListener("mousemove", onMove)
  document.removeEventListener("mouseup", onUp)
  document.removeEventListener("pointermove", onMove)
  document.removeEventListener("pointerup", onUp)
  document.body.classList.remove("dragging")

  if (!ctx.dragState) return

  const rangeStart = Math.min(ctx.dragState.anchorStartLine, ctx.dragState.currentStartLine)
  const rangeEnd = Math.max(ctx.dragState.anchorEndLine, ctx.dragState.currentEndLine)
  const filePath = ctx.dragState.filePath || null

  const lineBlocks = filePath ? (ctx.files.find(f => f.path === filePath)?.lineBlocks || ctx.lineBlocks) : ctx.lineBlocks
  let lastBlockIndex = 0
  for (let i = 0; i < lineBlocks.length; i++) {
    if (lineBlocks[i].startLine >= rangeStart && lineBlocks[i].endLine <= rangeEnd) {
      lastBlockIndex = i
    }
  }

  ctx.dragState = null
  openForm(ctx, { afterBlockIndex: lastBlockIndex, startLine: rangeStart, endLine: rangeEnd, editingId: null, filePath: filePath })
}

// ---- Mouse comment handler --------------------------------------------------

// Single delegated mousedown on the diff container instead of one listener per
// rendered block. Per-block listeners are O(n) and freeze the main thread for
// seconds on large diffs (thousands of blocks). Resolve the target gutter via
// closest() and reconstruct the same metadata the per-block handler read.
function attachGutterMouseHandler(container, ctx) {
  if (ctx.canComment === false) return
  // render(ctx) re-runs on every drag move; the single-file container is
  // persistent, so guard against stacking duplicate delegated listeners.
  if (container._gutterMouseBound) return
  container._gutterMouseBound = true
  container.addEventListener('mousedown', function(e) {
    const lineBlock = e.target.closest('.line-block')
    if (!lineBlock || !container.contains(lineBlock)) return
    if (!lineBlock.dataset.blockIndex) return
    // renderBlock made the whole .line-gutter the mousedown target (it carries
    // data-start-line and wraps the comment gutter). renderRoundDiffBlock made
    // only the .line-comment-gutter the target. Preserve each hit-area exactly.
    const lineGutter = e.target.closest('.line-gutter')
    const commentGutter = e.target.closest('.line-comment-gutter')
    let gutter = null
    if (lineGutter && lineGutter.dataset.startLine) {
      // renderBlock case: .line-gutter is the commentable hit-area.
      gutter = lineGutter
    } else if (
      commentGutter &&
      !commentGutter.classList.contains('diff-no-comment') &&
      commentGutter.dataset.startLine
    ) {
      // renderRoundDiffBlock case: only the comment gutter is commentable.
      gutter = commentGutter
    }
    if (!gutter) return
    handleGutterMouseDown(e, ctx, gutter, lineBlock)
  })
}

// ---- Touch comment handler --------------------------------------------------

function attachGutterTouchHandler(container, ctx) {
  // render(ctx) re-runs on every drag move; the single-file container is
  // persistent, so guard against stacking duplicate delegated listeners.
  if (container._gutterTouchBound) return
  container._gutterTouchBound = true
  container.addEventListener('pointerdown', function(e) {
    if (e.pointerType !== 'touch') return
    const num = e.target.closest('.line-num')
    if (!num) return
    const lineBlock = num.closest('.line-block')
    if (!lineBlock) return
    // Only trigger on commentable gutters
    const gutter = lineBlock.querySelector('.line-comment-gutter:not(.diff-no-comment)')
    if (!gutter) return
    e.preventDefault()
    e.stopPropagation()
    const startLine = parseInt(gutter.dataset.startLine || lineBlock.dataset.startLine)
    const endLine = parseInt(gutter.dataset.endLine || lineBlock.dataset.endLine)
    const blockIndex = parseInt(lineBlock.dataset.blockIndex)
    const filePath = lineBlock.dataset.filePath || null
    beginGutterDrag(ctx, startLine, endLine, blockIndex, filePath)
  })
}

// ---- Comment elements -------------------------------------------------------

// A comment whose lines no longer match the file shows the text that was
// there when it was written. Same disclosure as crit.
function attachDriftedContext(wrapper, headerLeft, comment) {
  if (!comment.drifted || !comment.anchor) return null
  wrapper.classList.add('outdated-comment')

  const badge = document.createElement('span')
  badge.className = 'outdated-badge'
  badge.textContent = 'Drifted'
  headerLeft.appendChild(badge)

  const driftedCtx = document.createElement('div')
  driftedCtx.className = 'drifted-context'

  const toggle = document.createElement('button')
  toggle.className = 'drifted-toggle'
  toggle.type = 'button'

  const chevron = document.createElement('span')
  chevron.className = 'drifted-chevron'
  chevron.innerHTML = '<svg viewBox="0 0 10 10" width="10" height="10" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><polyline points="3.5,1.5 7,5 3.5,8.5"/></svg>'

  const toggleLabel = document.createElement('span')
  toggleLabel.className = 'drifted-toggle-label'
  toggleLabel.textContent = 'Referenced content at time of review'

  const anchorLines = comment.anchor.split('\n')
  const toggleMeta = document.createElement('span')
  toggleMeta.className = 'drifted-toggle-meta'
  toggleMeta.textContent = anchorLines.length === 1 ? '1 line' : anchorLines.length + ' lines'

  toggle.appendChild(chevron)
  toggle.appendChild(toggleLabel)
  toggle.appendChild(toggleMeta)

  const panelId = 'drifted-panel-' + comment.id
  const dwrap = document.createElement('div')
  dwrap.className = 'drifted-panel-wrapper'
  const inner = document.createElement('div')
  inner.className = 'drifted-panel-inner'
  const panel = document.createElement('div')
  panel.className = 'drifted-panel'
  panel.id = panelId

  const pre = document.createElement('pre')
  pre.className = 'drifted-anchor-text'
  const startLine = comment.start_line || 1
  anchorLines.forEach(function (line, i) {
    const lineEl = document.createElement('span')
    lineEl.className = 'drifted-line'
    const numEl = document.createElement('span')
    numEl.className = 'drifted-line-number'
    numEl.textContent = String(startLine + i)
    const contentEl = document.createElement('span')
    contentEl.className = 'drifted-line-content'
    contentEl.textContent = line
    lineEl.appendChild(numEl)
    lineEl.appendChild(contentEl)
    pre.appendChild(lineEl)
  })

  panel.appendChild(pre)
  inner.appendChild(panel)
  dwrap.appendChild(inner)

  toggle.setAttribute('aria-expanded', 'false')
  toggle.setAttribute('aria-controls', panelId)
  toggle.addEventListener('click', function () {
    const isExpanded = driftedCtx.classList.contains('expanded')
    driftedCtx.classList.toggle('expanded', !isExpanded)
    toggle.setAttribute('aria-expanded', String(!isExpanded))
  })

  driftedCtx.appendChild(toggle)
  driftedCtx.appendChild(dwrap)
  return driftedCtx
}

function commentMarkdownEnv(comment, ctx) {
  const env = {}
  if (!ctx) return env
  let fileContent = ctx.rawContent
  if (ctx.multiFile && comment.file_path) {
    const file = ctx.files && ctx.files.find(f => f.path === comment.file_path)
    if (file) fileContent = file.content
  }
  const originalLines = suggestionOriginalLines(comment, fileContent)
  if (originalLines) env.originalLines = originalLines
  return env
}

function createCommentElement(comment, ctx) {
  // Dispatch resolved comments to their own renderer
  if (comment.resolved) {
    return createResolvedElement(comment, ctx)
  }

  const editForm = findFormForEdit(ctx, comment.id)
  if (editForm) {
    return createInlineEditor(comment, editForm, ctx)
  }

  const isOwn = isOwnComment(comment, ctx)
  const canResolve = isOwn || isReviewOwner(ctx)

  const wrapper = document.createElement("div")
  wrapper.className = "comment-block"

  const card = document.createElement("div")
  card.className = "comment-card"
  card.dataset.commentId = comment.id

  // Apply saved collapse state (unresolved defaults to expanded)
  if (commentCollapseOverrides[comment.id] === true) card.classList.add('collapsed')

  const header = document.createElement("div")
  header.className = "comment-header"

  const lineRef = document.createElement("span")
  lineRef.className = "comment-line-ref"
  lineRef.textContent = comment.start_line === comment.end_line
    ? `Line ${comment.start_line}`
    : `Lines ${comment.start_line}–${comment.end_line}`
  linkLineRefToQuote(lineRef, comment)

  const time = document.createElement("span")
  time.className = "comment-time"
  time.textContent = formatTime(comment.created_at)

  const collapseBtn = document.createElement('button')
  collapseBtn.className = 'comment-collapse-btn'
  collapseBtn.title = card.classList.contains('collapsed') ? 'Expand comment' : 'Collapse comment'
  collapseBtn.innerHTML = '<svg viewBox="0 0 16 16" fill="currentColor" width="16" height="16"><path d="M12.78 5.22a.75.75 0 0 1 0 1.06l-4.25 4.25a.75.75 0 0 1-1.06 0L3.22 6.28a.75.75 0 0 1 1.06-1.06L8 8.94l3.72-3.72a.75.75 0 0 1 1.06 0Z"/></svg>'
  collapseBtn.addEventListener('click', function(e) {
    e.stopPropagation()
    card.classList.toggle('collapsed')
    commentCollapseOverrides[comment.id] = card.classList.contains('collapsed')
    collapseBtn.title = card.classList.contains('collapsed') ? 'Expand comment' : 'Collapse comment'
  })

  const headerLeft = document.createElement("div")
  headerLeft.className = "comment-header-left"
  headerLeft.appendChild(collapseBtn)

  if (comment.author_display_name) {
    const authorBadge = document.createElement('span')
    authorBadge.className = 'comment-author-badge author-color-' + authorColorIndex(comment.author_display_name)
    authorBadge.textContent = authorHandle(comment)
    headerLeft.appendChild(withBotLabel(authorBadge, comment))
  } else {
    const author = document.createElement("span")
    author.className = "comment-author" + (isOwn ? " comment-author-you" : "")
    author.innerHTML =
      `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor" class="comment-author-icon"><path fill-rule="evenodd" d="M18.685 19.097A9.723 9.723 0 0 0 21.75 12c0-5.385-4.365-9.75-9.75-9.75S2.25 6.615 2.25 12a9.723 9.723 0 0 0 3.065 7.097A9.716 9.716 0 0 0 12 21.75a9.716 9.716 0 0 0 6.685-2.653Zm-12.54-1.285A7.486 7.486 0 0 1 12 15a7.486 7.486 0 0 1 5.855 2.812A8.224 8.224 0 0 1 12 20.25a8.224 8.224 0 0 1-5.855-2.438ZM15.75 9a3.75 3.75 0 1 1-7.5 0 3.75 3.75 0 0 1 7.5 0Z" clip-rule="evenodd"/></svg>` +
      (isOwn ? (ctx.displayName || "You") : (comment.author_identity || "?").slice(0, 20))
    headerLeft.appendChild(author)
  }
  appendPendingBadge(headerLeft, comment)

  if (comment.review_round >= 1) {
    const roundBadge = document.createElement("span")
    const rc = comment.review_round === ctx.reviewRound ? " round-current" : comment.review_round === ctx.reviewRound - 1 ? " round-latest" : ""
    roundBadge.className = "comment-round-badge" + rc
    roundBadge.textContent = "R" + comment.review_round
    headerLeft.appendChild(roundBadge)
  }
  headerLeft.appendChild(lineRef)
  headerLeft.appendChild(time)

  const driftedContext = attachDriftedContext(wrapper, headerLeft, comment)

  header.appendChild(headerLeft)

  const actions = document.createElement("div")
  actions.className = "comment-actions"
  actions.appendChild(createCommentLinkButton(comment))

  if (canResolve) {
    const resolveBtn = document.createElement('button')
    resolveBtn.className = 'resolve-btn'
    resolveBtn.title = 'Resolve'
    resolveBtn.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="20 6 9 17 4 12"/></svg><span>Resolve</span>'
    resolveBtn.addEventListener('click', function() {
      if (resolveBtn.disabled) return;
      resolveBtn.disabled = true;
      pushCommentMutation(ctx, "resolve_comment", { id: comment.id, resolved: true }, {
        onError: () => { resolveBtn.disabled = false },
      })
    })
    actions.appendChild(resolveBtn)
  }

  if (isOwn) {
    const editBtn = document.createElement("button")
    editBtn.title = "Edit"
    editBtn.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M17 3a2.85 2.83 0 1 1 4 4L7.5 20.5 2 22l1.5-5.5Z"/><path d="m15 5 4 4"/></svg>'
    editBtn.addEventListener("click", () => {
      const editFormObj = { afterBlockIndex: null, startLine: comment.start_line, endLine: comment.end_line, editingId: comment.id, filePath: comment.file_path || null }
      addForm(ctx, editFormObj)
      render(ctx)
    })
    actions.appendChild(editBtn)
  }

  if (canDeleteComment(comment, ctx)) {
    const deleteBtn = document.createElement("button")
    deleteBtn.className = "delete-btn"
    deleteBtn.title = "Delete"
    deleteBtn.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 6h18"/><path d="M19 6v14c0 1-1 2-2 2H7c-1 0-2-1-2-2V6"/><path d="M8 6V4c0-1 1-2 2-2h4c1 0 2 1 2 2v2"/></svg>'
    deleteBtn.addEventListener("click", () => {
      if (deleteBtn.disabled) return
      deleteBtn.disabled = true
      pushCommentMutation(ctx, "delete_comment", { id: comment.id }, {
        onError: () => { deleteBtn.disabled = false },
      })
    })
    actions.appendChild(deleteBtn)
  }

  header.appendChild(actions)

  const body = document.createElement("div")
  body.className = "comment-body"
  renderMarkdown(body, comment.body, commentMarkdownEnv(comment, ctx))

  card.appendChild(header)
  if (driftedContext) card.appendChild(driftedContext)
  card.appendChild(body)

  // Render replies (threading)
  if (comment.replies && comment.replies.length > 0) {
    card.appendChild(renderReplyList(comment, ctx))
  }

  // Inline reply input (GitHub-style: compact, expands on focus).
  // A reply is a new comment, so respect comment policy.
  if (ctx.canComment !== false) {
    card.appendChild(createReplyInput(comment.id, ctx))
  }

  wrapper.appendChild(card)
  return wrapper
}

function createCommentForm(formObj, ctx) {
  const wrapper = document.createElement("div")
  wrapper.className = "comment-form-wrapper"

  const form = document.createElement("div")
  form.className = "comment-form"
  form.dataset.formKey = formObj.formKey

  const header = document.createElement("div")
  header.className = "comment-form-header"
  const lineRef = formObj.startLine === formObj.endLine
    ? `Line ${formObj.startLine}`
    : `Lines ${formObj.startLine}–${formObj.endLine}`
  header.textContent = `Comment on ${lineRef}`

  const textarea = document.createElement("textarea")
  textarea.placeholder = "Leave a review comment… (Ctrl+Enter to submit, Escape to cancel)"
  textarea.dir = 'auto'
  textarea.dataset.formKey = formObj.formKey

  const templateBar = commentTemplates.buildTemplateBar({
    onInsert: (text) => {
      const start = textarea.selectionStart
      textarea.value = textarea.value.substring(0, start) + text + textarea.value.substring(textarea.selectionEnd)
      textarea.selectionStart = textarea.selectionEnd = start + text.length
      textarea.focus()
      textarea.dispatchEvent(new Event('input'))
    },
    // A chip's pencil and "+ Template" open Settings > Comment templates.
    onEdit: (item) => ctx._settings.open('templates', { expand: item.index }),
  })

  // Restore draft
  const savedDraft = loadDraft(ctx.reviewToken, formObj, roundForPayload(formObj, ctx.reviewRound))
  if (savedDraft) {
    textarea.value = savedDraft
  } else if (formObj.draftBody) {
    textarea.value = formObj.draftBody
  }

  // Autosave draft
  textarea.addEventListener('input', () => {
    scheduleDraftSave(ctx.reviewToken, textarea.value, formObj)
  })

  textarea.addEventListener("keydown", (e) => {
    if (e.key === "Enter" && (e.ctrlKey || e.metaKey)) {
      e.preventDefault()
      e.stopPropagation()
      submitNewComment(textarea.value, formObj, ctx, primaryMode(ctx.canRespond))
    } else if (e.key === "Escape") {
      e.preventDefault()
      e.stopPropagation()
      if (confirmDiscardIfDirty(formObj)) cancelComment(formObj, ctx)
    }
  })

  const actions = document.createElement("div")
  actions.className = "comment-form-actions"

  const leftGroup = document.createElement('div')
  leftGroup.className = 'comment-form-actions-left'
  leftGroup.style.marginRight = 'auto'

  const suggestBtn = document.createElement("button")
  suggestBtn.className = "btn btn-sm"
  suggestBtn.textContent = "\u00B1 Suggest"
  suggestBtn.title = "Insert the selected lines as a suggestion"
  suggestBtn.addEventListener("click", () => insertSuggestion(textarea, formObj, ctx))
  leftGroup.appendChild(suggestBtn)

  const saveTemplateBtn = document.createElement('button')
  saveTemplateBtn.className = 'btn btn-sm'
  saveTemplateBtn.textContent = '+ Template'
  saveTemplateBtn.addEventListener('click', (e) => {
    e.preventDefault()
    ctx._settings.open('templates', { expand: 'new', text: textarea.value.trim() })
  })
  leftGroup.appendChild(saveTemplateBtn)

  const cancelBtn = document.createElement("button")
  cancelBtn.className = "btn btn-sm"
  cancelBtn.textContent = "Cancel"
  cancelBtn.addEventListener("click", () => cancelComment(formObj, ctx))

  actions.appendChild(leftGroup)
  actions.appendChild(cancelBtn)
  actions.append(...newCommentButtons(textarea, formObj, ctx))
  form.appendChild(header)
  form.appendChild(templateBar)
  form.appendChild(textarea)
  form.appendChild(actions)
  wrapper.appendChild(form)
  return wrapper
}

function createInlineEditor(comment, formObj, ctx) {
  const wrapper = document.createElement("div")
  wrapper.className = "comment-form-wrapper"

  const form = document.createElement("div")
  form.className = "comment-form"
  form.dataset.formKey = formObj.formKey

  const header = document.createElement("div")
  header.className = "comment-form-header"
  const lineRef = comment.start_line === comment.end_line
    ? `Line ${comment.start_line}`
    : `Lines ${comment.start_line}–${comment.end_line}`
  header.textContent = `Editing comment on ${lineRef}`

  const textarea = document.createElement("textarea")
  textarea.placeholder = "Leave a review comment… (Ctrl+Enter to submit, Escape to cancel)"
  textarea.dir = 'auto'
  textarea.value = formObj.draftBody ?? comment.body
  textarea.dataset.formKey = formObj.formKey
  textarea.addEventListener('input', () => { formObj.draftBody = textarea.value })

  textarea.addEventListener("keydown", (e) => {
    if (e.key === "Enter" && (e.ctrlKey || e.metaKey)) {
      e.preventDefault()
      e.stopPropagation()
      submitEditComment(comment.id, textarea.value, formObj, ctx)
    } else if (e.key === "Escape") {
      e.preventDefault()
      e.stopPropagation()
      if (confirmDiscardIfDirty(formObj)) cancelComment(formObj, ctx)
    }
  })

  const actions = document.createElement("div")
  actions.className = "comment-form-actions"

  const suggestBtn = document.createElement("button")
  suggestBtn.className = "btn btn-sm"
  suggestBtn.textContent = "\u00B1 Suggest"
  suggestBtn.title = "Insert the selected lines as a suggestion"
  suggestBtn.style.marginRight = "auto"
  suggestBtn.addEventListener("click", () => insertSuggestion(textarea, formObj, ctx))

  const cancelBtn = document.createElement("button")
  cancelBtn.className = "btn btn-sm"
  cancelBtn.textContent = "Cancel"
  cancelBtn.addEventListener("click", () => cancelComment(formObj, ctx))

  const submitBtn = document.createElement("button")
  submitBtn.className = "btn btn-sm btn-primary"
  submitBtn.textContent = "Update"
  submitBtn.addEventListener("click", () => submitEditComment(comment.id, textarea.value, formObj, ctx))

  actions.appendChild(suggestBtn)
  actions.appendChild(cancelBtn)
  actions.appendChild(submitBtn)
  form.appendChild(header)
  form.appendChild(textarea)
  form.appendChild(actions)

  // Keep replies visible below the edit form, inside the form's card
  if (comment.replies && comment.replies.length > 0) {
    form.appendChild(renderReplyList(comment, ctx))
  }

  wrapper.appendChild(form)

  requestAnimationFrame(() => textarea.focus())
  return wrapper
}

// The add_comment payload for `body` on what `formObj` points at.
// `review_round` is the round this page rendered: the server rejects a line
// comment when the author has shared a newer round since.
// `mode` ("pending" | "single") is sent only to readers who can respond.
function newCommentPayload(body, formObj, ctx, mode) {
  const payload = {
    body: body.trim(),
    file_path: formObj.filePath || null,
    scope: formObj.scope || 'line',
    review_round: roundForPayload(formObj, ctx.reviewRound),
  }
  if (formObj.scope !== 'file' && formObj.scope !== 'review') {
    payload.start_line = formObj.startLine
    payload.end_line = formObj.endLine
  }
  if (formObj.quote) payload.quote = formObj.quote
  if (formObj.quoteOffset != null) payload.quote_offset = formObj.quoteOffset
  if (mode && ctx.canRespond) payload.mode = mode
  return payload
}

// The submit buttons of a new-comment form: "Comment" for anonymous readers,
// "Add single comment" + "Start a response" / "Add to response" otherwise.
function newCommentButtons(textarea, formObj, ctx) {
  return buildSubmitButtons({
    canRespond: ctx.canRespond,
    hasPending: hasPendingComments(ctx.comments),
    submit: (mode) => submitNewComment(textarea.value, formObj, ctx, mode),
  })
}

function submitNewComment(body, formObj, ctx, mode) {
  if (!body.trim() || formObj.submitting) return
  rememberKeyboardFocusFromForm(ctx, formObj)
  setFormSubmitting(ctx, formObj, true)
  pushCommentMutation(ctx, "add_comment", newCommentPayload(body, formObj, ctx, mode), {
    onSuccess: () => {
      clearDraft(ctx.reviewToken, formObj)
      removeForm(ctx, formObj.formKey)
      if (ctx.activeForms.length === 0) {
        ctx.selectionStart = null
        ctx.selectionEnd = null
      }
      render(ctx)
    },
    onError: () => setFormSubmitting(ctx, formObj, false),
  })
}

function submitEditComment(id, body, formObj, ctx) {
  if (!body.trim() || formObj.submitting) return
  rememberKeyboardFocusFromForm(ctx, formObj)
  setFormSubmitting(ctx, formObj, true)
  pushCommentMutation(ctx, "edit_comment", { id, body: body.trim() }, {
    onSuccess: () => {
      removeForm(ctx, formObj.formKey)
      render(ctx)
    },
    onError: () => setFormSubmitting(ctx, formObj, false),
  })
}

// Returns true if the user confirms discarding (or the draft is empty).
// Returns false if the user cancels the confirm — caller should keep the form open.
function confirmDiscardIfDirty(formObj) {
  const ta = document.querySelector('textarea[data-form-key="' + formObj.formKey + '"]')
  if (!ta) return true
  if (!ta.value.trim()) return true
  return window.confirm("Discard comment?")
}

function cancelComment(formObj, ctx) {
  rememberKeyboardFocusFromForm(ctx, formObj)
  removeForm(ctx, formObj.formKey)
  if (ctx.activeForms.length === 0) {
    ctx.selectionStart = null
    ctx.selectionEnd = null
  }
  render(ctx)
}

// ===== Sidebar Resize =====
// File-tree and comments-panel widths are user-resizable via drag handles.
// Persisted in localStorage (crit-web is served from a stable origin, unlike
// the local CLI which uses a random port). Only a minimum is enforced —
// no upper bound; ultrawide users may legitimately want very wide sidebars.
const SIDEBAR_RESIZE = [
  { handleId: 'fileTreeResizer',     targetId: 'fileTreePanel',  storageKey: 'crit-file-tree-width',     min: 180, edge: 'right', step: 16, cssVar: '--file-tree-width' },
  { handleId: 'commentsPanelResizer', targetId: 'commentsPanel', storageKey: 'crit-comments-panel-width', min: 300, edge: 'left',  step: 16, cssVar: '--comments-panel-width' },
]

function syncSidebarSlideWidth(target, cssVar) {
  if (!target || !cssVar) return
  const w = target.getBoundingClientRect().width
  if (w > 0) document.body.style.setProperty(cssVar, w + 'px')
}

function initSidebarWidths() {
  SIDEBAR_RESIZE.forEach(function(cfg) {
    const target = document.getElementById(cfg.targetId)
    if (!target) return
    const raw = localStorage.getItem(cfg.storageKey)
    const saved = raw == null ? NaN : parseInt(raw, 10)
    if (Number.isFinite(saved) && saved >= cfg.min) {
      target.style.width = saved + 'px'
    }
    // Closed-panel slide uses margin ± var(--*-width). Keep the var in lockstep
    // with the applied width so a non-default saved size doesn't leave a flex gap
    // (or over-pull) before the first toggle measures.
    syncSidebarSlideWidth(target, cfg.cssVar)
    const handle = document.getElementById(cfg.handleId)
    if (handle && !handle.dataset.resizeWired) {
      attachSidebarResizeHandle(handle, target, cfg)
      handle.dataset.resizeWired = '1'
    }
  })
}

function insertSuggestion(textarea, formObj, ctx) {
  let lines
  if (formObj.quote) {
    lines = formObj.quote.split('\n')
  } else {
    let rawContent = ctx.rawContent
    if (formObj.filePath && ctx.multiFile) {
      const file = ctx.files.find(f => f.path === formObj.filePath)
      if (file) rawContent = file.content
    }
    lines = rawContent.split("\n").slice(formObj.startLine - 1, formObj.endLine)
  }
  const suggestion = "```suggestion\n" + lines.join("\n") + "\n```"
  const start = textarea.selectionStart
  const end = textarea.selectionEnd
  textarea.value = textarea.value.substring(0, start) + suggestion + textarea.value.substring(end)
  const cursorPos = start + "```suggestion\n".length
  textarea.selectionStart = cursorPos
  textarea.selectionEnd = cursorPos + lines.join("\n").length
  textarea.focus()
}

// ---- Threading: replies & resolved ------------------------------------------

// ---- Comment card / replies / composer --------------------------------------
// These delegate to the shared comments-panel module so files mode and preview
// render comments identically. commentCardAdapter maps ctx + filePath onto the
// shared module's mode-agnostic contract; every existing call site keeps its
// (comment, ctx) / (commentId, ctx) / (ctx, comment, filePath) signature.

function commentCardAdapter(ctx, filePath) {
  return {
    isOwn: (c) => isOwnComment(c, ctx),
    canResolve: (c) => isOwnComment(c, ctx) || isReviewOwner(ctx),
    canDelete: (c) => canDeleteComment(c, ctx),
    displayName: ctx.displayName,
    collapseOverrides: commentCollapseOverrides,
    activeReplyForms: ctx.activeReplyForms,
    onResolve: (c, resolved) => pushCommentMutation(ctx, 'resolve_comment', { id: c.id, resolved }),
    onDelete: (c) => pushCommentMutation(ctx, 'delete_comment', { id: c.id }),
    onAddReply: (commentId, body) => pushCommentMutation(ctx, 'add_reply', { comment_id: commentId, body }),
    onDeleteReply: (id) => pushCommentMutation(ctx, 'delete_reply', { id }),
    onEditReply: (commentId, reply) => editReply(commentId, reply, ctx),
    beforeReplyExpand: () => { closeEmptyReviewForm(ctx); closeEmptyForms(ctx, null) },
    scheduleTimeout: (fn, ms) => trackedSetTimeout(ctx, fn, ms),
    // Files-mode panel cards: resolve/delete live only on review-scope comments
    // (file/line comments resolve at their inline location); replies read-only.
    showActions: (c) => c.scope === 'review' && (isOwnComment(c, ctx) || isReviewOwner(ctx)),
    linkButton: (c) => createCommentLinkButton(c),
    showReplyComposer: () => false,
    headerBadges: (c) => {
      const badges = []
      if (c.review_round >= 1) {
        const rc = c.review_round === ctx.reviewRound ? ' round-current' : c.review_round === ctx.reviewRound - 1 ? ' round-latest' : ''
        const roundBadge = document.createElement('span')
        roundBadge.className = 'comment-round-badge' + rc
        roundBadge.textContent = 'R' + c.review_round
        badges.push(roundBadge)
      }
      if (c.scope !== 'review' && c.scope !== 'file' && c.start_line) {
        const ref = document.createElement('span')
        ref.className = 'comment-line-ref'
        ref.textContent = c.start_line === c.end_line ? 'L' + c.start_line : 'L' + c.start_line + '–' + c.end_line
        badges.push(ref)
      }
      return badges
    },
    markdownEnv: (c) => commentMarkdownEnv(c, ctx),
    onCardClick: (c) => {
      if (c.scope === 'review') {
        scrollToReviewComment(ctx, c.id)
      } else {
        if (filePath) {
          const section = document.getElementById('file-section-' + CSS.escape(filePath))
          if (section && !section.open) section.open = true
        }
        if (c.start_line) scrollToInlineComment(c, ctx)
      }
    },
  }
}

function renderReplyList(comment, ctx) {
  return sharedRenderReplyList(comment, commentCardAdapter(ctx, null))
}

function createReplyInput(commentId, ctx) {
  return sharedCreateReplyInput(commentId, commentCardAdapter(ctx, null))
}

function editReply(commentId, reply, ctx) {
  const replyEl = document.querySelector('[data-reply-id="' + reply.id + '"]')
  if (!replyEl) return
  const bodyEl = replyEl.querySelector('.reply-body')
  if (!bodyEl) return
  const currentText = bodyEl.dataset.rawBody || bodyEl.textContent

  // Hide the "Write a reply..." form while editing
  const card = replyEl.closest('.comment-card')
  const replyForm = card && card.querySelector('.reply-form')
  if (replyForm) replyForm.style.display = 'none'

  const textarea = document.createElement('textarea')
  textarea.className = 'comment-textarea'
  textarea.dir = 'auto'
  textarea.value = currentText
  textarea.rows = 3
  bodyEl.replaceWith(textarea)
  textarea.focus()

  const saveBtn = document.createElement('button')
  saveBtn.className = 'btn btn-sm btn-primary'
  saveBtn.textContent = 'Save'
  const cancelBtn = document.createElement('button')
  cancelBtn.className = 'btn btn-sm'
  cancelBtn.textContent = 'Cancel'

  const btnRow = document.createElement('div')
  btnRow.className = 'reply-edit-actions'
  btnRow.appendChild(saveBtn)
  btnRow.appendChild(cancelBtn)
  replyEl.appendChild(btnRow)

  cancelBtn.addEventListener('click', () => {
    // Cancel button is an explicit, labeled discard — no confirm.
    render(ctx)
  })

  saveBtn.addEventListener('click', () => {
    const newBody = textarea.value.trim()
    if (!newBody || saveBtn.disabled) return
    saveBtn.disabled = true
    pushCommentMutation(ctx, "edit_reply", { id: reply.id, body: newBody }, {
      // reply_updated only patches a rendered .reply-body, and the editor
      // replaced it: close the editor here, as Cancel does.
      onSuccess: () => {
        reply.body = newBody
        render(ctx)
      },
      onError: () => { saveBtn.disabled = false },
    })
  })

  textarea.addEventListener('keydown', function(e) {
    if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) {
      e.preventDefault()
      e.stopPropagation()
      saveBtn.click()
    }
    if (e.key === 'Escape') {
      e.preventDefault()
      e.stopPropagation()
      const changed = textarea.value !== currentText
      if (changed && textarea.value.trim() && !window.confirm("Discard comment?")) return
      render(ctx)
    }
  })
}

function createResolvedElement(comment, ctx) {
  const wrapper = document.createElement('div')
  wrapper.className = 'comment-block'

  const card = document.createElement('div')
  // Apply saved collapse state (resolved defaults to collapsed)
  const isCollapsed = commentCollapseOverrides[comment.id] !== undefined ? commentCollapseOverrides[comment.id] : true
  card.className = 'comment-card resolved-card' + (isCollapsed ? ' collapsed' : '')
  card.dataset.commentId = comment.id

  const header = document.createElement('div')
  header.className = 'comment-header'

  const collapseBtn = document.createElement('button')
  collapseBtn.className = 'comment-collapse-btn'
  collapseBtn.title = isCollapsed ? 'Expand comment' : 'Collapse comment'
  collapseBtn.innerHTML = '<svg viewBox="0 0 16 16" fill="currentColor" width="16" height="16"><path d="M12.78 5.22a.75.75 0 0 1 0 1.06l-4.25 4.25a.75.75 0 0 1-1.06 0L3.22 6.28a.75.75 0 0 1 1.06-1.06L8 8.94l3.72-3.72a.75.75 0 0 1 1.06 0Z"/></svg>'
  collapseBtn.addEventListener('click', function(e) {
    e.stopPropagation()
    card.classList.toggle('collapsed')
    commentCollapseOverrides[comment.id] = card.classList.contains('collapsed')
    collapseBtn.title = card.classList.contains('collapsed') ? 'Expand comment' : 'Collapse comment'
  })

  const lineRef = document.createElement('span')
  lineRef.className = 'comment-line-ref'
  lineRef.textContent = comment.start_line === comment.end_line
    ? 'Line ' + comment.start_line
    : 'Lines ' + comment.start_line + '\u2013' + comment.end_line

  const time = document.createElement('span')
  time.className = 'comment-time'
  time.textContent = formatTime(comment.created_at)

  const headerLeft = document.createElement('div')
  headerLeft.className = 'comment-header-left'
  headerLeft.appendChild(collapseBtn)

  if (comment.author_display_name) {
    const authorBadge = document.createElement('span')
    authorBadge.className = 'comment-author-badge author-color-' + authorColorIndex(comment.author_display_name)
    authorBadge.textContent = authorHandle(comment)
    headerLeft.appendChild(withBotLabel(authorBadge, comment))
  }
  appendPendingBadge(headerLeft, comment)
  if (comment.review_round >= 1) {
    const roundBadge = document.createElement('span')
    const rc = comment.review_round === ctx.reviewRound ? ' round-current' : comment.review_round === ctx.reviewRound - 1 ? ' round-latest' : ''
    roundBadge.className = 'comment-round-badge' + rc
    roundBadge.textContent = 'R' + comment.review_round
    headerLeft.appendChild(roundBadge)
  }
  headerLeft.appendChild(lineRef)
  headerLeft.appendChild(time)

  const driftedContext = attachDriftedContext(wrapper, headerLeft, comment)

  const actions = document.createElement('div')
  actions.className = 'comment-actions'
  actions.appendChild(createCommentLinkButton(comment))

  const isOwn = isOwnComment(comment, ctx)
  const canResolve = isOwn || isReviewOwner(ctx)

  if (canResolve) {
    const unresolveBtn = document.createElement('button')
    unresolveBtn.className = 'resolve-btn resolve-btn--active'
    unresolveBtn.title = 'Unresolve'
    unresolveBtn.setAttribute('aria-label', 'Unresolve thread')
    unresolveBtn.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 12a9 9 0 0 1 9-9 9 9 0 0 1 6.36 2.64M21 12a9 9 0 0 1-9 9 9 9 0 0 1-6.36-2.64"/><polyline points="21 3 21 8 16 8"/><polyline points="3 21 3 16 8 16"/></svg><span>Unresolve</span>'
    unresolveBtn.addEventListener('click', function() {
      if (unresolveBtn.disabled) return;
      unresolveBtn.disabled = true;
      pushCommentMutation(ctx, "resolve_comment", { id: comment.id, resolved: false }, {
        onError: () => { unresolveBtn.disabled = false },
      })
    })
    actions.appendChild(unresolveBtn)
  }

  if (canDeleteComment(comment, ctx)) {
    const deleteBtn = document.createElement('button')
    deleteBtn.className = 'delete-btn'
    deleteBtn.title = 'Delete'
    deleteBtn.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 6h18"/><path d="M19 6v14c0 1-1 2-2 2H7c-1 0-2-1-2-2V6"/><path d="M8 6V4c0-1 1-2 2-2h4c1 0 2 1 2 2v2"/></svg>'
    deleteBtn.addEventListener('click', function() {
      if (deleteBtn.disabled) return
      deleteBtn.disabled = true
      pushCommentMutation(ctx, "delete_comment", { id: comment.id }, {
        onError: () => { deleteBtn.disabled = false },
      })
    })
    actions.appendChild(deleteBtn)
  }

  header.appendChild(headerLeft)
  header.appendChild(actions)

  const body = document.createElement('div')
  body.className = 'comment-body'
  renderMarkdown(body, comment.body, commentMarkdownEnv(comment, ctx))

  card.appendChild(header)
  if (driftedContext) card.appendChild(driftedContext)
  card.appendChild(body)

  // Render replies
  if (comment.replies && comment.replies.length > 0) {
    card.appendChild(renderReplyList(comment, ctx))
  }

  // Reply input — gated on comment policy (a reply is a new comment).
  if (ctx.canComment !== false) {
    card.appendChild(createReplyInput(comment.id, ctx))
  }

  wrapper.appendChild(card)
  return wrapper
}

// ---- Table of Contents ------------------------------------------------------

function extractTocItems(md, rawContent) {
  const tokens = md.parse(rewriteFrontmatterAsYamlFence(rawContent), {})
  const items = []
  for (let i = 0; i < tokens.length; i++) {
    const t = tokens[i]
    if (t.type === "heading_open" && t.map) {
      const level = parseInt(t.tag.slice(1))
      const inline = tokens[i + 1]
      items.push({ level, text: inline ? inline.content : "", startLine: t.map[0] + 1 })
    }
  }
  return items
}

function scrollToHashHeading() {
  const hash = window.location.hash
  if (!hash || hash === "#") return
  const id = decodeURIComponent(hash.slice(1))
  if (goToLinkedComment(id)) return
  // Author ids and names in raw HTML carry a user-content- prefix (see
  // document-html.js), so #foo also finds id="user-content-foo" or
  // name="user-content-foo", as on GitHub.
  const target = document.getElementById(id) ||
    document.getElementById("user-content-" + id) ||
    document.getElementsByName("user-content-" + id)[0]
  if (!target) return
  const header = document.querySelector(".crit-header")
  const offset = (header ? header.offsetHeight : 49) + 8
  const y = target.getBoundingClientRect().top + window.scrollY - offset
  window.scrollTo({ top: y, behavior: "instant" })
}
window.addEventListener("hashchange", scrollToHashHeading)

document.addEventListener("click", function(e) {
  const anchor = e.target.closest(".heading-anchor")
  if (!anchor) return
  e.preventDefault()
  const hash = anchor.getAttribute("href")
  const url = anchor.href
  history.replaceState(null, "", hash)
  scrollToHashHeading()
  copyText(url).then(function() {
    anchor.classList.add("heading-anchor-copied")
    setTimeout(function() { anchor.classList.remove("heading-anchor-copied") }, 1500)
  }).catch(function() {})
})

function buildToc(tocEl, toggleBtn, items) {
  const listEl = tocEl.querySelector(".crit-toc-list")
  listEl.innerHTML = ""

  // A single-heading TOC has nothing to navigate to — hide it.
  if (items.length < 2) {
    toggleBtn.style.display = "none"
    tocEl.classList.add("crit-toc-hidden")
    return
  }
  toggleBtn.style.display = ""

  const minLevel = Math.min(...items.map(i => i.level))
  for (const item of items) {
    const li = document.createElement("li")
    const a = document.createElement("a")
    a.href = "#"
    a.textContent = item.text
    a.dataset.startLine = item.startLine
    a.style.paddingLeft = (12 + (item.level - minLevel) * 10) + "px"
    a.addEventListener("click", (e) => {
      e.preventDefault()
      scrollToLine(item.startLine)
    })
    li.appendChild(a)
    listEl.appendChild(li)
  }
}

function scrollToLine(line) {
  const el = document.querySelector(`.line-block[data-start-line="${line}"]`)
  if (!el) return
  const headerEl = document.querySelector(".crit-header")
  const offset = headerEl ? headerEl.offsetHeight + 8 : 60
  window.scrollTo({ top: el.getBoundingClientRect().top + window.scrollY - offset, behavior: "smooth" })
}

function updateTocActive(tocItems) {
  if (tocItems.length === 0) return
  const headerEl = document.querySelector(".crit-header")
  const threshold = (headerEl ? headerEl.offsetHeight : 52) + 10

  let activeLine = null
  for (const item of tocItems) {
    const el = document.querySelector(`.line-block[data-start-line="${item.startLine}"]`)
    if (el && el.getBoundingClientRect().top <= threshold) activeLine = item.startLine
  }

  document.querySelectorAll(".crit-toc-list a").forEach(a => {
    a.classList.toggle("crit-toc-active", parseInt(a.dataset.startLine) === activeLine)
  })
}

// ---- File & Review comment helpers ------------------------------------------

function openFileCommentForm(ctx, filePath) {
  const fk = 'file:' + filePath
  if (ctx.activeForms.find(f => f.formKey === fk)) return
  closeEmptyForms(ctx, fk)
  closeEmptyReviewForm(ctx)
  const form = { formKey: fk, scope: 'file', filePath: filePath, startLine: null, endLine: null, editingId: null }
  ctx.activeForms.push(form)
  render(ctx)
  requestAnimationFrame(() => {
    const ta = ctx.el.querySelector('.comment-form[data-form-key="' + CSS.escape(fk) + '"] textarea')
    if (ta) ta.focus()
  })
  revealAndFlashNewForm(ctx, fk)
}

function openReviewCommentForm(ctx) {
  const fk = REVIEW_FORM_KEY
  if (ctx.activeForms.find(f => f.formKey === fk)) return
  closeEmptyForms(ctx, fk)
  ctx.activeForms.push(newReviewComposeForm())
  renderReviewConversation(ctx)
  scrollToReviewConversation(ctx)
  requestAnimationFrame(() => {
    const section = document.getElementById('reviewConversation')
    const ta = section && section.querySelector('.comment-form textarea')
    if (ta) ta.focus()
  })
}

function openReviewCommentEditForm(ctx, comment) {
  // Close any other forms (matches crit/ behaviour)
  closeEmptyForms(ctx, null)
  const fk = 'review:edit:' + comment.id
  if (ctx.activeForms.find(f => f.formKey === fk)) return
  // Drop any existing review compose/edit form
  ctx.activeForms = ctx.activeForms.filter(f => f.scope !== 'review')
  const form = {
    formKey: fk,
    scope: 'review',
    filePath: null,
    startLine: null,
    endLine: null,
    editingId: comment.id,
    draftBody: comment.body,
  }
  ctx.activeForms.push(form)
  renderReviewConversation(ctx)
  scrollToReviewConversation(ctx)
  requestAnimationFrame(() => {
    const section = document.getElementById('reviewConversation')
    const ta = section && section.querySelector('.comment-form textarea')
    if (ta) ta.focus()
  })
}

// Auto-close an empty review compose form when the user starts another form.
// Mirrors crit/'s closeEmptyReviewForm.
function closeEmptyReviewForm(ctx) {
  const reviewForm = ctx.activeForms.find(f => f.scope === 'review' && !f.editingId)
  if (!reviewForm) return
  const section = document.getElementById('reviewConversation')
  const ta = section && section.querySelector('.comment-form textarea')
  if (ta && ta.value.trim()) return
  removeForm(ctx, reviewForm.formKey)
  renderReviewConversation(ctx)
}

function renderCommentFormUI(ctx, formObj) {
  const wrapper = document.createElement('div')
  wrapper.className = 'comment-form-wrapper'

  const form = document.createElement('div')
  form.className = 'comment-form'
  form.dataset.formKey = formObj.formKey

  const isEdit = !!formObj.editingId

  const textarea = document.createElement('textarea')
  textarea.dataset.formKey = formObj.formKey
  textarea.dir = 'auto'
  textarea.placeholder = formObj.scope === 'review'
    ? 'Leave a comment\u2026 (Ctrl+Enter to submit, Escape to cancel)'
    : 'Add a file comment\u2026 (Ctrl+Enter to submit, Escape to cancel)'
  textarea.value = formObj.draftBody || ''
  // The general comment box keeps a saved draft, like line forms do.
  if (isReviewComposeForm(formObj)) {
    textarea.value = loadDraft(ctx.reviewToken, formObj) || formObj.draftBody || ''
    textarea.addEventListener('input', () => {
      formObj.draftBody = textarea.value
      scheduleDraftSave(ctx.reviewToken, textarea.value, formObj)
    })
  }
  function submitForm() {
    if (isEdit) submitEditComment(formObj.editingId, textarea.value, formObj, ctx)
    else submitNewComment(textarea.value, formObj, ctx, primaryMode(ctx.canRespond))
  }
  textarea.addEventListener('keydown', function(e) {
    e.stopPropagation()
    if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
      e.preventDefault()
      submitForm()
    }
    if (e.key === 'Escape') {
      e.preventDefault()
      if (confirmDiscardIfDirty(formObj)) cancelComment(formObj, ctx)
    }
  })
  form.appendChild(textarea)

  const actions = document.createElement('div')
  actions.className = 'comment-form-actions'
  const cancelBtn = document.createElement('button')
  cancelBtn.className = 'btn btn-sm'
  cancelBtn.textContent = 'Cancel'
  cancelBtn.addEventListener('click', () => cancelComment(formObj, ctx))
  actions.appendChild(cancelBtn)
  if (isEdit) {
    const submitBtn = document.createElement('button')
    submitBtn.className = 'btn btn-sm btn-primary'
    submitBtn.textContent = 'Save'
    submitBtn.addEventListener('click', submitForm)
    actions.appendChild(submitBtn)
  } else {
    actions.append(...newCommentButtons(textarea, formObj, ctx))
  }
  form.appendChild(actions)

  wrapper.appendChild(form)
  return wrapper
}

// ---- Delta sync DOM helpers -------------------------------------------------

// The rendered code view a line comment belongs to, if its file is code.
function codeViewForComment(ctx, comment) {
  if (!ctx._codeViews) return null
  const path = ctx.multiFile ? comment.file_path : ctx.singleFilePath
  const view = path ? ctx._codeViews.get(path) : null
  return view && view.element.isConnected ? view : null
}

function insertInlineComment(ctx, comment) {
  if (comment.scope === 'review') return // review-scope comments are panel-only
  if (comment.scope === 'file') {
    // File-scope: append to .file-comments container
    if (ctx.multiFile && comment.file_path) {
      const section = document.getElementById('file-section-' + CSS.escape(comment.file_path))
      if (section) {
        let container = section.querySelector('.file-comments')
        if (!container) {
          container = document.createElement('div')
          container.className = 'file-comments'
          const header = section.querySelector('.file-header')
          if (header) header.after(container)
          else section.prepend(container)
        }
        const card = renderPanelCard(ctx, comment, comment.file_path)
        card.style.cursor = ''
        container.appendChild(card)
      }
    }
    return
  }
  // Line-scope in a code file: Pierre annotation. A comment past the end of
  // the file is listed as outdated, which a full render places.
  if (!comment.end_line) return
  const codeView = codeViewForComment(ctx, comment)
  if (codeView) {
    if (isOutdatedLineComment(comment, codeView.lineTotal)) render(ctx)
    else refreshCodeFile(ctx, codeView.path)
    return
  }
  // Line-scope: find the .line-block for end_line, append after it
  const lineBlocks = ctx.el.querySelectorAll('.line-block')
  let targetBlock = null
  for (const lb of lineBlocks) {
    const start = parseInt(lb.dataset.startLine)
    const end = parseInt(lb.dataset.endLine)
    const fp = lb.dataset.filePath || null
    if (comment.end_line >= start && comment.end_line <= end &&
        (comment.file_path || null) === (fp || null)) {
      targetBlock = lb
      break
    }
  }
  if (!targetBlock) return

  // Mark lines as having comments
  for (const lb of lineBlocks) {
    const start = parseInt(lb.dataset.startLine)
    const end = parseInt(lb.dataset.endLine)
    const fp = lb.dataset.filePath || null
    if ((comment.file_path || null) === (fp || null) &&
        comment.start_line <= end && comment.end_line >= start) {
      lb.classList.add('has-comment')
    }
  }

  // Insert after any existing comments/forms following the target line block.
  // Native table annotations must remain valid tbody/thead children.
  let insertAfter = targetBlock
  const inNativeTable = !!targetBlock.closest('table.native-table')
  while (insertAfter.nextElementSibling) {
    const next = insertAfter.nextElementSibling
    const isAnnotation = inNativeTable
      ? next.classList.contains('native-table-annotation')
      : (next.classList.contains('comment-block') || next.classList.contains('comment-form-wrapper'))
    if (!isAnnotation) break
    insertAfter = next
  }
  const newEl = createCommentElement(comment, ctx)
  insertAfter.after(inNativeTable ? wrapNativeTableAnnotation(newEl, insertAfter) : newEl)
}

function removeInlineComment(ctx, comment) {
  const codeView = comment.scope !== 'file' && codeViewForComment(ctx, comment)
  if (codeView) {
    if (isOutdatedLineComment(comment, codeView.lineTotal)) render(ctx)
    else refreshCodeFile(ctx, codeView.path)
    return
  }
  // Remove inline DOM
  const card = ctx.el.querySelector(`.comment-card[data-comment-id="${comment.id}"]`)
  if (card) {
    const block = card.closest('.comment-block')
    if (block) {
      // Don't remove panel cards, only inline ones
      const panel = ctx._commentsPanel
      if (!panel || !panel.contains(block)) {
        const annotation = block.closest('.native-table-annotation')
        if (annotation) annotation.remove()
        else block.remove()
      }
    }
  }
  // Update has-comment classes on line blocks
  if (comment.start_line && comment.end_line) {
    const commentedLineSet = buildCommentedLineSet(ctx.comments, ctx)
    const lineBlocks = ctx.el.querySelectorAll('.line-block')
    for (const lb of lineBlocks) {
      const start = parseInt(lb.dataset.startLine)
      const end = parseInt(lb.dataset.endLine)
      const fp = lb.dataset.filePath || null
      if ((comment.file_path || null) !== (fp || null)) continue
      let hasComment = false
      for (let ln = start; ln <= end; ln++) {
        if (commentedLineSet.has(ln)) { hasComment = true; break }
      }
      if (!hasComment) lb.classList.remove('has-comment')
    }
  }
}

function updateTreeBadge(ctx, filePath) {
  if (!ctx.multiFile || !filePath) return
  const treeFile = document.querySelector(`.tree-file[data-path="${CSS.escape(filePath)}"]`)
  if (!treeFile) return
  const f = ctx.files.find(fl => fl.path === filePath)
  if (!f) return
  const unresolvedCount = f.comments.filter(c => !c.resolved).length
  let badge = treeFile.querySelector('.tree-comment-badge')
  if (unresolvedCount > 0) {
    if (!badge) {
      badge = document.createElement('span')
      badge.className = 'tree-comment-badge'
      treeFile.appendChild(badge)
    }
    badge.textContent = unresolvedCount
  } else if (badge) {
    badge.remove()
  }
}

// Run a re-render that can rebuild comment cards (a code file's Pierre
// annotations, a replaced comment block, a full render) without losing the
// reply being typed: drafts live in ctx.activeReplyForms, and focus and caret
// go back to the rebuilt textarea (crit: comments-changed, #1051).
function preservingReplyFocus(fn) {
  const saved = captureReplyFocus()
  try {
    fn()
  } finally {
    restoreReplyFocus(saved)
  }
}

function rerenderPanel(ctx) {
  if (ctx._commentsPanel?.classList.contains('comments-panel-open')) {
    renderCommentsPanel(ctx)
  }
  // Keep the inline Review Conversation section + tree row in sync with any
  // comment change (additions, edits, resolves, replies). These are cheap.
  renderReviewConversation(ctx)
  const conversationSection = document.getElementById('treeConversationSection')
  if (conversationSection && ctx.multiFile) {
    conversationSection.innerHTML = ''
    conversationSection.appendChild(buildReviewConversationTreeRow(ctx))
  }
}

// ---- Comments panel helpers -------------------------------------------------

function renderCommentsPanel(ctx) {
  const panel = ctx._commentsPanel
  if (!panel) return
  const body = panel.querySelector('.comments-panel-body')
  const savedScroll = body.scrollTop
  body.innerHTML = ''

  const activeFilter = ctx._commentsActiveFilter || 'all'

  // Compute counts for badge and pill
  const totalCount = ctx.comments.length
  const openCount = ctx.comments.filter(c => !c.resolved).length
  const resolvedCount = ctx.comments.filter(c => c.resolved).length

  // Update count badge
  const badge = panel.querySelector('#commentsPanelCountBadge')
  if (badge) badge.textContent = totalCount

  // Update pill counts
  const pillBtns = panel.querySelectorAll('.crit-toggle-btn')
  pillBtns.forEach(btn => {
    const countEl = btn.querySelector('.filter-count')
    if (!countEl) return
    const f = btn.dataset.filter
    if (f === 'all') countEl.textContent = totalCount
    else if (f === 'open') countEl.textContent = openCount
    else if (f === 'resolved') countEl.textContent = resolvedCount
  })


  // Filter function based on active pill
  const visibleFilter = c => {
    if (activeFilter === 'open') return !c.resolved
    if (activeFilter === 'resolved') return c.resolved
    return true
  }

  // Review-level (general) comments are composed/edited from the inline
  // Review Conversation section at the top of the document; the panel only
  // mirrors them as read-only cards that link back to the inline section.

  // Separate and filter comments by scope
  const reviewComments = ctx.comments.filter(c => c.scope === 'review').filter(visibleFilter)
  const fileAndLineComments = ctx.comments.filter(c => c.scope !== 'review').filter(visibleFilter)

  if (ctx.comments.length === 0) {
    body.innerHTML += '<div class="comments-panel-empty">No comments yet</div>'
    updateExpandAllLabel(ctx)
    return
  }

  const filteredTotal = reviewComments.length + fileAndLineComments.length
  if (filteredTotal === 0) {
    const emptyMsg = activeFilter === 'open' ? 'No open comments' : activeFilter === 'resolved' ? 'No resolved comments' : 'No comments yet'
    body.innerHTML += '<div class="comments-panel-empty">' + emptyMsg + '</div>'
    updateExpandAllLabel(ctx)
    return
  }

  // Review comments first
  if (reviewComments.length > 0) {
    const group = document.createElement('div')
    group.className = 'comments-panel-file-group'

    const groupName = createFileGroupHeader('Review conversation', reviewComments.length, group)
    group.appendChild(groupName)

    const cards = document.createElement('div')
    cards.className = 'comments-panel-file-cards'
    for (const c of reviewComments) {
      cards.appendChild(renderPanelCard(ctx, c, null))
    }
    group.appendChild(cards)
    body.appendChild(group)
  }

  // File and line comments
  if (fileAndLineComments.length > 0) {
    const sorted = [...fileAndLineComments].sort((a, b) => (a.start_line || 0) - (b.start_line || 0))

    if (ctx.multiFile) {
      const grouped = {}
      for (const c of sorted) {
        const fp = c.file_path || ''
        if (!grouped[fp]) grouped[fp] = []
        grouped[fp].push(c)
      }

      for (const file of ctx.files) {
        const fileComments = grouped[file.path]
        if (!fileComments || fileComments.length === 0) continue

        const group = document.createElement('div')
        group.className = 'comments-panel-file-group'

        const groupName = createFileGroupHeader(file.path, fileComments.length, group)
        group.appendChild(groupName)

        const cards = document.createElement('div')
        cards.className = 'comments-panel-file-cards'
        for (const c of fileComments) {
          cards.appendChild(renderPanelCard(ctx, c, file.path))
        }
        group.appendChild(cards)
        body.appendChild(group)
      }
    } else {
      const group = document.createElement('div')
      group.className = 'comments-panel-file-group'
      const cards = document.createElement('div')
      cards.className = 'comments-panel-file-cards'
      for (const c of sorted) {
        cards.appendChild(renderPanelCard(ctx, c, null))
      }
      group.appendChild(cards)
      body.appendChild(group)
    }
  }

  body.scrollTop = savedScroll
  updateExpandAllLabel(ctx)
}

function createFileGroupHeader(label, count, groupEl) {
  const groupName = document.createElement('div')
  groupName.className = 'comments-panel-file-name'

  const chevron = document.createElement('span')
  chevron.className = 'comments-panel-file-chevron'
  chevron.textContent = '\u25BC'
  groupName.appendChild(chevron)

  const nameText = document.createElement('span')
  nameText.className = 'comments-panel-file-name-text'
  nameText.textContent = label
  nameText.title = label
  groupName.appendChild(nameText)

  const countEl = document.createElement('span')
  countEl.className = 'comments-panel-file-count'
  countEl.textContent = count
  groupName.appendChild(countEl)

  groupName.setAttribute('role', 'button')
  groupName.setAttribute('tabindex', '0')
  groupName.setAttribute('aria-expanded', 'true')

  const toggleGroup = () => {
    groupEl.classList.toggle('collapsed')
    const expanded = !groupEl.classList.contains('collapsed')
    groupName.setAttribute('aria-expanded', String(expanded))
  }

  groupName.addEventListener('click', toggleGroup)
  groupName.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' || e.key === ' ') {
      e.preventDefault()
      toggleGroup()
    }
  })

  return groupName
}



function updateExpandAllLabel(ctx) {
  const panel = ctx._commentsPanel
  if (!panel) return
  const btn = panel.querySelector('#commentsPanelExpandAll')
  if (!btn) return
  // Check if any visible card is expanded (not collapsed)
  const panelCards = panel.querySelectorAll('.comment-card')
  const inlineCards = document.querySelectorAll('.comment-block:not(.panel-comment-block) .comment-card')
  const allCards = [...panelCards, ...inlineCards]
  const anyExpanded = allCards.some(c => !c.classList.contains('collapsed'))
  btn.textContent = anyExpanded ? 'Collapse all' : 'Expand all'
}

function toggleExpandAllComments(ctx) {
  const panel = ctx._commentsPanel
  if (!panel) return
  const panelCards = panel.querySelectorAll('.comment-card')
  const inlineCards = document.querySelectorAll('.comment-block:not(.panel-comment-block) .comment-card')
  const allCards = [...panelCards, ...inlineCards]
  const anyExpanded = allCards.some(c => !c.classList.contains('collapsed'))

  allCards.forEach(card => {
    if (anyExpanded) {
      card.classList.add('collapsed')
    } else {
      card.classList.remove('collapsed')
    }
    // Sync override state
    const id = card.dataset.commentId
    if (id) commentCollapseOverrides[id] = anyExpanded
  })

  updateExpandAllLabel(ctx)
}

function renderPanelCard(ctx, comment, filePath) {
  return renderCommentCard(comment, commentCardAdapter(ctx, filePath))
}

function scrollToInlineComment(comment, ctx) {
  const card = ctx.el.querySelector(`.comment-card[data-comment-id="${comment.id}"]`)
  if (!card) return
  const header = document.querySelector('.crit-header')
  const offset = header ? header.offsetHeight + 16 : 68
  window.scrollTo({
    top: card.getBoundingClientRect().top + window.scrollY - offset,
    behavior: 'smooth'
  })
  card.classList.add('comment-flash')
  card.addEventListener('animationend', () => card.classList.remove('comment-flash'), { once: true })
}

// ===== Inline Review Conversation Section (top of document) =====

const REVIEW_CONVERSATION_PATH = '__review_conversation__'
const ICON_REVIEW_CONVERSATION =
  '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.25" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M2 3.5A1.5 1.5 0 0 1 3.5 2h9A1.5 1.5 0 0 1 14 3.5v6A1.5 1.5 0 0 1 12.5 11H8.5l-3 2.75V11H3.5A1.5 1.5 0 0 1 2 9.5Z"/>' +
  '</svg>'
const ICON_REVIEW_CHEVRON =
  '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true">' +
  '<path d="M4 6l4 4 4-4" stroke-linecap="round" stroke-linejoin="round"/></svg>'

function isReviewConversationCollapsed() {
  return localStorage.getItem('crit-review-conversation-collapsed') === '1'
}

function setReviewConversationCollapsed(collapsed) {
  localStorage.setItem('crit-review-conversation-collapsed', collapsed ? '1' : '0')
}

function renderReviewConversation(ctx) {
  const section = document.getElementById('reviewConversation')
  if (!section) return

  if (!ctx || !Array.isArray(ctx.comments)) {
    section.hidden = true
    return
  }

  section.hidden = false
  section.innerHTML = ''

  // crit-web is always doc-centered (no git-mode side-by-side diff view).
  section.dataset.docLayout = 'centered'

  const reviewForm = ctx.activeForms.find(f => f.scope === 'review')
  const reviewComments = ctx.comments.filter(c => c.scope === 'review')

  // When commenting is disallowed AND there are no existing review-level
  // comments, the section has nothing to read and no affordance to offer —
  // hide it entirely instead of rendering an empty header. If a comment
  // exists, keep the section visible (users can still read/resolve threads;
  // the "Add comment" button stays gated by canComment below).
  if (ctx.canComment === false && reviewComments.length === 0 && !reviewForm) {
    section.hidden = true
    return
  }

  const collapsed = isReviewConversationCollapsed() && !reviewForm
  section.classList.toggle('collapsed', collapsed)

  // Header
  const header = document.createElement('div')
  header.className = 'review-conversation-header'

  const toggle = document.createElement('button')
  toggle.type = 'button'
  toggle.className = 'review-conversation-toggle'
  toggle.title = collapsed ? 'Expand review conversation' : 'Collapse review conversation'
  toggle.setAttribute('aria-expanded', collapsed ? 'false' : 'true')
  toggle.setAttribute('aria-label', toggle.title)
  toggle.innerHTML = ICON_REVIEW_CHEVRON
  toggle.addEventListener('click', function() {
    setReviewConversationCollapsed(!isReviewConversationCollapsed())
    renderReviewConversation(ctx)
  })
  header.appendChild(toggle)

  const iconSpan = document.createElement('span')
  iconSpan.className = 'icon'
  iconSpan.innerHTML = ICON_REVIEW_CONVERSATION
  header.appendChild(iconSpan)

  const labelText = document.createElement('span')
  labelText.className = 'label'
  labelText.textContent = 'Review conversation'
  header.appendChild(labelText)

  const unresolvedCount = reviewComments.filter(c => !c.resolved).length
  if (unresolvedCount > 0) {
    const count = document.createElement('span')
    count.className = 'count'
    count.textContent = String(unresolvedCount)
    header.appendChild(count)
  }
  section.appendChild(header)

  if (collapsed) return

  const body = document.createElement('div')
  body.className = 'review-conversation-body'
  section.appendChild(body)

  // Threads (existing comments). The editor renders inline at the matching
  // position when the user is editing one.
  for (const comment of reviewComments) {
    if (reviewForm && reviewForm.editingId === comment.id) {
      body.appendChild(renderCommentFormUI(ctx, reviewForm))
    } else {
      body.appendChild(createReviewConversationCard(ctx, comment))
    }
  }

  // Footer: compose form (when active) or ghost "Add comment" button.
  // Gate on canComment so the affordance physically isn't created when the
  // policy disallows new comments — the click handler triggers a re-render
  // that visibly removes the button (jankiness). CSS .crit-no-comments
  // hiding is defense in depth; skipping creation is the source of truth.
  if (reviewForm && !reviewForm.editingId) {
    body.appendChild(renderCommentFormUI(ctx, reviewForm))
  } else if (ctx.canComment !== false) {
    const addMore = document.createElement('button')
    addMore.className = 'review-conversation-add-more'
    if (reviewComments.length === 0) addMore.classList.add('review-conversation-empty')
    addMore.type = 'button'
    addMore.textContent = 'Add comment'
    addMore.addEventListener('click', function() { openReviewCommentForm(ctx) })
    body.appendChild(addMore)
  }
}

// A review-level card shown inline. Reuses renderPanelCard's structure (which
// already builds resolve/edit/delete actions for own review comments) but
// rewires the edit button to open the inline editor instead of a panel form.
function createReviewConversationCard(ctx, comment) {
  const wrapper = renderPanelCard(ctx, comment, null)
  // Drop the panel-comment-block class so width rules don't fight the inline section.
  wrapper.classList.remove('panel-comment-block')
  // The actual card lives inside the wrapper; we need it to append replies + reply input.
  const card = wrapper.querySelector('.comment-card') || wrapper
  card.style.cursor = ''
  // Append Edit button for owners (panel-card builds resolve+delete only for review scope).
  if (isOwnComment(comment, ctx)) {
    const actions = card.querySelector('.comment-actions')
    if (actions && !actions.querySelector('.edit-btn')) {
      const editBtn = document.createElement('button')
      editBtn.className = 'edit-btn'
      editBtn.title = 'Edit'
      editBtn.innerHTML = '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5"><path d="M11.5 2.5l2 2L5 13H3v-2L11.5 2.5z" stroke-linejoin="round"/></svg>'
      editBtn.addEventListener('click', function(e) {
        e.stopPropagation()
        openReviewCommentEditForm(ctx, comment)
      })
      actions.appendChild(editBtn)
    }
  }
  // Render existing replies + a reply input — review-level threads support replies
  // exactly like line-anchored ones (parity with crit local).
  // Reply input gated on comment policy (a reply is a new comment).
  if (comment.replies && comment.replies.length > 0) {
    card.appendChild(renderReplyList(comment, ctx))
  }
  if (ctx.canComment !== false) {
    card.appendChild(createReplyInput(comment.id, ctx))
  }
  return wrapper
}

function buildReviewConversationTreeRow(ctx) {
  const row = document.createElement('div')
  row.className = 'tree-conversation-row'
  row.dataset.treePath = REVIEW_CONVERSATION_PATH
  let inner =
    '<span class="tree-conversation-icon">' + ICON_REVIEW_CONVERSATION + '</span>' +
    '<span class="tree-conversation-name">Review conversation</span>'
  const reviewComments = ctx.comments.filter(c => c.scope === 'review')
  const unresolved = reviewComments.filter(c => !c.resolved).length
  if (unresolved > 0) {
    inner += '<span class="tree-conversation-badge">' + unresolved + '</span>'
  }
  row.innerHTML = inner
  row.addEventListener('click', function() { scrollToReviewConversation(ctx) })
  return row
}

function scrollToReviewConversation(ctx) {
  if (isReviewConversationCollapsed()) {
    setReviewConversationCollapsed(false)
    renderReviewConversation(ctx)
  }
  const section = document.getElementById('reviewConversation')
  if (!section) return
  const rect = section.getBoundingClientRect()
  const headerEl = document.querySelector('.crit-header')
  const headerOffset = headerEl ? headerEl.offsetHeight : 0
  if (rect.top < headerOffset || rect.top > window.innerHeight) {
    section.scrollIntoView({ block: 'start', behavior: 'instant' })
  }
}

function scrollToReviewComment(ctx, commentId) {
  if (isReviewConversationCollapsed()) {
    setReviewConversationCollapsed(false)
    renderReviewConversation(ctx)
  }
  const section = document.getElementById('reviewConversation')
  if (!section) return
  const card = section.querySelector(`.comment-card[data-comment-id="${CSS.escape(commentId)}"]`)
  if (!card) {
    scrollToReviewConversation(ctx)
    return
  }
  card.scrollIntoView({ behavior: 'smooth', block: 'center' })
  restartFlash(card, 'comment-flash')
}

function updateTocPosition(ctx) {
  const toc = document.getElementById('crit-toc')
  const panel = ctx._commentsPanel
  if (!toc || !panel) return
  const panelOpen = panel.classList.contains('comments-panel-open')
  toc.style.right = panelOpen ? (panel.offsetWidth + 16) + 'px' : ''
}

function syncCommentsPanelAria(isOpen) {
  const btn = document.getElementById('comment-count')
  if (btn) btn.setAttribute('aria-expanded', String(isOpen))
}

function startCommentsPanelAnimation() {
  document.body.classList.add('comments-panel-anim')
  document.body.getBoundingClientRect()
}

function setCommentsPanelOpen(ctx, open, animate) {
  const panel = ctx._commentsPanel
  if (!panel) return
  // Always measure — including the no-op early return — so a resized-but-still-
  // closed panel keeps --comments-panel-width aligned with margin-right:-W.
  const w = panel.getBoundingClientRect().width
  if (w > 0) document.body.style.setProperty('--comments-panel-width', w + 'px')
  if (panel.classList.contains('comments-panel-open') === open) {
    syncCommentsPanelAria(open)
    updateTocPosition(ctx)
    return
  }
  if (animate) startCommentsPanelAnimation()
  panel.classList.toggle('comments-panel-open', open)
  syncCommentsPanelAria(open)
  updateTocPosition(ctx)
}

function toggleCommentsPanel(ctx) {
  const panel = ctx._commentsPanel
  if (!panel) return
  const isOpen = panel.classList.contains('comments-panel-open')
  if (!isOpen) renderCommentsPanel(ctx)
  setCommentsPanelOpen(ctx, !isOpen, true)
}

// ---- File tree sidebar toggle (parity with crit CLI #fileTreeToggle) --------

function syncSidebarToggleAria() {
  const btn = document.getElementById('fileTreeToggle')
  if (!btn) return
  const expanded = !document.body.classList.contains('file-tree-collapsed')
  btn.setAttribute('aria-expanded', expanded ? 'true' : 'false')
  const binding = getBinding('toggle_file_tree') || 'b'
  const label = expanded ? 'Hide sidebar' : 'Show sidebar'
  btn.title = `${label} (${binding})`
  btn.setAttribute('aria-label', label)
}

function syncSidebarToggleVisibility(ctx) {
  const treeToggle = document.getElementById('fileTreeToggle')
  if (!treeToggle) return
  // Hide for single-file reviews; multi-file (and git-mode equivalents) show it.
  if (!ctx?.multiFile) {
    treeToggle.style.display = 'none'
  } else {
    treeToggle.style.display = ''
  }
}

function startFileTreeAnimation() {
  document.body.classList.add('file-tree-anim')
  document.body.getBoundingClientRect()
}

function setFileTreeCollapsed(collapsed, animate) {
  const panel = document.getElementById('fileTreePanel')
  if (!panel) return
  // Slide distance = the panel's own width (tracks user resize).
  const w = panel.getBoundingClientRect().width
  if (w > 0) document.body.style.setProperty('--file-tree-width', w + 'px')
  if (animate) startFileTreeAnimation()
  document.body.classList.toggle('file-tree-collapsed', collapsed)
  try {
    localStorage.setItem('crit-file-tree', collapsed ? 'collapsed' : 'open')
  } catch (_) { /* ignore quota / private mode */ }
  syncSidebarToggleAria()
}

function toggleFileTree(animate) {
  setFileTreeCollapsed(!document.body.classList.contains('file-tree-collapsed'), animate)
}

function restoreFileTreeCollapsed() {
  let collapsed = false
  try {
    collapsed = localStorage.getItem('crit-file-tree') === 'collapsed'
  } catch (_) { /* ignore */ }
  // No animation on load — a restored-collapsed sidebar shouldn't slide in.
  setFileTreeCollapsed(collapsed, false)
}

// ---- Comment navigation -----------------------------------------------------

function getInlineCommentCards(ctx) {
  const panel = ctx._commentsPanel
  // .crit-main-content includes the review conversation, a sibling of ctx.el.
  // Those cards are omitted from this list: collectNavigableComments adds
  // review-scope threads from the model so they stay reachable while the
  // section is collapsed and has not created them.
  const root = document.querySelector('.crit-main-content') || ctx.el
  return Array.from(root.querySelectorAll('.comment-card')).filter(card => {
    return !panel || !panel.contains(card)
  })
}

// Review-scope threads first, then inline cards in document order. Review
// entries come from the comment model so [ / ] can reach them while
// #reviewConversation is collapsed and has no .comment-card nodes.
function collectNavigableComments(ctx) {
  const list = []
  const comments = Array.isArray(ctx.comments) ? ctx.comments : []
  for (const comment of comments) {
    if (comment.scope !== 'review') continue
    list.push({
      id: String(comment.id),
      review: true,
      resolved: !!comment.resolved,
    })
  }
  const section = document.getElementById('reviewConversation')
  for (const card of getInlineCommentCards(ctx)) {
    if (section && section.contains(card)) continue
    list.push({
      id: card.dataset.commentId,
      review: false,
      resolved: card.classList.contains('resolved-card'),
      card,
    })
  }
  return list
}

function reviewNavCard(commentId) {
  const section = document.getElementById('reviewConversation')
  if (!section) return null
  return section.querySelector(`.comment-card[data-comment-id="${CSS.escape(commentId)}"]`)
}

function isReviewConversationVisuallyCollapsed() {
  const section = document.getElementById('reviewConversation')
  return !!(section && section.classList.contains('collapsed'))
}

// The review conversation sits above the files. Its card is not in the DOM
// while the section is collapsed, so expand and re-render before scrolling.
function jumpToReviewNavComment(ctx, commentId) {
  if (isReviewConversationVisuallyCollapsed()) {
    setReviewConversationCollapsed(false)
    renderReviewConversation(ctx)
    applyHideResolved(ctx)
  }
  return reviewNavCard(commentId)
}

function mountedNavCard(entry) {
  if (entry.review) {
    if (isReviewConversationVisuallyCollapsed()) return null
    return reviewNavCard(entry.id)
  }
  return entry.card && entry.card.isConnected ? entry.card : null
}

function highlightNavCard(ctx, card) {
  // A closed file <details> has no box, so open it before measuring. The
  // toggle listener and setFileSectionOpen both clear file.collapsed, matching
  // comment-ref jumps and comments-panel clicks.
  const fileSection = card.closest('.file-section')
  if (fileSection && !fileSection.open) {
    const file = ctx.files.find(f => f.path === fileSection.dataset.filePath)
    if (file) setFileSectionOpen(fileSection, file, true)
    else fileSection.open = true
  }
  const header = document.querySelector('.crit-header')
  const headerHeight = header ? header.offsetHeight : 52
  const rect = card.getBoundingClientRect()
  const fileHeader = fileSection ? fileSection.querySelector('.file-header') : null
  const fileHeaderHeight = fileHeader ? fileHeader.offsetHeight : 0
  window.scrollTo({ top: rect.top + window.scrollY - headerHeight - fileHeaderHeight - 16, behavior: 'smooth' })
  document.querySelectorAll('.comment-nav-highlight').forEach(el => el.classList.remove('comment-nav-highlight'))
  card.classList.add('comment-nav-highlight')
  trackedSetTimeout(ctx, () => card.classList.remove('comment-nav-highlight'), 1000)
}

function navigateToComment(ctx, direction) {
  const all = collectNavigableComments(ctx)
  const isEligible = entry => !isHideResolved(ctx) || !entry.resolved
  const eligible = all.filter(isEligible)
  if (eligible.length === 0) return

  const header = document.querySelector('.crit-header')
  const headerHeight = header ? header.offsetHeight : 52

  // Keep the current position in the full order even when that comment becomes
  // hidden, then scan in the requested direction for the next eligible entry.
  let idx = -1
  if (ctx._navCommentId) {
    idx = all.findIndex(entry => entry.id === ctx._navCommentId)
  }

  let target
  if (idx >= 0) {
    for (let step = 1; step <= all.length; step++) {
      const candidateIdx = (idx + direction * step + all.length) % all.length
      if (isEligible(all[candidateIdx])) {
        target = all[candidateIdx]
        break
      }
    }
  } else if (direction === 1) {
    // First use: pick the first mounted card below the header when one is
    // already on screen, otherwise the first eligible entry (a collapsed
    // review thread may need the section opened).
    let targetIdx = -1
    for (let j = 0; j < eligible.length; j++) {
      const card = mountedNavCard(eligible[j])
      if (!card) continue
      if (card.getBoundingClientRect().top > headerHeight + 8) {
        targetIdx = j
        break
      }
    }
    if (targetIdx < 0) targetIdx = 0
    target = eligible[targetIdx]
  } else {
    target = eligible[eligible.length - 1]
  }

  if (!target) return
  ctx._navCommentId = target.id

  const card = target.review ? jumpToReviewNavComment(ctx, target.id) : target.card
  if (!card) return
  highlightNavCard(ctx, card)
}

// ---- Content Width ----------------------------------------------------------

function initWidth() {
  const saved = localStorage.getItem('crit-width') || 'default'
  applyWidth(saved)
}

function applyWidth(choice) {
  localStorage.setItem('crit-width', choice)
  if (choice === 'compact') document.documentElement.setAttribute('data-width', 'compact')
  else if (choice === 'wide') document.documentElement.setAttribute('data-width', 'wide')
  else document.documentElement.setAttribute('data-width', 'default')
}

// ---- Settings panel adapter (files mode) ------------------------------------
// The settings overlay UI lives in the shared settings-panel.js module; files
// mode supplies the per-mode bits: content-width, hide-resolved, and the files
// keyboard-shortcut list. createSettingsPanel() is called from mounted().

function filesSettingsAdapter(ctx) {
  return {
    rendererSettings: 'files',
    changeRendererSetting: (key, value) => changeRendererSetting(key, value, (event, payload) =>
      new Promise(resolve => ctx.pushEvent(event, payload, reply => resolve(reply)))),
    showWidth: true,
    readWidth: () => localStorage.getItem('crit-width') || 'default',
    applyWidth: applyWidth,
    showHideResolved: true,
    readHideResolved: () => isHideResolved(ctx),
    setHideResolved: (v) => setHideResolved(ctx, v),
    shortcutMode: 'files',
    // The sidebar toggle's title names its binding ("Hide sidebar (b)").
    onShortcutsChanged: () => syncSidebarToggleAria(),
    // Selection toolbar settings, and the Comment templates tab.
    selectionToolbar: selectionToolbar,
    commentTemplates: commentTemplates,
    onClose: refreshTemplateBars,
  }
}

// ---- Hide resolved (apply) --------------------------------------------------
function applyHideResolved(ctx) {
  const hide = ctx ? isHideResolved(ctx) : readHideResolved()
  document.querySelectorAll('.comment-block:not(.panel-comment-block)').forEach(function(block) {
    const card = block.querySelector('.resolved-card')
    if (card) {
      block.style.display = hide ? 'none' : ''
    }
  })
}

// ---- Phoenix LiveView hook --------------------------------------------------

export const DocumentRenderer = {
  mounted() {
    const ctx = this
    ctx.comments = []
    ctx.lineBlocks = []
    ctx.selectionStart = null
    ctx.selectionEnd = null
    ctx.activeForms = []
    // Open reply drafts by comment id ({ text, expanded }), so a re-render that
    // rebuilds a comment card keeps what the reviewer was typing.
    ctx.activeReplyForms = new Map()
    ctx.dragState = null
    // Vim-style visual line mode (entered with Shift+V).
    // null or { anchorBlockIndex, anchorStartLine, anchorEndLine, filePath }
    ctx.visualMode = null
    ctx.focusedBlockIndex = -1
    ctx.keyboardFocusTarget = null
    ctx.changeGroups = []
    ctx.currentChangeIdx = -1
    ctx.identity = ctx.el.dataset.identity || ""
    ctx.userId = ctx.el.dataset.userId || ""
    ctx.reviewOwnerId = ctx.el.dataset.reviewOwnerId || ""
    ctx.reviewRound = parseInt(ctx.el.dataset.reviewRound || "0", 10)
    ctx.multiFile = ctx.el.dataset.multiFile === 'true'
    ctx.files = []
    ctx.singleFilePath = null
    ctx.focusedFilePath = null
    ctx.treeFolderState = {}
    ctx.prevRoundSnapshots = {}
    ctx.showRoundDiff = false
    ctx.diffMode = 'split'
    const mobileDiffQuery = window.matchMedia ? window.matchMedia('(max-width: 768px)') : null
    if (mobileDiffQuery && mobileDiffQuery.matches) {
      ctx.diffMode = 'unified'
    }
    if (mobileDiffQuery) {
      mobileDiffQuery.addEventListener('change', function(ev) {
        if (ev.matches) {
          ctx.diffMode = 'unified'
        } else {
          ctx.diffMode = 'split'
        }
        render(ctx)
      })
    }
    ctx._navCommentId = null
    ctx._hideResolved = readHideResolved()
    ctx._timers = new Set()

    // Initialize content width and the (shared) settings panel
    initWidth()
    ctx._settings = createSettingsPanel(filesSettingsAdapter(ctx))

    // Code renderer: fences tokenize in Pierre's worker pool; fences in
    // comments render plain and are highlighted once mounted. Code views
    // re-render when display settings, the theme or the theme type change.
    configureCodeHighlight()
    ctx._stopWatchingCode = watchCodeBlocks(document.body)
    // Diagrams (```mermaid fences, .mmd files) render as they are inserted;
    // a click on a diagram node comments on the line that defines it.
    ctx._stopWatchingRenders = watchRenderTargets(document.body)
    // Mouse (or pen) state for the a / o shortcuts: whether it is over the
    // review, and whether it moved since the keyboard focus last moved (then
    // it, not the focus, picks the file). Moves the browser sends when
    // content scrolls under a still pointer report no movement, and touch
    // has no hover, so neither counts (crit: mouseMovedSinceFocus).
    ctx._mouseInList = false
    ctx._mouseMovedSinceFocus = false
    let lastPointerPoint = null
    ctx.el.addEventListener('pointermove', e => {
      if (e.pointerType === 'touch') return
      const moved = e.movementX || e.movementY ||
        (lastPointerPoint && (lastPointerPoint.x !== e.clientX || lastPointerPoint.y !== e.clientY))
      lastPointerPoint = { x: e.clientX, y: e.clientY }
      if (!moved) return
      ctx._mouseInList = true
      ctx._mouseMovedSinceFocus = true
    })
    ctx.el.addEventListener('pointerleave', e => {
      if (e.pointerType !== 'touch') ctx._mouseInList = false
    })
    ctx._renderAnchorHandler = e => onRenderAnchor(ctx, e)
    ctx.el.addEventListener('crit:render-anchor', ctx._renderAnchorHandler)
    ctx._renderedQuotesHandler = e => onRenderedQuotes(ctx, e)
    ctx.el.addEventListener('crit:rendered', ctx._renderedQuotesHandler)
    ctx._stopRendererUpdates = onRendererChange(kind => {
      refreshCodeViewOptions(ctx)
      // New token colours: fences baked into line blocks are rebuilt.
      if (kind === 'theme') rebuildDocuments(ctx)
    })
    ctx._themeHandler = () => {
      refreshCodeViewOptions(ctx)
      renderPluggableBlocks()
    }
    window.addEventListener('phx:set-theme', ctx._themeHandler)
    ctx._storageThemeHandler = event => {
      if (event.key === 'phx:theme') ctx._themeHandler()
    }
    window.addEventListener('storage', ctx._storageThemeHandler)
    // "System" follows the OS: diagrams take the other palette half.
    ctx._systemThemeHandler = () => { if (themeChoice() === 'system') renderPluggableBlocks() }
    ctx._systemThemeQuery = window.matchMedia ? window.matchMedia('(prefers-color-scheme: light)') : null
    if (ctx._systemThemeQuery) ctx._systemThemeQuery.addEventListener('change', ctx._systemThemeHandler)

    const rawContent = ctx.el.dataset.content || ""
    ctx.rawContent = rawContent
    ctx.reviewToken = window.location.pathname.split('/').pop()

    // Build the markdown parser (same config as crit)
    // Fences are Shiki lines from codeHighlight's cache, primed before each
    // build (primeFences); unknown languages render plain.
    const md = markdownit({
      html: true,
      typographer: true,
      linkify: true,
      highlight: (str, lang) => codeHighlight.html(str, lang),
    })
    // Disable (c)/(r)/(tm) → ©/®/™ replacements so enumerated options render
    // literally. Keep typographer (smart quotes) and disable only replacements.
    md.disable('replacements')
    // Raw HTML in a shared document is untrusted: strip scripts and handlers.
    installDocumentSanitizer(md)

    // Task list support
    const defaultListItemOpen = md.renderer.rules.list_item_open ||
      function(tokens, idx, options, env, self) { return self.renderToken(tokens, idx, options) }
    md.renderer.rules.list_item_open = function(tokens, idx, options, _env, self) {
      for (let i = idx + 1; i < tokens.length; i++) {
        if (tokens[i].type === "list_item_close") break
        if (tokens[i].type === "inline" && /^\[[ x]\]\s/.test(tokens[i].content)) {
          tokens[idx].attrJoin("class", "task-list-item")
          break
        }
      }
      return defaultListItemOpen(tokens, idx, options, _env, self)
    }

    // Add id attributes and anchor links to headings
    const HEADING_LINK_SVG = '<svg class="heading-anchor-icon" viewBox="0 0 16 16" width="16" height="16" aria-hidden="true"><path d="m7.775 3.275 1.25-1.25a3.5 3.5 0 1 1 4.95 4.95l-2.5 2.5a3.5 3.5 0 0 1-4.95 0 .751.751 0 0 1 .018-1.042.751.751 0 0 1 1.042-.018 1.998 1.998 0 0 0 2.83 0l2.5-2.5a2.002 2.002 0 0 0-2.83-2.83l-1.25 1.25a.751.751 0 0 1-1.042-.018.751.751 0 0 1-.018-1.042Zm-4.69 9.64a1.998 1.998 0 0 0 2.83 0l1.25-1.25a.751.751 0 0 1 1.042.018.751.751 0 0 1 .018 1.042l-1.25 1.25a3.5 3.5 0 1 1-4.95-4.95l2.5-2.5a3.5 3.5 0 0 1 4.95 0 .751.751 0 0 1-.018 1.042.751.751 0 0 1-1.042.018 1.998 1.998 0 0 0-2.83 0l-2.5 2.5a2.002 2.002 0 0 0 0 2.83Z"></path></svg>'
    md.renderer.rules.heading_open = function(tokens, idx, options, env, self) {
      const token = tokens[idx]
      const inline = tokens[idx + 1]
      if (inline && inline.type === "inline") {
        const baseSlug = slugifyHeading(headingText(inline))
        if (baseSlug) {
          // Dedup duplicate heading slugs per render pass (GitHub-style:
          // examples, examples-1, examples-2). The counter is reset at the
          // start of buildLineBlocks() — each heading is rendered in its own
          // md.renderer.render() call (fresh env), so the counter must live on
          // the md instance, not the env, to accumulate across blocks. Keep
          // this algorithm identical to crit local (crit/frontend/app.js) so
          // generated ids match between the two frontends (parity contract).
          const counter = md.__headingSlugCounter || (md.__headingSlugCounter = new Map())
          const count = counter.get(baseSlug) || 0
          const slug = count === 0 ? baseSlug : baseSlug + "-" + count
          counter.set(baseSlug, count + 1)
          token.attrSet("id", slug)
        }
      }
      return self.renderToken(tokens, idx, options)
    }
    md.renderer.rules.heading_close = function(tokens, idx, options, env, self) {
      const openIdx = idx - 2
      const id = openIdx >= 0 ? tokens[openIdx].attrGet("id") : null
      if (id) {
        return '<a class="heading-anchor" href="#' + id + '" aria-label="Link to this heading">' + HEADING_LINK_SVG + '</a>' + self.renderToken(tokens, idx, options)
      }
      return self.renderToken(tokens, idx, options)
    }

    ctx.md = md
    ctx.lineBlocks = buildLineBlocks(md, rawContent)

    // Build table of contents. Content arrives via the "init" event, so on
    // mount the list is empty; rebuildToc() is called again from init to
    // populate items, run auto-open, and feed scroll spy.
    const tocEl = document.getElementById("crit-toc")
    const tocToggleBtn = document.getElementById("crit-toc-toggle")
    ctx.tocItems = []
    ctx.rebuildToc = (rawContentForToc) => {
      if (!tocEl || !tocToggleBtn) return
      const items = extractTocItems(md, rawContentForToc)
      ctx.tocItems = items
      buildToc(tocEl, tocToggleBtn, items)
      if (items.length >= 2) {
        const saved = localStorage.getItem("crit-toc")
        if (saved === "open" || (saved === null && window.innerWidth > 1200)) {
          tocEl.classList.remove("crit-toc-hidden")
        }
      }
    }
    ctx.rebuildToc(rawContent)
    if (tocEl && tocToggleBtn) {
      tocToggleBtn.addEventListener("click", () => {
        const isHidden = tocEl.classList.contains("crit-toc-hidden")
        tocEl.classList.toggle("crit-toc-hidden", !isHidden)
        localStorage.setItem("crit-toc", isHidden ? "open" : "closed")
      })
      tocEl.querySelector(".crit-toc-close").addEventListener("click", () => {
        tocEl.classList.add("crit-toc-hidden")
        localStorage.setItem("crit-toc", "closed")
      })
    }

    // Scroll spy for active TOC item
    let scrollSpyFrame = null
    ctx._scrollHandler = () => {
      if (scrollSpyFrame) return
      scrollSpyFrame = requestAnimationFrame(() => {
        scrollSpyFrame = null
        updateTocActive(ctx.tocItems)
      })
    }
    window.addEventListener("scroll", ctx._scrollHandler, { passive: true })

    const prevBtn = document.getElementById('comment-nav-prev')
    if (prevBtn) prevBtn.addEventListener('click', () => navigateToComment(ctx, -1))
    const nextBtn = document.getElementById('comment-nav-next')
    if (nextBtn) nextBtn.addEventListener('click', () => navigateToComment(ctx, 1))

    // Comments panel — append to #crit-main-layout (outside hook root) so it
    // survives LiveView DOM patches. Reuse an existing panel if mounted() runs
    // again with one already attached (defensive: prevents duplicate panels).
    const existingPanel = document.querySelector('#crit-main-layout > .comments-panel')
    if (existingPanel && !ctx._commentsPanel) {
      existingPanel.remove()
    }
    if (ctx._commentsPanel) {
      // Already created in this hook instance — nothing to do.
    } else {
    const commentsPanel = document.createElement('div')
    commentsPanel.id = 'commentsPanel'
    commentsPanel.className = 'comments-panel'
    commentsPanel.innerHTML = `
      <div class="comments-panel-header">
        <div class="comments-panel-header-row1">
          <div class="comments-panel-header-left">
            <span class="comments-panel-title">Comments</span>
            <span class="comments-panel-count-badge" id="commentsPanelCountBadge">0</span>
          </div>
          <div class="comments-panel-header-actions">
            <button class="comments-panel-close" title="Close comments panel" aria-label="Close comments panel">&#x2715;</button>
          </div>
        </div>
        <div class="comments-panel-header-row2">
          <div class="comments-filter-toggle crit-diff-mode-toggle" id="commentsFilterPill" role="radiogroup" aria-label="Filter comments">
            <button class="crit-toggle-btn crit-toggle-btn--active" data-filter="all" role="radio" aria-checked="true" tabindex="0">All <span class="filter-count">0</span></button>
            <button class="crit-toggle-btn" data-filter="open" role="radio" aria-checked="false" tabindex="-1">Open <span class="filter-count">0</span></button>
            <button class="crit-toggle-btn" data-filter="resolved" role="radio" aria-checked="false" tabindex="-1">Resolved <span class="filter-count">0</span></button>
          </div>
          <button class="comments-panel-expand-all" id="commentsPanelExpandAll">Expand all</button>
        </div>
      </div>
      <div class="comments-panel-body"></div>
    `
    // Response history sits between the header and the comment list.
    ctx._responseHistory = buildHistorySection()
    commentsPanel.insertBefore(ctx._responseHistory, commentsPanel.querySelector('.comments-panel-body'))
    renderHistory(ctx._responseHistory, ctx.responses)

    // Track active filter: 'all', 'open', 'resolved'
    ctx._commentsActiveFilter = 'all'

    commentsPanel.querySelector('.comments-panel-close').addEventListener('click', () => {
      setCommentsPanelOpen(ctx, false, true)
    })

    // Segmented pill filter (radiogroup with roving tabindex)
    const filterPill = commentsPanel.querySelector('#commentsFilterPill')
    function activateFilterBtn(btn, focus) {
      if (!btn) return
      const filter = btn.dataset.filter
      ctx._commentsActiveFilter = filter
      filterPill.querySelectorAll('.crit-toggle-btn').forEach(b => {
        const active = b === btn
        b.classList.toggle('crit-toggle-btn--active', active)
        b.setAttribute('aria-checked', active ? 'true' : 'false')
        b.setAttribute('tabindex', active ? '0' : '-1')
      })
      if (focus) btn.focus()
      renderCommentsPanel(ctx)
    }
    filterPill.addEventListener('click', (e) => {
      const btn = e.target.closest('.crit-toggle-btn')
      if (!btn) return
      activateFilterBtn(btn, false)
    })
    filterPill.addEventListener('keydown', (e) => {
      const btns = Array.from(filterPill.querySelectorAll('.crit-toggle-btn'))
      const currentIdx = btns.findIndex(b => b === document.activeElement)
      if (currentIdx === -1) return
      let nextIdx = null
      if (e.key === 'ArrowRight' || e.key === 'ArrowDown') {
        nextIdx = (currentIdx + 1) % btns.length
      } else if (e.key === 'ArrowLeft' || e.key === 'ArrowUp') {
        nextIdx = (currentIdx - 1 + btns.length) % btns.length
      } else if (e.key === 'Home') {
        nextIdx = 0
      } else if (e.key === 'End') {
        nextIdx = btns.length - 1
      } else {
        return
      }
      e.preventDefault()
      activateFilterBtn(btns[nextIdx], true)
    })

    // Expand all / Collapse all
    commentsPanel.querySelector('#commentsPanelExpandAll').addEventListener('click', () => {
      toggleExpandAllComments(ctx)
    })
    const mainLayout = document.getElementById('crit-main-layout')
    // Inject the comments-panel resize handle as a sibling immediately before
    // the panel — drag the handle to widen/narrow the panel.
    const commentsResizer = document.createElement('div')
    commentsResizer.id = 'commentsPanelResizer'
    commentsResizer.className = 'sidebar-resize-handle'
    commentsResizer.setAttribute('role', 'separator')
    commentsResizer.setAttribute('tabindex', '0')
    commentsResizer.setAttribute('aria-orientation', 'vertical')
    commentsResizer.setAttribute('aria-label', 'Resize comments panel')
    // A focusable separator needs a value (same attributes as crit's handles).
    commentsResizer.setAttribute('aria-valuenow', '50')
    commentsResizer.setAttribute('aria-valuemin', '0')
    commentsResizer.setAttribute('aria-valuemax', '100')
    mainLayout.appendChild(commentsResizer)
    mainLayout.appendChild(commentsPanel)
    ctx._commentsPanel = commentsPanel
    ctx._commentsPanelResizer = commentsResizer
    initSidebarWidths()
    }

    // Wire comment count as panel toggle. The button uses phx-click with
    // JS.dispatch("crit:toggle-comments", to: "#document-renderer") so this
    // listener survives LiveView DOM patches to the header.
    ctx.el.addEventListener('crit:toggle-comments', () => toggleCommentsPanel(ctx))

    // File-tree sidebar toggle (header-left). Animate user clicks only.
    const fileTreeToggle = document.getElementById('fileTreeToggle')
    if (fileTreeToggle) {
      fileTreeToggle.addEventListener('click', () => toggleFileTree(true))
    }

    // Show loading until server sends init
    ctx.el.innerHTML = '<div class="crit-loading">Loading comments…</div>'

    // Comment-affordance class (`.crit-no-comments`) is server-rendered on
    // the `.crit-page` wrapper (see review_live.html.heex), so the visual
    // suppression is always in sync with @can_comment? — no JS toggle, no
    // reliance on push_event delivery. The hook still receives policy_changed
    // so it can drop any open new-comment composers and re-render the document
    // (closing forms that CSS alone can't unwind for an actively-typing user).
    ctx.handleEvent("policy_changed", ({ can_comment }) => {
      const next = can_comment !== false
      const changed = ctx.canComment !== next
      ctx.canComment = next
      if (!next && ctx._selectionToolbar) ctx._selectionToolbar.hide()
      if (changed && ctx.md) {
        ctx.activeForms = ctx.activeForms.filter((f) => f.editingId)
        // Code views keep their Pierre options across renders: the gutter "+"
        // and tap-to-comment follow the new policy.
        refreshCodeViewOptions(ctx)
        render(ctx)
      }
    })

    ctx.handleEvent("init", async ({ comments, display_name, files, can_comment, is_admin, review_round, responses, can_respond }) => {
      // The code renderer and each document's fence grammars load before the
      // first build, so code and fences paint highlighted (crit does the
      // same while loading files). Both resolve (plain text) on failure.
      const initSeq = ctx._initSeq = (ctx._initSeq || 0) + 1
      // Publish the snapshot before yielding: LiveView can deliver comment
      // deltas and policy changes while the renderer is still loading.
      ctx.displayName = display_name || null
      ctx.comments = comments
      ctx.canComment = can_comment !== false
      ctx.isAdmin = is_admin === true
      ctx.canRespond = can_respond === true
      ctx.responses = Array.isArray(responses) ? responses : []
      renderHistory(ctx._responseHistory, ctx.responses)
      setFileHints(files)
      await loadPierre()
      await primeFences(ctx, (files || []).filter(f => !isCodeFile(f.path)).map(f => f.content))
      if (initSeq !== ctx._initSeq || ctx._destroyed) return
      // A reconnect re-mounts with the current round and its files. Switch
      // rounds only now, with the new files, so a form opened on the old
      // text while loading keeps the old round. Forms already open keep
      // theirs (stampRound) and are rejected if their lines are stale.
      if (Number.isInteger(review_round)) ctx.reviewRound = review_round

      if (files && files.length > 1) {
        ctx.multiFile = true
        ctx.files = files.map(f => {
          const orphaned = f.status === 'removed'
          const generated = f.generated === true
          return {
            path: f.path,
            content: f.content,
            position: f.position,
            fileType: isCodeFile(f.path) ? 'code' : 'markdown',
            // Code files render through Pierre (renderCodeBody), not blocks.
            lineBlocks: orphaned || isCodeFile(f.path) ? [] : buildLineBlocks(md, f.content),
            comments: ctx.comments.filter(c => c.file_path === f.path),
            collapsed: orphaned || generated,
            viewed: false,
            generated,
            status: f.status || 'modified',
            orphaned,
          }
        }).sort(fileSortComparator)
        restoreViewedState(ctx)
      } else if (files && files.length === 1) {
        const f = files[0]
        ctx.rawContent = f.content
        ctx.singleFilePath = f.path
        ctx.lineBlocks = isCodeFile(f.path) ? [] : buildLineBlocks(md, f.content)
        // Rebuild TOC with actual content (mount ran before content arrived).
        // ctx.rebuildToc updates the items used by scroll spy and re-runs
        // the auto-open heuristic now that we know there are headings.
        ctx.rebuildToc(f.content)
      }

      render(ctx)
      if (ctx.multiFile) restoreFileTreeCollapsed()
      else syncSidebarToggleVisibility(ctx)
      restoreDrafts(ctx)
      if (ctx._commentsPanel?.classList.contains('comments-panel-open')) {
        renderCommentsPanel(ctx)
      }
      // A LiveView reconnect sends init again. Only the first one follows the
      // URL hash, so a reconnect doesn't jump back to a copied comment link.
      if (!ctx._hashHandled) {
        ctx._hashHandled = true
        scrollToHashHeading()
      }
    })

    ctx.handleEvent("display_name_updated", (data) => preservingReplyFocus(() => {
      ctx.displayName = data.display_name
      const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
      fetch("/set-name", {
        method: "POST",
        headers: {"Content-Type": "application/json", "x-csrf-token": csrfToken},
        body: JSON.stringify({name: data.display_name})
      }).catch(() => {})
      render(ctx)
    }))

    // ===== Delta comment sync handlers =====

    ctx.handleEvent("comment_added", ({ comment }) => preservingReplyFocus(() => {
      ctx.comments.push(comment)
      if (ctx.multiFile) {
        const f = ctx.files.find(fl => fl.path === comment.file_path)
        if (f) f.comments.push(comment)
      }
      insertInlineComment(ctx, comment)
      updateCommentCount(ctx)
      updateTreeBadge(ctx, comment.file_path)
      rerenderPanel(ctx)
      syncPrimaryLabels(document, hasPendingComments(ctx.comments))
    }))

    ctx.handleEvent("comment_updated", ({ id, body, updated_at }) => preservingReplyFocus(() => {
      const comment = ctx.comments.find(c => c.id === id)
      if (!comment) return
      comment.body = body
      comment.updated_at = updated_at
      const card = ctx.el.querySelector(`.comment-card[data-comment-id="${id}"]`)
      if (card) {
        const bodyEl = card.querySelector('.comment-body')
        if (bodyEl) renderMarkdown(bodyEl, body, commentMarkdownEnv(comment, ctx))
      }
      rerenderPanel(ctx)
    }))

    ctx.handleEvent("comment_deleted", ({ id }) => preservingReplyFocus(() => {
      const comment = ctx.comments.find(c => c.id === id)
      if (!comment) return
      ctx.comments = ctx.comments.filter(c => c.id !== id)
      ctx.activeReplyForms.delete(id)
      if (ctx.multiFile) {
        const f = ctx.files.find(fl => fl.path === comment.file_path)
        if (f) f.comments = f.comments.filter(c => c.id !== id)
      }
      removeInlineComment(ctx, comment)
      updateCommentCount(ctx)
      updateTreeBadge(ctx, comment.file_path)
      rerenderPanel(ctx)
      syncPrimaryLabels(document, hasPendingComments(ctx.comments))
    }))

    ctx.handleEvent("comment_resolved", ({ id, resolved }) => preservingReplyFocus(() => {
      const comment = ctx.comments.find(c => c.id === id)
      if (!comment) return
      comment.resolved = resolved
      // Re-render just this comment inline (resolved/unresolved have different
      // renderers). In a code file the thread is a Pierre annotation, rebuilt
      // with the file's annotations (hide-resolved drops it there).
      const codeView = comment.scope !== 'file' && codeViewForComment(ctx, comment)
      if (codeView) {
        if (isOutdatedLineComment(comment, codeView.lineTotal)) render(ctx)
        else refreshCodeFile(ctx, codeView.path)
      } else {
        const block = ctx.el.querySelector(`.comment-block:has(> .comment-card[data-comment-id="${id}"])`)
        if (block) {
          const newEl = createCommentElement(comment, ctx)
          block.replaceWith(newEl)
        }
      }
      applyHideResolved(ctx)
      updateCommentCount(ctx)
      updateTreeBadge(ctx, comment.file_path)
      rerenderPanel(ctx)
    }))

    ctx.handleEvent("reply_added", ({ parent_id, reply }) => preservingReplyFocus(() => {
      const comment = ctx.comments.find(c => c.id === parent_id)
      if (!comment) return
      if (!comment.replies) comment.replies = []
      comment.replies.push(reply)
      const card = ctx.el.querySelector(`.comment-card[data-comment-id="${parent_id}"]`)
      if (card) {
        let repliesContainer = card.querySelector('.comment-replies')
        if (repliesContainer) {
          repliesContainer.replaceWith(renderReplyList(comment, ctx))
        } else {
          const replyInput = card.querySelector('.reply-form')
          if (replyInput) {
            card.insertBefore(renderReplyList(comment, ctx), replyInput)
          } else {
            card.appendChild(renderReplyList(comment, ctx))
          }
        }
      }
      rerenderPanel(ctx)
    }))

    ctx.handleEvent("reply_updated", ({ parent_id, id, body }) => preservingReplyFocus(() => {
      const comment = ctx.comments.find(c => c.id === parent_id)
      if (!comment) return
      const reply = comment.replies && comment.replies.find(r => r.id === id)
      if (!reply) return
      reply.body = body
      const replyEl = ctx.el.querySelector(`.comment-reply[data-reply-id="${id}"]`)
      if (replyEl) {
        const bodyEl = replyEl.querySelector('.reply-body')
        if (bodyEl) {
          bodyEl.dataset.rawBody = body
          renderMarkdown(bodyEl, body)
        }
      }
      rerenderPanel(ctx)
    }))

    ctx.handleEvent("reply_deleted", ({ parent_id, id }) => preservingReplyFocus(() => {
      const comment = ctx.comments.find(c => c.id === parent_id)
      if (!comment) return
      comment.replies = (comment.replies || []).filter(r => r.id !== id)
      const replyEl = ctx.el.querySelector(`.comment-reply[data-reply-id="${id}"]`)
      if (replyEl) replyEl.remove()
      rerenderPanel(ctx)
    }))

    ctx.handleEvent("display_name_changed", ({ identity, name }) => preservingReplyFocus(() => {
      for (const c of ctx.comments) {
        if (c.author_identity === identity) c.author_display_name = name
        for (const r of (c.replies || [])) {
          if (r.author_identity === identity) r.author_display_name = name
        }
      }
      // Display name changes are rare — full re-render is acceptable
      render(ctx)
      rerenderPanel(ctx)
    }))

    // Full sync escape hatch (reconnect, noop_refresh)
    ctx.handleEvent("comments_full_sync", ({ comments }) => preservingReplyFocus(() => {
      ctx.comments = comments
      const ids = new Set(comments.map(c => c.id))
      for (const id of ctx.activeReplyForms.keys()) {
        if (!ids.has(id)) ctx.activeReplyForms.delete(id)
      }
      if (ctx.multiFile) {
        for (const f of ctx.files) {
          f.comments = comments.filter(c => c.file_path === f.path)
        }
      }
      render(ctx)
      rerenderPanel(ctx)
      syncPrimaryLabels(document, hasPendingComments(ctx.comments))
    }))

    // A response was submitted (by anyone). Its comments replace the
    // submitter's drafts, or appear for the first time for everyone else.
    ctx.handleEvent("response_submitted", ({ response, comments }) => preservingReplyFocus(() => {
      ctx.comments = upsertComments(ctx.comments, comments)
      if (ctx.multiFile) {
        for (const f of ctx.files) {
          f.comments = ctx.comments.filter(c => c.file_path === f.path)
        }
      }
      ctx.responses = appendResponse(ctx.responses, response)
      renderHistory(ctx._responseHistory, ctx.responses, response && response.id)
      render(ctx)
      rerenderPanel(ctx)
      syncPrimaryLabels(document, hasPendingComments(ctx.comments))
    }))

    ctx.handleEvent("round_diff_updated", async ({ enabled, snapshots }) => {
      const seq = ctx._roundDiffSeq = (ctx._roundDiffSeq || 0) + 1
      // The previous round's fences highlight like the current ones.
      await primeFences(ctx, Object.entries(snapshots || {}).filter(([path]) => !isCodeFile(path)).map(([, content]) => content))
      if (seq !== ctx._roundDiffSeq || ctx._destroyed) return
      ctx.showRoundDiff = enabled
      ctx.prevRoundSnapshots = snapshots || {}
      render(ctx)
    })

    ctx.handleEvent("diff_mode_updated", ({ mode }) => {
      ctx.diffMode = mode
      if (ctx.showRoundDiff) {
        render(ctx)
      }
    })

    // ===== Select-to-Comment helper =====
    // Selection alone never opens the form — copying text stays unhindered.
    // The user presses `c` after selecting, or clicks Comment on the selection
    // toolbar, to comment on the selection.

    // Resolves a selection into the form `c` would open, without touching the
    // selection: { form, range } with openForm's arguments and a live Range
    // over the selected text, or null when the selection is not commentable.
    const resolveSelectionComment = (selection) => {
      // A selection inside a code file lives in Pierre's shadow root; only its
      // composed range knows the lines (crit-pierre-dom.js).
      const code = pierreDOM.pierreSelectionForComment(selection)
      if (code) {
        return {
          range: code.range,
          form: {
            filePath: code.filePath,
            afterBlockIndex: null,
            startLine: code.startLine,
            endLine: code.endLine,
            editingId: null,
            quote: code.quote,
            quoteOffset: code.quoteOffset,
          },
        }
      }
      const range = getLineRangeFromSelection(selection)
      if (!range) return null

      let quote = null
      let quoteOffset = null
      try {
        let selectedText = selection.toString().trim()
        if (selectedText) {
          // Blocks overlapping the line range, ordered by the first selected
          // line they hold, then document order. One pass over the blocks:
          // this runs on every mouse selection (selection toolbar).
          const blocks = []
          ctx.el.querySelectorAll('.line-block[data-file-path]').forEach(function(el, index) {
            if (el.dataset.filePath !== range.filePath) return
            const s = parseInt(el.dataset.startLine), endLn = parseInt(el.dataset.endLine)
            if (s <= range.endLine && endLn >= range.startLine) {
              blocks.push({ el: el, first: Math.max(s, range.startLine), index: index })
            }
          })
          blocks.sort((a, b) => a.first - b.first || a.index - b.index)
          let fullText = ''
          const contentEls = []
          blocks.forEach(function(block) {
            block.el.querySelectorAll('.line-content').forEach(function(content) {
              if (contentEls.indexOf(content) === -1) {
                fullText += (fullText ? '\n' : '') + content.textContent.trim()
                contentEls.push(content)
              }
            })
          })
          const normalizedSelected = selectedText.replace(/\s+/g, ' ')
          const normalizedFull = fullText.trim().replace(/\s+/g, ' ')
          if (normalizedSelected !== normalizedFull && selectedText.length <= 300) {
            quote = selectedText

            try {
              const selectedRange = selection.getRangeAt(0)
              const startContainer = selectedRange.startContainer
              const startOffset = selectedRange.startOffset
              let charsBefore = 0
              let foundElement = false

              for (let contentIndex = 0; contentIndex < contentEls.length; contentIndex++) {
                if (contentIndex > 0) charsBefore++
                if (contentEls[contentIndex].contains(startContainer)) {
                  const walker = document.createTreeWalker(contentEls[contentIndex], NodeFilter.SHOW_TEXT)
                  let textNode
                  while ((textNode = walker.nextNode())) {
                    if (textNode === startContainer) {
                      charsBefore += startOffset
                      break
                    }
                    charsBefore += textNode.textContent.length
                  }
                  foundElement = true
                  break
                }
                charsBefore += contentEls[contentIndex].textContent.length
              }

              if (foundElement) {
                const rawText = contentEls.map(element => element.textContent).join(' ')
                quoteOffset = rawText.slice(0, charsBefore).replace(/\s+/g, ' ').trimStart().length
              }
            } catch (_) { /* offset is a nice-to-have */ }
          }
        }
      } catch (_) { /* quote is a nice-to-have, don't break form opening */ }

      return {
        range: selection.getRangeAt(0),
        form: {
          filePath: range.filePath,
          afterBlockIndex: range.afterBlockIndex,
          startLine: range.startLine,
          endLine: range.endLine,
          editingId: null,
          quote: quote,
          quoteOffset: quoteOffset,
        },
      }
    }

    // Returns true if a form was opened from an active selection.
    const tryOpenFormFromSelection = () => {
      const selection = window.getSelection()
      const resolved = resolveSelectionComment(selection)
      if (!resolved) return false
      selection.removeAllRanges()
      openForm(ctx, resolved.form)
      return true
    }
    ctx._tryOpenFormFromSelection = tryOpenFormFromSelection

    // ===== Selection toolbar =====
    // A Comment button above a mouse selection that `c` could comment on, then
    // one button per pinned comment template. It opens nothing by itself, so
    // selecting to copy or to read stays as it was. Settings > Selection
    // toolbar places it or turns it off. It lives in <body>, outside ctx.el,
    // which every render empties.
    const toolbarPlacement = () => getSetting('selectionToolbar', selectionToolbar.DEFAULT_PLACEMENT)
    // Off was a position before it became the "Enable selection toolbar" switch.
    if (toolbarPlacement() === 'off') {
      setSetting('selectionToolbarEnabled', false)
      setSetting('selectionToolbar', selectionToolbar.DEFAULT_PLACEMENT)
    }

    // A pinned template, or its shortcut, comments the resolved selection in
    // one step, as `c` then typing the template would. No form opens, and the
    // drafts of open forms on the same lines stay untouched.
    const submitTemplate = (form, text) => {
      pushCommentMutation(ctx, "add_comment", newCommentPayload(text, form, ctx, primaryMode(ctx.canRespond)), {
        onSuccess: () => render(ctx),
      })
    }

    ctx._selectionToolbar = selectionToolbar.create({
      label: 'Comment',
      ariaLabel: 'Comment on selection',
      icon: ADD_ICON,
      shortcut: () => getBinding('comment'),
      topBoundary: selectionToolbarTopBoundary,
      shadowRoots: () => Array.from(document.querySelectorAll('diffs-container')).map((host) => host.shadowRoot).filter(Boolean),
      enabled: () => ctx.canComment !== false && getSetting('selectionToolbarEnabled', true) !== false,
      placement: toolbarPlacement,
      buttonStyle: () => getSetting('selectionToolbarButtonStyle', 'both'),
      showShortcuts: () => getSetting('selectionToolbarShortcuts', true) !== false,
      pinned: () => getSetting('selectionToolbarTemplates', true) !== false ? commentTemplates.getPinnedTemplates() : [],
      resolve: (selection) => {
        const resolved = resolveSelectionComment(selection)
        return resolved && { range: resolved.range, data: resolved.form }
      },
      onComment: (form) => {
        // The form resolved when the bar appeared: Pierre may have replaced
        // the selected nodes since, but the lines and the quote still hold.
        window.getSelection()?.removeAllRanges()
        openForm(ctx, form)
      },
      onPinned: (form, item) => {
        window.getSelection()?.removeAllRanges()
        submitTemplate(form, item.text)
      },
    })

    // A template's own shortcut comments the current selection with it, mouse
    // or keyboard selection alike, as `c` opens the form there. Without a
    // commentable selection the key goes on to the page's keymap.
    const handleTemplateShortcut = (e) => {
      if (ctx.canComment === false) return false
      const item = commentTemplates.findByShortcut(eventToBinding(e))
      if (!item) return false
      const selection = window.getSelection()
      const resolved = selection ? resolveSelectionComment(selection) : null
      if (!resolved) return false
      e.preventDefault()
      selection.removeAllRanges()
      submitTemplate(resolved.form, item.text)
      return true
    }

    ctx._keydownHandler = (e) => {
      const tag = e.target.tagName
      if (tag === 'TEXTAREA' || tag === 'INPUT' || tag === 'SELECT' || e.target.isContentEditable) {
        // Textarea keydown is handled by per-form handlers with stopPropagation
        return
      }
      const interactive = e.target.closest?.(
        'button, a[href], summary, [role="button"], [role="link"], [role="radio"], [role="checkbox"], [role="switch"], [role="tab"], [role="menuitem"], [role="option"], [role="slider"]'
      )
      // Settings panel (shortcuts tab via ?)
      if (e.key === '?') {
        e.preventDefault()
        if (ctx._settings.isOpen()) ctx._settings.close()
        else ctx._settings.open('shortcuts')
        return
      }
      if (ctx._settings.isOpen()) {
        if (e.key === 'Escape') {
          e.preventDefault()
          ctx._settings.close()
        }
        return
      }
      // Preserve keys with native widget semantics while still allowing
      // letter shortcuts after a toolbar button was clicked and retained focus.
      if (interactive && [' ', 'Enter', 'ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'Home', 'End'].includes(e.key)) return

      if (handleTemplateShortcut(e)) return
      const shortcutAction = actionForEvent(e, 'files')
      if (!shortcutAction && (e.metaKey || e.ctrlKey || e.altKey)) return

      // Comments panel toggle
      if (shortcutAction === 'toggle_comments') {
        e.preventDefault()
        toggleCommentsPanel(ctx)
        return
      }

      // File-tree sidebar toggle (parity with crit `b`)
      if (shortcutAction === 'toggle_file_tree') {
        const treeBtn = document.getElementById('fileTreeToggle')
        // CSS hides the button on mobile; inline style covers single-file.
        // Read computed display so `b` no-ops when the control is unavailable.
        if (!treeBtn || getComputedStyle(treeBtn).display === 'none') return
        e.preventDefault()
        treeBtn.click()
        return
      }

      // Hide resolved toggle
      if (shortcutAction === 'toggle_resolved') {
        e.preventDefault()
        const current = isHideResolved(ctx)
        setHideResolved(ctx, !current)
        // Sync settings pane toggle if open
        const toggle = document.getElementById('hideResolvedToggle')
        if (toggle) toggle.checked = !current
        return
      }

      // Comment navigation
      if (shortcutAction === 'previous_comment') { e.preventDefault(); navigateToComment(ctx, -1); return }
      if (shortcutAction === 'next_comment') { e.preventDefault(); navigateToComment(ctx, 1); return }

      // Review diff navigation
      if (shortcutAction === 'previous_change') { e.preventDefault(); navigateToChange(ctx, -1); return }
      if (shortcutAction === 'next_change') { e.preventDefault(); navigateToChange(ctx, 1); return }

      // Review comment form
      if (shortcutAction === 'general_comment') {
        e.preventDefault()
        openReviewCommentForm(ctx)
        return
      }

      const rows = navRows(ctx)
      const rowCount = rows.length

      // Own comment ending on the focused row (e / d shortcuts).
      const ownCommentOnFocusedRow = () => {
        const row = rows[ctx.focusedBlockIndex]
        if (!row) return null
        return ctx.comments.find(c =>
          isOwnComment(c, ctx) &&
          c.end_line >= row.startLine && c.end_line <= row.endLine &&
          sameFile(ctx, c.file_path, row.filePath)
        ) || null
      }

      switch (shortcutAction || e.key) {
        case 'next_block': {
          e.preventDefault()
          if (rowCount === 0) break
          const next = ctx.focusedBlockIndex < rowCount - 1 ? ctx.focusedBlockIndex + 1 : 0
          focusBlock(ctx, next, rows)
          if (ctx.visualMode) extendVisualSelection(ctx)
          break
        }
        case 'previous_block': {
          e.preventDefault()
          if (rowCount === 0) break
          const prev = ctx.focusedBlockIndex > 0 ? ctx.focusedBlockIndex - 1 : rowCount - 1
          focusBlock(ctx, prev, rows)
          if (ctx.visualMode) extendVisualSelection(ctx)
          break
        }
        case 'visual_mode': {
          e.preventDefault()
          if (ctx.visualMode) {
            exitVisualMode(ctx, true)
          } else {
            enterVisualMode(ctx)
          }
          break
        }
        case 'comment': {
          e.preventDefault()
          // Visual mode: comment on the active selection.
          if (ctx.visualMode && ctx.selectionStart !== null && ctx.selectionEnd !== null) {
            const fp = ctx.visualMode.filePath
            const startLine = ctx.selectionStart
            const endLine = ctx.selectionEnd
            // Document forms sit after the last selected block; code forms
            // after their end line.
            let afterBlockIndex = null
            if (!ctx.visualMode.code) {
              const lineBlocks = fp && ctx.multiFile
                ? (ctx.files.find(f => f.path === fp)?.lineBlocks || [])
                : ctx.lineBlocks
              afterBlockIndex = -1
              for (let i = 0; i < lineBlocks.length; i++) {
                if (lineBlocks[i].startLine >= startLine && lineBlocks[i].endLine <= endLine) afterBlockIndex = i
              }
              if (afterBlockIndex < 0) break
            }
            ctx.visualMode = null
            document.body.classList.remove('visual-mode')
            hideCodeSelection(ctx)
            openForm(ctx, { afterBlockIndex, startLine, endLine, editingId: null, filePath: fp })
            break
          }
          // If text is selected, comment on the selection (with quote).
          // Otherwise fall back to the focused row.
          if (ctx._tryOpenFormFromSelection && ctx._tryOpenFormFromSelection()) break
          const row = rows[ctx.focusedBlockIndex]
          if (!row) break
          openForm(ctx, {
            afterBlockIndex: row.code ? null : row.blockIndex,
            startLine: row.startLine,
            endLine: row.endLine,
            editingId: null,
            filePath: row.filePath || null,
          })
          break
        }
        case 'edit_comment': {
          e.preventDefault()
          const comment = ownCommentOnFocusedRow()
          if (!comment) break
          addForm(ctx, {
            afterBlockIndex: null,
            startLine: comment.start_line,
            endLine: comment.end_line,
            editingId: comment.id,
            filePath: comment.file_path || null,
          })
          render(ctx)
          break
        }
        case 'delete_comment': {
          e.preventDefault()
          const comment = ownCommentOnFocusedRow()
          if (comment) pushCommentMutation(ctx, 'delete_comment', { id: comment.id })
          break
        }
        case 'toggle_viewed':
        case 'toggle_collapse': {
          // Holding the key would flip the file on every repeat.
          if (e.repeat || !ctx.multiFile) break
          const filePath = fileForFileShortcut(ctx)
          if (!filePath) break
          e.preventDefault()
          toggleFileFromShortcut(ctx, filePath, shortcutAction === 'toggle_viewed')
          break
        }
        case 'toggle_toc': {
          e.preventDefault()
          const tocToggle = document.getElementById('crit-toc-toggle')
          if (tocToggle) tocToggle.click()
          break
        }
        case 'Escape': {
          e.preventDefault()
          if (ctx.activeForms.length > 0) {
            const top = ctx.activeForms[ctx.activeForms.length - 1]
            if (confirmDiscardIfDirty(top)) cancelComment(top, ctx)
          } else if (ctx.visualMode) {
            exitVisualMode(ctx, true)
          } else if (ctx.focusedBlockIndex >= 0) {
            clearFocus(ctx)
          }
          break
        }
      }
    }
    document.addEventListener('keydown', ctx._keydownHandler)
  },

  disconnected() {
    this.el.dataset.connectionState = 'disconnected'
    window.dispatchEvent(new CustomEvent('crit:liveview-disconnected'))
  },

  reconnected() {
    this.el.dataset.connectionState = 'connected'
    window.dispatchEvent(new CustomEvent('crit:liveview-connected'))
  },

  destroyed() {
    this._destroyed = true
    document.body.classList.remove("dragging")
    if (this._stopWatchingCode) this._stopWatchingCode()
    if (this._stopWatchingRenders) this._stopWatchingRenders()
    if (this._renderAnchorHandler) this.el.removeEventListener('crit:render-anchor', this._renderAnchorHandler)
    if (this._renderedQuotesHandler) this.el.removeEventListener('crit:rendered', this._renderedQuotesHandler)
    if (this._stopRendererUpdates) this._stopRendererUpdates()
    if (this._themeHandler) {
      window.removeEventListener('phx:set-theme', this._themeHandler)
      if (this._systemThemeQuery) this._systemThemeQuery.removeEventListener('change', this._systemThemeHandler)
    }
    if (this._storageThemeHandler) window.removeEventListener('storage', this._storageThemeHandler)
    if (this._codeViews) {
      for (const view of this._codeViews.values()) view.destroy()
      this._codeViews.clear()
    }
    this._codeSelectionView = null
    // Drop any visual-mode state so a remount starts clean.
    this.visualMode = null
    this.selectionStart = null
    this.selectionEnd = null
    document.body.classList.remove('visual-mode')
    diagramOverlay.close()
    if (this._scrollHandler) {
      window.removeEventListener("scroll", this._scrollHandler)
    }
    if (this._keydownHandler) {
      document.removeEventListener("keydown", this._keydownHandler)
    }
    if (this._selectionToolbar) this._selectionToolbar.destroy()
    if (this._resizeHandler) {
      window.removeEventListener("resize", this._resizeHandler)
    }
    // Tear down the shared settings panel (removes its listeners)
    if (this._settings) this._settings.destroy()
    // Defensive: clear any pending tracked timeouts so callbacks don't fire
    // against a torn-down hook (and detached DOM nodes).
    if (this._timers) {
      for (const id of this._timers) clearTimeout(id)
      this._timers.clear()
    }
    if (this._commentsPanel) {
      this._commentsPanel.remove()
      this._commentsPanel = null
    }
    if (this._commentsPanelResizer) {
      this._commentsPanelResizer.remove()
      this._commentsPanelResizer = null
    }
  },
}
