// Shared settings overlay — used by BOTH files mode (document-renderer.js) and
// preview mode (preview-mode.js). Extracted so the gear/overlay stop being
// document-renderer-only (the overlay was inert in preview because that hook
// never mounts).
//
// Like comments-panel.js, this module is PURE: it queries the server-rendered
// overlay shell (#settingsOverlay + tabs + empty panes, which live in
// review_live.html.heex and are shared by both modes) and is driven entirely by
// a per-mode `adapter`. All settings state is client-side (theme/width =
// localStorage, hide-resolved = localStorage) — there is no server state, which
// is why this is a JS module and not a LiveComponent.
//
// Theme is universal: clicking a theme pill dispatches the same `phx:set-theme`
// CustomEvent that app.js's setTheme() listens for. Per-mode differences are
// pure data on the adapter: preview drops Content-Width, supplies its own
// shortcut list, and (for now) omits Hide-resolved.

import {
  eventToBinding,
  findConflict,
  getBinding,
  groupsForMode,
  isCustomized,
  isReservedBinding,
  resetAll,
  setBinding,
} from "./shortcut-registry"
import { loadPalettes, palettePair } from "./pierre-runtime"
import { getSetting, setSetting } from "./review-settings"

const THEME_ICONS = {
  system: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" fill="currentColor"><path fill-rule="evenodd" d="M2 4.25A2.25 2.25 0 0 1 4.25 2h7.5A2.25 2.25 0 0 1 14 4.25v5.5A2.25 2.25 0 0 1 11.75 12h-1.312c.1.128.21.248.328.36a.75.75 0 0 1 .234.545v.345a.75.75 0 0 1-.75.75h-4.5a.75.75 0 0 1-.75-.75v-.345a.75.75 0 0 1 .234-.545c.118-.111.228-.232.328-.36H4.25A2.25 2.25 0 0 1 2 9.75v-5.5Zm2.25-.75a.75.75 0 0 0-.75.75v4.5c0 .414.336.75.75.75h7.5a.75.75 0 0 0 .75-.75v-4.5a.75.75 0 0 0-.75-.75h-7.5Z" clip-rule="evenodd"/></svg>',
  light: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" fill="currentColor"><path d="M8 1a.75.75 0 0 1 .75.75v1.5a.75.75 0 0 1-1.5 0v-1.5A.75.75 0 0 1 8 1ZM10.5 8a2.5 2.5 0 1 1-5 0 2.5 2.5 0 0 1 5 0ZM12.95 4.11a.75.75 0 1 0-1.06-1.06l-1.062 1.06a.75.75 0 0 0 1.061 1.062l1.06-1.061ZM15 8a.75.75 0 0 1-.75.75h-1.5a.75.75 0 0 1 0-1.5h1.5A.75.75 0 0 1 15 8ZM11.89 12.95a.75.75 0 0 0 1.06-1.06l-1.06-1.062a.75.75 0 0 0-1.062 1.061l1.061 1.06ZM8 12a.75.75 0 0 1 .75.75v1.5a.75.75 0 0 1-1.5 0v-1.5A.75.75 0 0 1 8 12ZM5.172 11.89a.75.75 0 0 0-1.061-1.062L3.05 11.89a.75.75 0 1 0 1.06 1.06l1.06-1.06ZM4 8a.75.75 0 0 1-.75.75h-1.5a.75.75 0 0 1 0-1.5h1.5A.75.75 0 0 1 4 8ZM4.11 5.172A.75.75 0 0 0 5.173 4.11L4.11 3.05a.75.75 0 1 0-1.06 1.06l1.06 1.06Z"/></svg>',
  dark: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" fill="currentColor"><path d="M14.438 10.148c.19-.425-.321-.787-.748-.601A5.5 5.5 0 0 1 6.453 2.31c.186-.427-.176-.938-.6-.748a6.501 6.501 0 1 0 8.585 8.586Z"/></svg>',
}

const CODE_FONT_STORAGE_KEY = 'crit:code-font'
const MAX_CODE_FONT_LENGTH = 256
const CODE_FONT_PRESETS = [
  { id: 'default', label: 'Default (JetBrains Mono)', stack: '' },
  { id: 'system', label: 'System monospace', stack: 'ui-monospace, SFMono-Regular, Menlo, Consolas, monospace' },
]

