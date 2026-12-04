import assert from 'node:assert/strict'
import test from 'node:test'
import { nextTick } from 'vue'
import { i18n } from '../src/i18n/index.ts'
import {
  audioState,
  startMicrophoneTest,
  stopMicrophoneTest,
  stopOwnedMicrophoneTest
} from '../src/state/audio.ts'
import { loadComponent, mountComponent } from './helpers/component-harness.mjs'

function defineGlobal(t, name, value) {
  const saved = Object.getOwnPropertyDescriptor(globalThis, name)
  Object.defineProperty(globalThis, name, { value, configurable: true, writable: true })
  t.after(() => {
    if (saved) Object.defineProperty(globalThis, name, saved)
    else delete globalThis[name]
  })
}

function installMicrophone(t) {
  const stoppedTracks = []
  const node = () => ({ connect: next => next, disconnect() {}, gain: { value: 1 } })
  defineGlobal(t, 'window', {
    setInterval: () => 1,
    clearInterval() {},
    setTimeout: () => 1,
    clearTimeout() {}
  })
  defineGlobal(t, 'navigator', {
    mediaDevices: {
      getUserMedia: async () => ({ getTracks: () => [{ stop: () => stoppedTracks.push(true) }] }),
      enumerateDevices: async () => []
    }
  })
  defineGlobal(t, 'AudioContext', class {
    currentTime = 0
    async resume() {}
    async close() {}
    createAnalyser() { return { ...node(), fftSize: 0, getFloatTimeDomainData() {} } }
    createGain() { return node() }
    createMediaStreamSource() { return node() }
  })
  t.after(stopMicrophoneTest)
  return { stoppedTracks }
}

test('leaving one set of audio controls stops only a microphone test it started', async t => {
  const { stoppedTracks } = installMicrophone(t)
  const settingsControls = {}
  const menuControls = {}

  await startMicrophoneTest(settingsControls)
  assert.equal(audioState.microphoneTestStatus, 'active')

  stopOwnedMicrophoneTest(menuControls)
  assert.equal(audioState.microphoneTestStatus, 'active')
  assert.equal(stoppedTracks.length, 0)

  stopOwnedMicrophoneTest(settingsControls)
  assert.equal(audioState.microphoneTestStatus, 'idle')
  assert.equal(stoppedTracks.length, 1)
})

test('a pointerdown anywhere leaves a microphone test alone while the audio menu is closed', async t => {
  const listeners = new Map()
  const document = {
    addEventListener: (type, listener) => listeners.set(type, listener),
    removeEventListener: type => listeners.delete(type)
  }
  const AudioSettingsMenu = await loadComponent(
    new URL('../src/components/AudioSettingsMenu.vue', import.meta.url),
    { globals: { document } }
  )
  defineGlobal(t, 'document', document)
  const { unmount } = mountComponent(AudioSettingsMenu, { plugins: [i18n] })
  t.after(unmount)
  t.after(() => { audioState.microphoneTestStatus = 'idle' })
  await nextTick()

  // The Settings page's own test is running when its Stop button is pressed.
  audioState.microphoneTestStatus = 'active'
  listeners.get('pointerdown')({ target: { parent: null } })

  assert.equal(audioState.microphoneTestStatus, 'active')
})
