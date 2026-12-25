import assert from 'node:assert/strict'
import test from 'node:test'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { mountShell, settle } from './helpers/app-shell.mjs'
import { findNodes, hasClass, loadComponent, renderAllSlots, textOf } from './helpers/component-harness.mjs'

const globals = { window: globalThis.window, document: globalThis.document }
const LineList = await loadComponent(new URL('../src/components/settings/SettingsLineScopeList.vue', import.meta.url), { globals })
const Settings = await loadComponent(new URL('../src/components/UserSettingsPanel.vue', import.meta.url), {
  components: {
    './settings/SettingsLineScopeList.vue': LineList,
    './settings/SettingsLoadBoundary.vue': renderAllSlots, './settings/SettingsMasterDetail.vue': renderAllSlots
  },
  globals
})
const nothingToSee = /won.t see any messages or calls/

async function open(t, lineCount, path = '/settings/users?newUser=1') {
  const created = []
  const { getBootstrap, createMember } = createFixtureGateway({ lineCount })
  const shell = await mountShell(t, path, {
    getBootstrap, createMember: input => { created.push(input); return createMember(input) }
  }, { settings: Settings })
  await settle(); await settle()
  const inputs = type => shell.nodes(node => node.tag === 'input' && node.props.type === type)
  const [footer] = shell.byClass('settings-form-actions')
  const [save] = findNodes(footer, node => node.tag === 'button' && node.props.type === 'submit')
  return {
    created,
    lines: () => findNodes(shell.byClass('user-lines')[0], node => node.tag === 'input').map(node => Boolean(node.props.checked)),
    async tick(index, checked) {
      findNodes(shell.byClass('user-lines')[0], node => node.tag === 'input')[index].props.onChange({ target: { checked }, currentTarget: { checked } })
      await settle()
    },
    async fill(name, password) {
      shell.nodes(node => node.tag === 'input' && node.props.autocomplete === 'off')[0].props['onUpdate:modelValue'](name)
      inputs('password')[0].props['onUpdate:modelValue'](password)
      await settle()
    },
    async submit() { await shell.nodes(node => node.tag === 'form')[0].props.onSubmit({ preventDefault() {} }); await settle() },
    errors: () => findNodes(footer, node => hasClass(node, 'field-error')).map(node => textOf(node).trim()),
    says: () => textOf(footer),
    canSave: () => !save.props.disabled
  }
}

test('the only line there is, is ticked for a new user', async t => {
  const form = await open(t, 1)
  assert.deepEqual(form.lines(), [true])
  assert.doesNotMatch(form.says(), nothingToSee)
  await form.fill('robin', 'correct horse battery')
  await form.submit()
  assert.deepEqual(form.created.map(({ line_ids: lines }) => lines.length), [1])
})

test('without a line it says what that means, and saves all the same', async t => {
  const form = await open(t, 2)
  assert.deepEqual(form.lines(), [false, false])
  assert.match(form.says(), nothingToSee)
  await form.tick(1, true)
  assert.doesNotMatch(form.says(), nothingToSee)
  await form.tick(1, false)
  await form.fill('robin', 'correct horse battery')
  assert.match(form.says(), nothingToSee)
  assert.equal(form.canSave(), true)
  await form.submit()
  assert.deepEqual(form.created.map(({ line_ids: lines }) => lines.length), [0])
})

test('a new form does not complain before anything has been entered', async t => {
  const form = await open(t, 2)
  assert.deepEqual([form.errors(), form.canSave()], [[], false])
  await form.fill('', 'short')
  assert.deepEqual(form.errors(), ['Enter a username'])
})

test('an administrator has every line, so nothing is said about lines', async t => {
  const form = await open(t, 2, '/settings/users?user=user_admin')
  assert.doesNotMatch(form.says(), nothingToSee)
})
