import assert from 'node:assert/strict'
import { readdir, readFile } from 'node:fs/promises'
import test from 'node:test'
import { cssRules, declaration, rulesFor, styleBlocks } from './helpers/css-rules.mjs'

const sourceRoot = new URL('../src/', import.meta.url)

async function sourceFiles(directory = sourceRoot) {
  const entries = await readdir(directory, { withFileTypes: true })
  const nested = await Promise.all(
    entries.map(async entry => {
      const url = new URL(entry.name, directory)
      if (entry.isDirectory()) {
        return sourceFiles(new URL(`${entry.name}/`, directory))
      }
      return /\.(css|vue)$/.test(entry.name) ? [url] : []
    })
  )
  return nested.flat()
}

test('responsive media queries use the shared viewport bands', async () => {
  const allowedWidths = new Set([420, 560, 640, 641, 1100, 1479, 1480])
  const files = await sourceFiles()

  for (const file of files) {
    const contents = await readFile(file, 'utf8')
    for (const media of contents.matchAll(/@media\s*([^\{]+)\{/g)) {
      for (const width of media[1].matchAll(/(?:min|max)-width:\s*(\d+)px/g)) {
        const value = Number(width[1])
        assert.ok(
          allowedWidths.has(value),
          `${file.pathname} uses an unshared viewport width in @media ${media[1].trim()}`
        )
      }
    }
  }
})

test('semantic UI colors come from the shared design tokens', async () => {
  const styleURL = new URL('../src/style.css', import.meta.url)
  const style = await readFile(styleURL, 'utf8')
  const requiredTokens = [
    '--accent-border',
    '--success-border',
    '--warning',
    '--warning-soft',
    '--warning-border',
    '--favorite',
    '--favorite-border',
    '--danger-strong',
    '--danger-border',
    '--on-accent',
    '--control-muted',
    '--skeleton'
  ]

  for (const token of requiredTokens) {
    assert.match(style, new RegExp(`${token}:`), `missing ${token}`)
  }

  const legacySemanticColors = new Set([
    '#725200',
    '#7a420c',
    '#7a5200',
    '#7a5700',
    '#8a4b10',
    '#8a5a25',
    '#8a5b00',
    '#9b3340',
    '#a85b10',
    '#a92e3b',
    '#b9ddd5',
    '#c7352d',
    '#d6a400',
    '#d99a18',
    '#e9bd72',
    '#ead9a7',
    '#eed98b',
    '#f0d2d6',
    '#f2caca',
    '#f4cbd1',
    '#fff0c2',
    '#fff3c6',
    '#fff3da',
    '#fff4f4',
    '#fff4f5',
    '#fff6d8',
    '#fff6dd',
    '#fff7e8',
    '#fff8e8'
  ])
  const files = await sourceFiles()

  for (const file of files) {
    let contents = await readFile(file, 'utf8')
    if (file.pathname === styleURL.pathname) {
      contents = contents.slice(contents.indexOf('\n}') + 2)
    }
    for (const color of contents.matchAll(/#[\da-f]{6}\b/gi)) {
      assert.ok(
        !legacySemanticColors.has(color[0].toLowerCase()),
        `${file.pathname} bypasses a shared semantic color token with ${color[0]}`
      )
    }
  }
})

test('the production entry stays compatible with the strict style CSP', async () => {
  const index = await readFile(new URL('../index.html', import.meta.url), 'utf8')

  assert.doesNotMatch(index, /<style(?:\s|>)/i)
  assert.doesNotMatch(index, /\sstyle\s*=/i)
})

test('interaction motion uses the shared timing and easing language', async () => {
  const style = await readFile(new URL('../src/style.css', import.meta.url), 'utf8')
  const files = await sourceFiles()

  for (const token of [
    '--motion-fast',
    '--motion-base',
    '--motion-slow',
    '--ease-standard',
    '--ease-emphasized'
  ]) {
    assert.match(style, new RegExp(`${token}:`), `missing ${token}`)
  }

  for (const file of files) {
    const contents = await readFile(file, 'utf8')
    for (const declaration of contents.matchAll(/\btransition\s*:\s*([^;]+);/g)) {
      assert.doesNotMatch(
        declaration[1],
        /\b\d+(?:\.\d+)?ms\b/,
        `${file.pathname} bypasses the shared interaction motion tokens`
      )
    }
    assert.doesNotMatch(
      contents,
      /<Transition(?:Group)?\s+name="fade"/,
      `${file.pathname} uses an unowned generic fade transition`
    )
  }
})

test('binary switches share the global visual primitive', async () => {
  const [style, proxy] = await Promise.all([
    readFile(new URL('../src/style.css', import.meta.url), 'utf8'),
    readFile(new URL('../src/components/ProxyCard.vue', import.meta.url), 'utf8')
  ])

  assert.match(style, /\.ui-switch\s*\{/)
  assert.match(proxy, /class="ui-switch ui-switch--compact"/)
  assert.doesNotMatch(proxy, /class="proxy-switch"/)
  assert.doesNotMatch(style, /\.settings-toggle-row\s*\{/)
})

test('type, radius, elevation and surface scales come from shared tokens', async () => {
  const style = await readFile(new URL('../src/style.css', import.meta.url), 'utf8')
  const root = style.slice(0, style.indexOf('\n}'))
  for (const token of [
    '--text-2xs', '--text-xs', '--text-sm', '--text-base', '--text-md',
    '--text-lg', '--text-xl', '--text-2xl', '--leading-base',
    '--weight-regular', '--weight-medium', '--weight-strong',
    '--radius-xs', '--radius-sm', '--radius-md', '--radius-lg', '--radius-pill',
    '--shadow-color', '--elev-1', '--elev-2', '--elev-3',
    '--surface-canvas', '--surface-raised', '--surface-sunken', '--surface-overlay',
    '--space-6', '--space-8', '--space-10'
  ]) {
    assert.match(root, new RegExp(`${token}:`), `missing ${token}`)
  }
  assert.match(root, /font-family:\s*system-ui,/)
  assert.doesNotMatch(root, /\bInter\b/)
  assert.match(style, /\.num\s*\{\s*font-variant-numeric: tabular-nums;/)

  for (const file of await sourceFiles()) {
    const contents = await readFile(file, 'utf8')
    for (const size of contents.matchAll(/font-size:\s*(\d+(?:\.\d+)?)px/g)) {
      assert.ok(
        Number(size[1]) >= 11,
        `${file.pathname} renders text below the 11px minimum`
      )
    }
  }
})

test('line identity colors are theme variables outside status semantics', async () => {
  const style = await readFile(new URL('../src/style.css', import.meta.url), 'utf8')
  const lineTone = await readFile(new URL('../src/utils/lineTone.ts', import.meta.url), 'utf8')
  const { LINE_TONE_PRESETS, lineTonePreset } = await import('../src/utils/lineTone.ts')
  const root = style.slice(0, style.indexOf('\n}'))

  for (const preset of LINE_TONE_PRESETS) {
    for (const part of ['fg', 'bg', 'border', 'dot']) {
      assert.match(root, new RegExp(`--line-${preset.id}-${part}: #[\\da-f]{6};`))
    }
    assert.equal(preset.foreground, `var(--line-${preset.id}-fg)`)
    assert.equal(preset.dot, `var(--line-${preset.id}-dot)`)
  }
  assert.doesNotMatch(lineTone, /#[\da-f]{6}/i)

  const automatic = new Set()
  for (let index = 0; index < 400; index += 1) {
    automatic.add(lineTonePreset({ id: `line-${index}`, line_color: '' }).id)
  }
  for (const reserved of ['teal', 'green', 'red']) {
    assert.ok(!automatic.has(reserved), `${reserved} must not be auto-assigned`)
  }
})

// The colours a rule names, as they are in one of the two themes.
async function themes() {
  const css = await readFile(new URL('../src/style.css', import.meta.url), 'utf8')
  const tokens = selector => Object.fromEntries(
    rulesFor(css, selector).flatMap(rule => rule.declarations).map(({ property, value }) => [property, value])
  )
  const light = tokens(':root')
  const palettes = { light, dark: { ...light, ...tokens(':root[data-theme="dark"]') } }
  const luminance = hex => {
    const [r, g, b] = [1, 3, 5].map(at => parseInt(hex.slice(at, at + 2), 16) / 255)
      .map(value => value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4)
    return 0.2126 * r + 0.7152 * g + 0.0722 * b
  }
  return Object.entries(palettes).map(([name, palette]) => ({
    name,
    luminance(value) {
      const token = value.match(/^var\((--[\w-]+)\)$/)?.[1]
      return token ? this.luminance(palette[token]) : luminance(value)
    }
  }))
}

const contrast = (a, b) => (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05)

// [file, the track, one that is not chosen, the ground of the chosen one, its text]
const choices = [
  ['style.css', '.segmented-control', '.segmented-control button', '.segmented-control button.is-active'],
  ['components/ProxyEditorModal.vue', '.proxy-segmented', '.proxy-segmented button', '.proxy-segmented button.is-selected'],
  ['components/DeviceConfigurationPanel.vue', '.ip-mode-options', '.ip-mode-options span', '.ip-mode-options input:checked + span'],
  ['components/DeviceConfigurationPanel.vue', '.network-selection-mode__options', '.network-selection-mode__options label > span', '.network-selection-mode__slider', '.network-selection-mode__options input:checked + span'],
  ['components/DeviceConfigurationPanel.vue', '.incoming-policy__options', '.incoming-policy__options span', '.incoming-policy__slider', '.incoming-policy__options input:checked + span']
]

for (const [file, track, other, chosen, chosenText = chosen] of choices) {
  test(`what is chosen in ${track} stands out and every word can be read, in both themes`, async () => {
    const text = await readFile(new URL(file, sourceRoot), 'utf8')
    const css = file.endsWith('.vue') ? styleBlocks(text).join('\n') : text
    const value = (selector, property) => {
      const rule = cssRules(css).findLast(item => item.selectors.includes(selector) && declaration(item, property))
      return declaration(rule, property)
    }
    for (const theme of await themes()) {
      const ground = theme.luminance(value(track, 'background'))
      const raised = theme.luminance(value(chosen, 'background'))
      assert.ok(raised > ground, `${theme.name}: the chosen one is lighter than the rest`)
      if (theme.name === 'dark') assert.ok(contrast(raised, ground) >= 1.3, `dark: ${contrast(raised, ground).toFixed(2)} is too little to see`)
      assert.ok(contrast(theme.luminance(value(other, 'color')), ground) >= 4.5, `${theme.name}: the others`)
      assert.ok(contrast(theme.luminance(value(chosenText, 'color')), raised) >= 4.5, `${theme.name}: the chosen one`)
    }
  })
}
