import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { nextTick } from 'vue'
import { i18n } from '../src/i18n/index.ts'
import { feedbackState, resetFeedback, showError, showSuccess } from '../src/state/feedback.ts'
import { findNodes, hasClass, loadComponent, mountComponent, textOf } from './helpers/component-harness.mjs'
import { declaration, paddingBottom, rulesFor, styleBlocks } from './helpers/css-rules.mjs'

const text = path => readFile(new URL(`../src/${path}`, import.meta.url), 'utf8')
const rootStyle = {}
let measured
const FeedbackHost = await loadComponent(new URL('../src/components/FeedbackHost.vue', import.meta.url), {
  globals: {
    document: { documentElement: { style: { setProperty: (name, value) => { rootStyle[name] = value } } } },
    ResizeObserver: class {
      constructor(changed) { measured = height => changed([{ contentRect: { height } }]) }
      observe() {}
      disconnect() {}
    }
  }
})

function mountNotices(t) {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'] })
  resetFeedback()
  const { body, unmount } = mountComponent(FeedbackHost, { plugins: [i18n] })
  t.after(() => { unmount(); resetFeedback() })
  const [host] = findNodes(body, node => hasClass(node, 'feedback-host'))
  return {
    shown: () => findNodes(host, node => node.tag === 'p').map(textOf),
    /** What the pointer does on the notices. */
    async pointer(...events) {
      for (const event of events) host.props[`onPointer${event}`]?.()
      await nextTick()
    },
    async later(seconds) { t.mock.timers.tick(seconds * 1000); await nextTick() }
  }
}

test('a notice that comes up under a resting pointer goes again, and one that somebody points at stays', async t => {
  const notices = mountNotices(t)
  showSuccess('Saved')
  await notices.pointer('enter')
  assert.deepEqual(notices.shown(), ['Saved'])
  await notices.later(5)
  assert.deepEqual(notices.shown(), [])

  showSuccess('Session signed out')
  await notices.pointer('enter', 'move')
  await notices.later(60)
  assert.deepEqual(notices.shown(), ['Session signed out'])
  await notices.pointer('leave')
  await notices.later(5)
  assert.deepEqual(notices.shown(), [])
})

test('what comes of the same thing takes the place of what was said about it before', async t => {
  const notices = mountNotices(t)
  showError('Could not save Alex', 'user:1')
  showError('Could not save Casey', 'user:2')
  showError('Alex already exists', 'user:1')
  await nextTick()
  assert.deepEqual(notices.shown(), ['Could not save Casey', 'Alex already exists'])
  showSuccess('User saved', 'user:1')
  await notices.later(60)
  assert.deepEqual(notices.shown(), ['Could not save Casey'])
  assert.equal(feedbackState.items.length, 1)
})

test('what stands in their corner ends above the notices for as long as there are any', async t => {
  mountNotices(t)
  measured(112)
  assert.equal(rootStyle['--notice-room'], '136px')
  measured(0)
  assert.equal(rootStyle['--notice-room'], '0px')

  const [styles, traffic, settings] = await Promise.all([
    text('style.css'), text('views/TrafficView.vue'), text('views/SettingsView.vue')
  ])
  const windows = (css, selector) => rulesFor(css, selector)
    .filter(rule => paddingBottom(rule) === 'var(--notice-room)').map(rule => rule.conditions.join())
  assert.deepEqual(windows(styles, '.list-pane'), [''])
  assert.deepEqual(windows(styleBlocks(traffic).join(), '.traffic-page'), [''])
  // Where a conversation or a setting has the page for itself.
  const narrow = '@media (min-width: 641px) and (max-width: 1100px)'
  assert.deepEqual(windows(styles, '.detail-pane'), ['@media (max-width: 640px)'])
  assert.deepEqual(windows(styles, ':root:has(.dialer-panel--call) .detail-pane'), [narrow])
  assert.deepEqual(windows(styleBlocks(settings).join(), '.settings-detail-pane'), [narrow])
})

test('notices lie on the page, and under the navigation and everything that opens over it', async () => {
  const [styles, host, update] = await Promise.all([
    text('style.css'), text('components/FeedbackHost.vue'), text('components/ApplicationUpdateBar.vue')
  ])
  const layers = Object.fromEntries([...styles.matchAll(/--layer-([a-z-]+): (\d+);/g)].map(([, name, value]) => [name, Number(value)]))
  const { feedback, ...above } = layers
  assert.equal(declaration(rulesFor(styleBlocks(host).join(), '.feedback-host')[0], 'z-index'), 'var(--layer-feedback)')
  assert.ok(feedback < Number(declaration(rulesFor(styles, '.rail')[0], 'z-index')))
  for (const [name, layer] of Object.entries(above)) assert.ok(feedback < layer, name)
  // The notice of a new version stands among them, not over the page by itself.
  assert.match(host, /<ApplicationUpdateBar \/>/)
  assert.doesNotMatch(update, /position: fixed|Teleport/)
})