function sanitizeCodeFont(value) {
  const font = String(value ?? '').trim()
  if (!font) return ''
  if (font.length > MAX_CODE_FONT_LENGTH || /[;{}<>@]/.test(font)) return ''
  if (/url\s*\(/i.test(font) || /expression\s*\(/i.test(font)) return ''
  if (typeof CSS !== 'undefined' && CSS.supports && !CSS.supports('font-family', font)) return ''
  return font
}

function readCodeFont() {
  try { return localStorage.getItem(CODE_FONT_STORAGE_KEY) || '' } catch (_) { return '' }
}

function applyCodeFont(value) {
  const font = sanitizeCodeFont(value)
  if (font) document.documentElement.style.setProperty('--crit-font-code', font)
  else document.documentElement.style.removeProperty('--crit-font-code')
  return font
}

function setCodeFont(value) {
  const font = applyCodeFont(value)
  try { localStorage.setItem(CODE_FONT_STORAGE_KEY, font) } catch (_) {}
  return font
}

function showError(message) {
  let host = document.querySelector('.mini-toast-host')
  if (!host) {
    host = document.createElement('div')
    host.className = 'mini-toast-host'
    host.setAttribute('aria-live', 'assertive')
    document.body.appendChild(host)
  }
  const toast = document.createElement('div')
  toast.className = 'mini-toast mini-toast--error'
  toast.setAttribute('role', 'alert')
  toast.textContent = message
  host.appendChild(toast)
  requestAnimationFrame(() => toast.classList.add('mini-toast-visible'))
  setTimeout(() => {
    toast.addEventListener('transitionend', () => toast.remove(), { once: true })
    toast.classList.remove('mini-toast-visible')
  }, 3000)
}

function cap(s) {
  return s.charAt(0).toUpperCase() + s.slice(1)
}

function escapeHtml(value) {
  return String(value ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

function updatePillIndicator(indicatorId, values, current) {
  const indicator = document.getElementById(indicatorId)
  if (!indicator) return
  const idx = values.indexOf(current)
  if (idx >= 0) {
    indicator.style.left = (idx * (100 / values.length)) + '%'
    indicator.style.width = (100 / values.length) + '%'
  }
}

// Code renderer and theme rows (crit: crit-settings-panes.js renderer selects).
// Files mode shows every setting that applies to a file review; the diff-only
// ones (inline diff, change indicators, unchanged context) have no surface in
// crit-web. Preview mode has no code view: only the theme choice applies,
// as in crit's live mode.
function rendererRows(mode, palettes) {
  const pair = palettePair()
  const themes = type => palettes.filter(p => p.type === type)
    .map(p => ({ id: p.id, name: p.displayName }))
    .sort((a, b) => a.name.localeCompare(b.name))
  const rows = [
    { key: 'lineNumbers', label: 'Line numbers', value: getSetting('lineNumbers', 'on'), options: [{ id: 'on', name: 'On' }, { id: 'off', name: 'Off' }] },
    { key: 'lightPalette', label: 'Light theme (UI + code)', value: pair.light, options: themes('light') },
    { key: 'darkPalette', label: 'Dark theme (UI + code)', value: pair.dark, options: themes('dark'), themePreview: true },
    { key: 'boostContrast', label: 'Syntax contrast', value: getSetting('boostContrast', 'off'), options: [{ id: 'off', name: 'Theme default' }, { id: 'on', name: 'Increased' }] },
    { key: 'codeOverflow', label: 'Long code lines', value: getSetting('codeOverflow', 'scroll'), options: [{ id: 'scroll', name: 'Horizontal scrolling' }, { id: 'wrap', name: 'Wrap lines' }] },
  ]
  if (mode !== 'files') return rows.filter(r => r.key === 'lightPalette' || r.key === 'darkPalette').map(r => ({ ...r, themePreview: false }))
  return rows
}

// createSettingsPanel(adapter) wires the shared overlay shell and returns a
// handle. adapter:
//   showWidth: bool, readWidth(): string, applyWidth(choice)          (files)
//   showHideResolved: bool, readHideResolved(): bool, setHideResolved(v) (files)
//   shortcutMode: "files" | "preview"
//   rendererSettings: "files" | "preview", changeRendererSetting(key, value)
//     → Promise (pierre-runtime.js changeRendererSetting)
// Theme + About are universal and need no adapter input.
export function createSettingsPanel(adapter) {
  const overlay = document.getElementById('settingsOverlay')
  const toggle = document.getElementById('settingsToggle')
  if (!overlay) {
    return { open() {}, close() {}, toggle() {}, isOpen: () => false, destroy() {} }
  }

  let panelOpen = false
  let panelTab = 'settings'
  const listeners = []
  const on = (el, ev, fn) => {
    if (!el) return
    el.addEventListener(ev, fn)
    listeners.push([el, ev, fn])
  }

  if (adapter.shortcutMode === 'files') applyCodeFont(readCodeFont())

  function switchHtml(id, ariaLabel, checked) {
    return '<label class="comments-panel-switch"><input type="checkbox" id="' + id + '" aria-label="' + escapeHtml(ariaLabel) + '"' +
      (checked ? ' checked' : '') + '><span class="comments-panel-switch-track"><span class="comments-panel-switch-thumb"></span></span></label>'
  }

  // "One-click comments beside Comment · 2 in the toolbar" for Hide comment templates.
  function toolbarTemplatesHint() {
    return 'One-click comments beside Comment · ' + adapter.commentTemplates.getPinnedTemplates().length + ' in the toolbar'
  }

  // While the Comment templates tab changes templates, keep the count of
  // Settings and the Shortcuts list current.
  if (adapter.commentTemplates) {
    adapter.commentTemplates.onChange(function() {
      const count = document.getElementById('toolbarTemplatesCount')
      if (count) count.textContent = toolbarTemplatesHint()
      const shortcuts = document.getElementById('shortcutsPane')
      if (panelOpen && shortcuts && !shortcuts.querySelector('.is-capturing')) renderShortcutsPane()
    })
  }

  // Theme lists come from the vendored palettes.js, loaded once per page.
  let palettes = null
  if (adapter.rendererSettings) {
    loadPalettes().then(list => {
      palettes = list
      if (panelOpen && panelTab === 'settings') renderSettingsPane()
    })
  }

  function renderSettingsPane() {
    const pane = document.getElementById('settingsPane')
    if (!pane) return

    const currentTheme = localStorage.getItem('phx:theme') || 'system'

    let html = '<div class="settings-section-label">Display</div>'
    html += '<div class="settings-display-group">'

    // Theme row (universal)
    html += '<div class="settings-display-row">'
    html += '<span class="settings-display-label">Theme</span>'
    html += '<div class="settings-pill settings-pill--theme" id="settingsThemePill" role="group" aria-label="Theme">'
    html += '<div class="settings-pill-indicator" id="settingsThemeIndicator"></div>'
    ;['system', 'light', 'dark'].forEach(function(theme) {
      const active = theme === currentTheme ? ' active' : ''
      html += '<button class="settings-pill-btn' + active + '" data-settings-theme="' + theme + '" aria-pressed="' + (theme === currentTheme) + '" title="' + cap(theme) + ' theme">' + THEME_ICONS[theme] + '</button>'
    })
    html += '</div></div>'

    // The hosted viewer cannot discover browser-local fonts without a
    // permission-gated API, so keep the portable presets plus Custom here.
    if (adapter.shortcutMode === 'files') {
      const currentCodeFont = readCodeFont()
      const preset = CODE_FONT_PRESETS.find(option => option.stack === currentCodeFont)
      const selectedId = preset ? preset.id : 'custom'
      html += '<div class="settings-display-row">'
      html += '<label class="settings-display-label" for="codeFontSelect">Code font</label>'
      html += '<select class="settings-select" id="codeFontSelect">'
      CODE_FONT_PRESETS.forEach(function(option) {
        html += '<option value="' + option.id + '"' + (option.id === selectedId ? ' selected' : '') + '>' + option.label + '</option>'
      })
      html += '<option value="custom"' + (selectedId === 'custom' ? ' selected' : '') + '>Custom…</option>'
      html += '</select></div>'
      html += '<div class="settings-display-row" id="codeFontCustomRow"' + (selectedId === 'custom' ? '' : ' hidden') + '>'
      html += '<label class="settings-display-label settings-display-label--sub" for="codeFontCustomInput">Custom font-family</label>'
      html += '<input type="text" class="settings-text-input" id="codeFontCustomInput" spellcheck="false" autocomplete="off" maxlength="256"'
      html += ' placeholder="\'Fira Code\', monospace" value="' + escapeHtml(selectedId === 'custom' ? currentCodeFont : '') + '">'
      html += '</div>'
    }

    if (adapter.rendererSettings && palettes && palettes.length) {
      rendererRows(adapter.rendererSettings, palettes).forEach(function(row) {
        html += '<div class="settings-display-row">'
        html += '<label class="settings-display-label" for="' + row.key + 'Select">' + escapeHtml(row.label) + '</label>'
        html += '<select class="settings-select" id="' + row.key + 'Select" data-renderer-setting="' + row.key + '">'
        row.options.forEach(function(o) {
          html += '<option value="' + escapeHtml(o.id) + '"' + (o.id === row.value ? ' selected' : '') + '>' + escapeHtml(o.name) + '</option>'
        })
        html += '</select></div>'
        if (row.themePreview) {
          html += '<div class="settings-display-row"><span class="settings-display-label"></span>' +
            '<a class="settings-theme-preview-link" href="/themes" target="_blank" rel="noopener">Preview all themes</a></div>'
        }
      })
    }

    // Content width row (files mode only)
    if (adapter.showWidth) {
      const currentWidth = (adapter.readWidth && adapter.readWidth()) || 'default'
      html += '<div class="settings-display-row">'
      html += '<span class="settings-display-label">Content Width</span>'
      html += '<div class="settings-pill settings-pill--width" id="settingsWidthPill" role="group" aria-label="Content width">'
      html += '<div class="settings-pill-indicator" id="settingsWidthIndicator"></div>'
      ;['compact', 'default', 'wide'].forEach(function(w) {
        const active = w === currentWidth ? ' active' : ''
        html += '<button class="settings-pill-btn' + active + '" data-settings-width="' + w + '" aria-pressed="' + (w === currentWidth) + '">' + cap(w) + '</button>'
      })
      html += '</div></div>'
    }

    // Hide resolved row (only when the mode supports it)
    if (adapter.showHideResolved) {
      const hideResolved = adapter.readHideResolved && adapter.readHideResolved()
      html += '<div class="settings-display-row">'
      html += '<span class="settings-display-label">Hide resolved comments</span>'
      html += '<label class="comments-panel-switch">'
      html += '<input type="checkbox" id="hideResolvedToggle" aria-label="Hide resolved comments"' + (hideResolved ? ' checked' : '') + '>'
      html += '<span class="comments-panel-switch-track"><span class="comments-panel-switch-thumb"></span></span>'
      html += '</label>'
      html += '</div>'
    }

    html += '</div>' // close settings-display-group

    // Selection toolbar: on or off; where it shows, what Comment shows, the
    // keys and the comment templates it carries fold under Advanced. Same keys
    // as crit's crit-settings.
    if (adapter.selectionToolbar) {
      const toolbar = adapter.selectionToolbar
      const toolbarOn = getSetting('selectionToolbarEnabled', true) !== false
      const placement = getSetting('selectionToolbar', toolbar.DEFAULT_PLACEMENT)
      const style = getSetting('selectionToolbarButtonStyle', 'both')
      const shortcuts = getSetting('selectionToolbarShortcuts', true) !== false
      const templates = getSetting('selectionToolbarTemplates', true) !== false
      html += '<div class="settings-section-label">Selection toolbar</div>'
      html += '<div class="settings-display-group">'
      html += '<div class="settings-display-row">'
      html += '<span class="settings-display-label">Enable selection toolbar'
        + '<span class="settings-display-hint">A Comment button beside selected text. <kbd>c</kbd> works either way.</span></span>'
      html += switchHtml('toolbarEnabledToggle', 'Enable the selection toolbar', toolbarOn)
      html += '</div>'
      html += '<details class="settings-advanced" id="toolbarAdvanced"' + (toolbarOn ? '' : ' hidden') + '>'
      html += '<summary class="settings-advanced-summary">Advanced</summary>'
      html += '<div class="settings-advanced-body">'
      html += '<div class="settings-display-row">'
      html += '<label class="settings-display-label" for="selectionToolbarSelect">Toolbar position</label>'
      html += '<select class="settings-select" id="selectionToolbarSelect">'
      toolbar.PLACEMENT_OPTIONS.forEach(function(o) {
        html += '<option value="' + o.id + '"' + (o.id === placement ? ' selected' : '') + '>' + o.name + '</option>'
      })
      html += '</select></div>'
      html += '<div class="settings-display-row">'
      html += '<span class="settings-display-label">Button style</span>'
      html += '<div class="settings-pill settings-pill--toolbar-style" id="toolbarStylePill" role="group" aria-label="Comment button style">'
      html += '<div class="settings-pill-indicator" id="toolbarStyleIndicator"></div>'
      toolbar.BUTTON_STYLES.forEach(function(o) {
        html += '<button type="button" class="settings-pill-btn' + (o.id === style ? ' active' : '') +
          '" data-toolbar-style="' + o.id + '" aria-pressed="' + (o.id === style) + '">' + escapeHtml(o.name) + '</button>'
      })
      html += '</div></div>'
      // Hide switches, off by default like "Hide resolved comments": the
      // stored settings keep saying what shows.
      html += '<div class="settings-display-row">'
      html += '<span class="settings-display-label">Hide Comment shortcut'
        + '<span class="settings-display-hint">No <kbd>c</kbd> badge on the Comment button. Each comment template sets its own.</span></span>'
      html += switchHtml('toolbarShortcutsToggle', 'Hide the Comment shortcut in the selection toolbar', !shortcuts)
      html += '</div>'
      if (adapter.commentTemplates) {
        html += '<div class="settings-display-row">'
        html += '<span class="settings-display-label">Hide comment templates'
          + '<span class="settings-display-hint" id="toolbarTemplatesCount">' + escapeHtml(toolbarTemplatesHint()) + '</span></span>'
        html += '<span class="settings-display-controls">'
        html += '<button type="button" class="btn btn-sm" id="manageTemplatesBtn">Manage comment templates</button>'
        html += switchHtml('toolbarTemplatesToggle', 'Hide comment templates in the selection toolbar', !templates)
        html += '</span></div>'
      }
      html += '</div></details>'
      html += '</div>'
    }

    pane.innerHTML = html

    // Theme pill — dispatch the same event the rest of the app uses.
    pane.querySelectorAll('[data-settings-theme]').forEach(function(btn) {
      btn.addEventListener('click', function() {
        const theme = btn.dataset.settingsTheme
        const event = new CustomEvent('phx:set-theme', { bubbles: true })
        btn.dataset.phxTheme = theme
        btn.dispatchEvent(event)
        // app.js's setTheme marks every [data-phx-theme] with aria-checked.
        // The pill carries aria-pressed, so drop the borrowed attribute.
        delete btn.dataset.phxTheme
        btn.removeAttribute('aria-checked')
        pane.querySelectorAll('[data-settings-theme]').forEach(function(b) {
          const on = b.dataset.settingsTheme === theme
          b.classList.toggle('active', on)
          b.setAttribute('aria-pressed', String(on))
        })
        updatePillIndicator('settingsThemeIndicator', ['system', 'light', 'dark'], theme)
      })
    })
    updatePillIndicator('settingsThemeIndicator', ['system', 'light', 'dark'], currentTheme)

    const fontSelect = pane.querySelector('#codeFontSelect')
    const fontCustomRow = pane.querySelector('#codeFontCustomRow')
    const fontCustomInput = pane.querySelector('#codeFontCustomInput')
    function markInvalidFont(invalid) {
      if (!fontCustomInput) return
      fontCustomInput.classList.toggle('is-invalid', invalid)
      fontCustomInput.setAttribute('aria-invalid', invalid ? 'true' : 'false')
    }
    fontSelect?.addEventListener('change', function() {
      if (fontSelect.value === 'custom') {
        if (fontCustomRow) fontCustomRow.hidden = false
        fontCustomInput?.focus()
        if (fontCustomInput?.value.trim()) setCodeFont(fontCustomInput.value)
        return
      }
      if (fontCustomRow) fontCustomRow.hidden = true
      markInvalidFont(false)
      const preset = CODE_FONT_PRESETS.find(option => option.id === fontSelect.value)
      setCodeFont(preset?.stack || '')
    })
    fontCustomInput?.addEventListener('change', function() {
      const raw = fontCustomInput.value
      const rejected = !!raw.trim() && !setCodeFont(raw)
      markInvalidFont(rejected)
      if (rejected) showError('Not a valid font-family value — using the default.')
    })

    // Width pill (files only)
    if (adapter.showWidth) {
      pane.querySelectorAll('[data-settings-width]').forEach(function(btn) {
        btn.addEventListener('click', function() {
          const w = btn.dataset.settingsWidth
          adapter.applyWidth(w)
          pane.querySelectorAll('[data-settings-width]').forEach(function(b) {
            const on = b.dataset.settingsWidth === w
            b.classList.toggle('active', on)
            b.setAttribute('aria-pressed', String(on))
          })
          updatePillIndicator('settingsWidthIndicator', ['compact', 'default', 'wide'], w)
        })
      })
      const currentWidth = (adapter.readWidth && adapter.readWidth()) || 'default'
      updatePillIndicator('settingsWidthIndicator', ['compact', 'default', 'wide'], currentWidth)
    }

    pane.querySelectorAll('[data-renderer-setting]').forEach(function(select) {
      select.addEventListener('change', function() {
        select.disabled = true
        Promise.resolve(adapter.changeRendererSetting(select.dataset.rendererSetting, select.value))
          .catch(function(err) {
            console.error('Could not update display settings', err)
            showError('Could not update display settings. Try again.')
          })
          .finally(function() { select.disabled = false })
      })
    })

    // Hide-resolved toggle
    if (adapter.showHideResolved) {
      const hideResolvedToggle = pane.querySelector('#hideResolvedToggle')
      if (hideResolvedToggle) {
        hideResolvedToggle.addEventListener('change', function() {
          adapter.setHideResolved(hideResolvedToggle.checked)
        })
      }
    }

    // Read by the selection toolbar each time it shows: no reload needed.
    pane.querySelector('#toolbarEnabledToggle')?.addEventListener('change', function(e) {
      setSetting('selectionToolbarEnabled', e.target.checked)
      const advanced = pane.querySelector('#toolbarAdvanced')
      if (advanced) advanced.hidden = !e.target.checked
    })
    pane.querySelector('#selectionToolbarSelect')?.addEventListener('change', function(e) {
      setSetting('selectionToolbar', e.target.value)
    })
    if (adapter.selectionToolbar) {
      const styleIds = adapter.selectionToolbar.BUTTON_STYLES.map(function(o) { return o.id })
      pane.querySelectorAll('[data-toolbar-style]').forEach(function(btn) {
        btn.addEventListener('click', function() {
          const style = btn.dataset.toolbarStyle
          setSetting('selectionToolbarButtonStyle', style)
          pane.querySelectorAll('[data-toolbar-style]').forEach(function(b) {
            const on = b.dataset.toolbarStyle === style
            b.classList.toggle('active', on)
            b.setAttribute('aria-pressed', String(on))
          })
          updatePillIndicator('toolbarStyleIndicator', styleIds, style)
        })
      })
      updatePillIndicator('toolbarStyleIndicator', styleIds, getSetting('selectionToolbarButtonStyle', 'both'))
    }
    pane.querySelector('#toolbarShortcutsToggle')?.addEventListener('change', function(e) {
      setSetting('selectionToolbarShortcuts', !e.target.checked)
    })
    pane.querySelector('#toolbarTemplatesToggle')?.addEventListener('change', function(e) {
      setSetting('selectionToolbarTemplates', !e.target.checked)
    })
    pane.querySelector('#manageTemplatesBtn')?.addEventListener('click', function() { switchTab('templates') })
  }

  // The Comment templates tab: what templates do, then their list, unfolded
  // per `options` ({ expand: index | 'new', text }).
  function renderTemplatesPane(options) {
    const pane = document.getElementById('templatesPane')
    if (!pane || !adapter.commentTemplates) return
    pane.textContent = ''
    const intro = document.createElement('p')
    intro.className = 'settings-templates-intro'
    intro.textContent = 'Insert a template from the comment form, or show it in the selection toolbar to comment a selection in one click. ' +
      'Drag to reorder: the toolbar and the form follow this order. Their shortcuts also show in the Shortcuts tab.'
    pane.appendChild(intro)
    const list = document.createElement('div')
    list.className = 'settings-templates'
    list.id = 'settingsTemplates'
    pane.appendChild(list)
    adapter.commentTemplates.renderSettingsList(list, options)
  }

  function renderShortcutsPane() {
    const pane = document.getElementById('shortcutsPane')
    if (!pane) return
    const groups = groupsForMode(adapter.shortcutMode)
    let html = '<div class="shortcuts-toolbar">'
    html += '<span>Click a shortcut, then press its new keys. Backspace disables it.</span>'
    html += '<button type="button" class="shortcut-reset-all">Reset all</button>'
    html += '</div>'

    function bindingHtml(binding) {
      if (!binding) return '<span class="shortcut-unassigned">Unassigned</span>'
      return binding.split('+').map(part => '<kbd>' + escapeHtml(part) + '</kbd>').join('+')
    }

    groups.forEach(function(group) {
      html += '<div class="shortcuts-group-label">' + group.label + '</div>'
      html += '<table class="shortcuts-table">'
      group.shortcuts.forEach(function(s) {
        const binding = s.id ? getBinding(s.id) : s.binding
        let key = bindingHtml(binding)
        if (s.id && !s.fixed) {
          const customized = isCustomized(s.id) ? ' is-customized' : ''
          key = '<button type="button" class="shortcut-binding' + customized + '" data-shortcut-id="' + escapeHtml(s.id) +
            '" data-shortcut-action="' + escapeHtml(s.action) +
            '" aria-pressed="false" aria-label="Change shortcut for ' + escapeHtml(s.action) + '">' + key + '</button>'
        }
        html += '<tr><td>' + key + '</td><td>' + escapeHtml(s.action) + '</td></tr>'
      })
      html += '</table>'
    })

    // Comment templates with a key, last: their keys change here too, under
    // the same refusals as in the template's editor.
    const templates = adapter.commentTemplates
    const keyed = templates ? templates.getTemplateItems().filter(function(t) { return t.shortcut }) : []
    if (keyed.length) {
      html += '<div class="shortcuts-group-label">Comment templates</div>'
      html += '<table class="shortcuts-table">'
      keyed.forEach(function(t) {
        const label = templates.templateLabel(t)
        const action = 'Comment "' + label + '"'
        html += '<tr><td><button type="button" class="shortcut-binding" data-template-index="' + t.index +
          '" data-shortcut-action="' + escapeHtml(action) +
          '" aria-pressed="false" aria-label="' + escapeHtml('Change shortcut for ' + action) + '">' + bindingHtml(t.shortcut) + '</button></td>' +
          '<td>' + (t.emoji ? '<span class="shortcut-template-emoji" aria-hidden="true">' + escapeHtml(t.emoji) + '</span>' : '') +
          'Comment the selection: ' + escapeHtml(label) + '</td></tr>'
      })
      html += '</table>'
    }
    pane.innerHTML = html

    const rerender = () => renderShortcutsPane()
    pane.querySelector('.shortcut-reset-all')?.addEventListener('click', () => {
      resetAll()
      adapter.onShortcutsChanged?.()
      rerender()
    })

    pane.querySelectorAll('.shortcut-binding').forEach(button => {
      const templateIndex = button.dataset.templateIndex === undefined ? -1 : Number(button.dataset.templateIndex)
      const currentBinding = () => {
        if (templateIndex < 0) return getBinding(button.dataset.shortcutId)
        const item = templates.getTemplateItems()[templateIndex]
        return item ? item.shortcut : ''
      }
      const action = button.dataset.shortcutAction || 'shortcut'
      // Back to the idle state, as in crit: label, aria-pressed and binding.
      const restore = () => {
        button.classList.remove('is-capturing')
        button.setAttribute('aria-pressed', 'false')
        button.setAttribute('aria-label', 'Change shortcut for ' + action)
        button.innerHTML = bindingHtml(currentBinding())
      }
      button.addEventListener('click', () => {
        button.classList.add('is-capturing')
        button.setAttribute('aria-pressed', 'true')
        button.setAttribute('aria-label', 'Press new keys for ' + action)
        button.innerHTML = '<kbd>Press keys…</kbd>'
      })
      button.addEventListener('blur', event => {
        if (!button.classList.contains('is-capturing')) return
        const next = event.relatedTarget
        if (next?.closest?.('.shortcut-binding, .shortcut-reset-all')) {
          restore()
          return
        }
        rerender()
      })
      button.addEventListener('keydown', event => {
        if (!button.classList.contains('is-capturing')) return
        event.preventDefault()
        event.stopImmediatePropagation()
        if (event.key === 'Escape') { rerender(); return }

        const binding = ['Backspace', 'Delete'].includes(event.key) ? '' : eventToBinding(event)
        if (!binding && !['Backspace', 'Delete'].includes(event.key)) return
        const id = button.dataset.shortcutId

        const reject = message => {
          restore()
          showError(message)
        }
        if (templateIndex >= 0) {
          const refusal = templates.shortcutConflict(binding, templateIndex)
          if (refusal) { reject(refusal); return }
          templates.updateTemplate(templateIndex, { shortcut: binding })
          rerender()
          return
        }
        if (isReservedBinding(binding)) {
          reject(binding + ' is reserved by Crit Web.')
          return
        }
        const owner = templates && binding ? templates.findByShortcut(binding) : null
        if (owner) {
          reject(binding + ' already comments “' + templates.templateLabel(owner) + '”.')
          return
        }
        const conflict = findConflict(id, binding)
        if (conflict) {
          reject(binding + ' is already assigned to “' + conflict.action + '”.')
          return
        }
        setBinding(id, binding)
        adapter.onShortcutsChanged?.()
        rerender()
      })
    })
  }

  function renderAboutPane() {
    const pane = document.getElementById('aboutPane')
    if (!pane) return
    let html = ''
    html += '<div class="about-header">'
    html += '<h2>Crit Web</h2>'
    html += '<div class="about-version">Your feedback loop with the agent.</div>'
    html += '</div>'
    html += '<div class="settings-section-label">Links</div>'
    html += '<div class="about-links">'
    html += '<a class="about-link" href="https://crit.md" target="_blank" rel="noopener"><svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M8 1v4M5.5 3h5M3 7h10v6.5a.5.5 0 0 1-.5.5h-9a.5.5 0 0 1-.5-.5V7Z"/></svg>Homepage</a>'
    html += '<a class="about-link" href="https://github.com/tomasz-tomczyk/crit-web" target="_blank" rel="noopener"><svg viewBox="0 0 16 16" fill="currentColor"><path d="M8 0c4.42 0 8 3.58 8 8a8.013 8.013 0 0 1-5.45 7.59c-.4.08-.55-.17-.55-.38 0-.27.01-1.13.01-2.2 0-.75-.25-1.23-.54-1.48 1.78-.2 3.65-.88 3.65-3.95 0-.88-.31-1.59-.82-2.15.08-.2.36-1.02-.08-2.12 0 0-.67-.22-2.2.82-.64-.18-1.32-.27-2-.27-.68 0-1.36.09-2 .27-1.53-1.03-2.2-.82-2.2-.82-.44 1.1-.16 1.92-.08 2.12-.51.56-.82 1.28-.82 2.15 0 3.06 1.86 3.75 3.64 3.95-.23.2-.44.55-.51 1.07-.46.21-1.61.55-2.33-.66-.15-.24-.6-.83-1.23-.82-.67.01-.27.38.01.53.34.19.73.9.82 1.13.16.45.68 1.31 2.69.94 0 .67.01 1.3.01 1.49 0 .21-.15.45-.55.38A7.995 7.995 0 0 1 0 8c0-4.42 3.58-8 8-8Z"/></svg>GitHub</a>'
    html += '<a class="about-link" href="https://crit.md/changelog" target="_blank" rel="noopener"><svg viewBox="0 0 16 16" fill="currentColor"><path d="M1 7.775V2.75C1 1.784 1.784 1 2.75 1h5.025c.464 0 .91.184 1.238.513l6.25 6.25a1.75 1.75 0 0 1 0 2.474l-5.026 5.026a1.75 1.75 0 0 1-2.474 0l-6.25-6.25A1.752 1.752 0 0 1 1 7.775Zm1.5 0c0 .066.026.13.073.177l6.25 6.25a.25.25 0 0 0 .354 0l5.025-5.025a.25.25 0 0 0 0-.354l-6.25-6.25a.25.25 0 0 0-.177-.073H2.75a.25.25 0 0 0-.25.25ZM6 5a1 1 0 1 1 0 2 1 1 0 0 1 0-2Z"/></svg>Changelog</a>'
    html += '</div>'
    pane.innerHTML = html
  }

  function switchTab(tab) {
    panelTab = tab
    let activeBtn = null
    overlay.querySelectorAll('.settings-tab[data-tab]').forEach(function(t) {
      const isActive = t.dataset.tab === tab
      t.classList.toggle('active', isActive)
      t.setAttribute('aria-selected', String(isActive))
      if (isActive) activeBtn = t
    })
    overlay.querySelectorAll('.settings-pane').forEach(function(p) {
      p.classList.toggle('active', p.dataset.pane === tab)
    })
    const underline = overlay.querySelector('.settings-tab-underline')
    if (underline && activeBtn) {
      const tabsRect = activeBtn.parentElement.getBoundingClientRect()
      const btnRect = activeBtn.getBoundingClientRect()
      underline.style.left = (btnRect.left - tabsRect.left) + 'px'
      underline.style.width = btnRect.width + 'px'
    }
    if (tab === 'settings') renderSettingsPane()
    else if (tab === 'templates') { renderTemplatesPane(templatesOptions); templatesOptions = undefined }
    else if (tab === 'about') renderAboutPane()
  }

  // templates options reach the Comment templates tab: { expand: index | 'new', text }.
  let templatesOptions
  // aria-modal dialog: focus moves in on open and Tab stays inside, as in
  // crit's crit-settings-overlay.js.
  const FOCUSABLE = 'button:not([disabled]), [href], input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])'
  let trapHandler = null
  function releaseTrap() {
    if (trapHandler) {
      overlay.removeEventListener('keydown', trapHandler)
      trapHandler = null
    }
  }
  // Hidden panes have no layout; a closed <details> hides all but its summary.
  function isTabbable(node) {
    if (node.offsetParent === null) return false
    const closed = node.closest('details:not([open])')
    return !closed || node.parentElement === closed && node.tagName === 'SUMMARY'
  }
  function trapFocus() {
    releaseTrap()
    trapHandler = function(e) {
      if (e.key !== 'Tab') return
      const nodes = Array.from(overlay.querySelectorAll(FOCUSABLE)).filter(isTabbable)
      if (nodes.length === 0) return
      const first = nodes[0]
      const last = nodes[nodes.length - 1]
      if (e.shiftKey && document.activeElement === first) { e.preventDefault(); last.focus() }
      else if (!e.shiftKey && document.activeElement === last) { e.preventDefault(); first.focus() }
    }
    overlay.addEventListener('keydown', trapHandler)
    const firstFocusable = overlay.querySelector(FOCUSABLE)
    // Leave focus alone when a pane already put it inside (a template editor).
    if (firstFocusable) requestAnimationFrame(function() {
      if (!overlay.contains(document.activeElement)) firstFocusable.focus()
    })
  }

  function open(tab, options) {
    templatesOptions = tab === 'templates' ? options : undefined
    panelTab = tab || 'settings'
    panelOpen = true
    overlay.classList.add('active')
    if (!overlay.querySelector('.settings-tab-underline')) {
      const underline = document.createElement('div')
      underline.className = 'settings-tab-underline'
      overlay.querySelector('.settings-tabs').appendChild(underline)
    }
    switchTab(panelTab)
    renderShortcutsPane()
    trapFocus()
  }

  function close() {
    panelOpen = false
    releaseTrap()
    overlay.classList.remove('active')
    adapter.onClose?.()
  }

  // Wiring (gear toggle, close button, click-outside, tab clicks).
  on(toggle, 'click', function() { panelOpen ? close() : open('settings') })
  on(document.getElementById('settingsClose'), 'click', close)
  on(overlay, 'click', function(e) { if (e.target === overlay) close() })
  overlay.querySelectorAll('.settings-tab[data-tab]').forEach(function(tab) {
    on(tab, 'click', function() { switchTab(tab.dataset.tab) })
  })
  // Arrow keys move between tabs (ARIA tabs pattern).
  on(overlay.querySelector('.settings-tabs[role="tablist"]'), 'keydown', function(e) {
    if (e.key !== 'ArrowLeft' && e.key !== 'ArrowRight') return
    // Only the tabs themselves; the Close button also sits in this row.
    if (!e.target.closest('.settings-tab[data-tab]')) return
    const tabBtns = Array.from(overlay.querySelectorAll('.settings-tab[data-tab]'))
    const current = tabBtns.findIndex(function(t) { return t.getAttribute('aria-selected') === 'true' })
    if (current === -1) return
    const step = e.key === 'ArrowRight' ? 1 : -1
    const next = tabBtns[(current + step + tabBtns.length) % tabBtns.length]
    e.preventDefault()
    switchTab(next.dataset.tab)
    next.focus()
  })

  return {
    open,
    close,
    toggle: function(tab) { panelOpen ? close() : open(tab) },
    isOpen: function() { return panelOpen },
    switchTab,
    destroy: function() {
      listeners.forEach(function(l) { l[0].removeEventListener(l[1], l[2]) })
      if (panelOpen) close()
      releaseTrap()
    },
  }
}
