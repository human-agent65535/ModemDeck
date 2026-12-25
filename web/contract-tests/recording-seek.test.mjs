import assert from 'node:assert/strict'
import test from 'node:test'
import { nextTick, h } from 'vue'
import { i18n } from '../src/i18n/index.ts'
import { createTestRenderer, findNodes, hasClass, loadComponent, textOf } from './helpers/component-harness.mjs'

const Player = await loadComponent(new URL('../src/components/RecordingPlayer.vue', import.meta.url))

/** The player of a recording of this length, in a browser that draws its line 300 pixels wide. */
async function open(t, length, props = {}) {
  const container = { children: [], props: {} }
  const { createApp } = createTestRenderer({
    getBoundingClientRect: () => ({ left: 0, width: 300 }), setPointerCapture() {},
    currentTime: 0, duration: length, paused: true,
    async play() { this.paused = false }, pause() { this.paused = true }
  })
  const app = createApp({ render: () => h(Player, {
    src: '/recording', segment: { status: 'ready', failure_code: '' }, ...props
  }) })
  app.use(i18n)
  app.mount(container)
  t.after(() => app.unmount())
  const [audio] = findNodes(container, ({ tag }) => tag === 'audio')
  const byClass = name => findNodes(container, node => hasClass(node, `recording-audio-player__${name}`))
  const [line] = byClass('timeline')
  const [slider] = findNodes(container, ({ tag }) => tag === 'input')
  audio.props.onLoadedmetadata({ currentTarget: audio })
  await nextTick()
  const point = async (type, x, y = 0, pointerType = 'mouse') => {
    line.props[`onPointer${type}`]({
      clientX: x, clientY: y, button: 0, pointerId: 1, pointerType, currentTarget: line, preventDefault() {}
    })
    await nextTick()
  }
  return {
    audio, point,
    /** What the line itself says, where somebody points or drags. */
    shown: () => byClass('bubble').map(node => textOf(node).trim()),
    position: () => slider.props['aria-valuetext'],
    async playsOn(time) {
      audio.currentTime = time
      audio.props.onTimeupdate({ currentTarget: audio })
      await nextTick()
    },
    async key(key) {
      let taken = false
      slider.props.onKeydown({ key, preventDefault() { taken = true } })
      await nextTick()
      return taken
    },
    async press(label) {
      findNodes(container, node => node.tag === 'button' && node.props['aria-label'] === label)[0].props.onClick({})
      await nextTick()
    },
    buttons: () => findNodes(container, ({ tag }) => tag === 'button').map(node => textOf(node).trim()).filter(Boolean)
  }
}
const long = 41 * 60 + 30

test('dragging says where in the recording it is, and the recording goes on there once it is let go', async t => {
  const player = await open(t, long)
  await player.point('down', 100)
  assert.deepEqual([player.shown(), player.position()], [['13:50'], '13:50'])
  await player.playsOn(3)
  await player.point('move', 150)
  assert.deepEqual([player.shown(), player.position()], [['20:45'], '20:45'])
  assert.equal(player.audio.currentTime, 3, 'what plays is not disturbed before')
  await player.point('up', 150)
  assert.deepEqual([player.audio.currentTime, player.shown()], [long / 2, []])
})

test('further away from the line the same movement goes a shorter way, down to a second', async t => {
  const player = await open(t, long)
  await player.point('down', 150)
  await player.point('move', 150, 196)
  assert.deepEqual(player.shown(), ['20:45'])
  await player.point('move', 151, 196)
  await player.point('up', 151, 196)
  // On the line one pixel stands for more than eight seconds.
  assert.equal(Math.round(player.audio.currentTime - long / 2), 1)
})

test('taking hold of the handle beside its middle does not move it', async t => {
  const player = await open(t, long)
  await player.playsOn(long / 2)
  await player.point('down', 158)
  await player.point('up', 158)
  assert.equal(player.audio.currentTime, long / 2)
})

test('a mouse over the line says which time is there, a drag that the system takes over changes nothing', async t => {
  const player = await open(t, long)
  await player.point('move', 60)
  assert.deepEqual([player.shown(), player.audio.currentTime], [['8:18'], 0])
  await player.point('leave', 60)
  assert.deepEqual(player.shown(), [])
  await player.point('down', 60, 0, 'touch')
  await player.point('cancel', 60, 0, 'touch')
  assert.deepEqual([player.shown(), player.audio.currentTime], [[], 0])
})

test('on the line the arrow keys go five seconds, the space bar plays and pauses', async t => {
  const player = await open(t, long)
  assert.deepEqual([await player.key('ArrowRight'), await player.key('ArrowRight'), await player.key('ArrowLeft')], [true, true, true])
  assert.equal(player.audio.currentTime, 5)
  await player.key('ArrowLeft'); await player.key('ArrowLeft')
  assert.equal(player.audio.currentTime, 0)
  await player.key(' ')
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(player.audio.paused, false)
  await player.key(' ')
  assert.equal(player.audio.paused, true)
  assert.equal(await player.key('Tab'), false)
})

test('the buttons that skip say how far', async t => {
  const player = await open(t, long)
  assert.deepEqual(player.buttons(), ['10 sec', '10 sec', '1×'])
  await player.press('Forward 10 seconds')
  await player.press('Forward 10 seconds')
  await player.press('Back 10 seconds')
  assert.equal(player.audio.currentTime, 10)
})
