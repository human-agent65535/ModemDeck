import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { bootstrapResource, refreshThreads } from '../src/state/workspace.ts'
import { flushView, mountMessagesView } from './helpers/messages-view.mjs'

const messagesView = new URL('../src/views/MessagesView.vue', import.meta.url)
const workspace = new URL('../src/state/workspace.ts', import.meta.url)

test('existing conversations stay pinned to their original line', async () => {
  const source = await readFile(messagesView, 'utf8')
  const workspaceSource = await readFile(workspace, 'utf8')

  // Replies resolve only lines attached now (no retired-catalog fallback, untrimmed key).
  assert.match(source, /attachedLineForKey\(selectedThread\.value\.line_id\)/)
  assert.match(workspaceSource, /export function attachedLineForKey[\s\S]*?lineWithKey\(bootstrapResource\.data\?\.lines \|\| \[\], key\)/)
  assert.match(workspaceSource, /lines\.find\(line => lineKey\(line\) === key\)/)
  assert.doesNotMatch(source, /thread\.(?:local_phone|imsi|iccid)/)
  assert.match(
    source,
    /const activeLine = computed\(\(\) =>[\s\S]*composingNew\.value[\s\S]*selectedLine\.value[\s\S]*attachedLineForKey\(selectedThread\.value\.line_id\)/
  )
  assert.match(source, /lineTagLine\(lineForKey\(thread\.line_id\), thread\.line_id\)/)
  assert.doesNotMatch(source, /replyLineThreadKey/)
  assert.match(
    source,
    /<template v-if="composingNew">[\s\S]*?<LineSelector[\s\S]*?v-model="selectedLineKey"[\s\S]*?compact/
  )
  assert.doesNotMatch(
    source,
    /<footer class="message-composer">[\s\S]*?<LineSelector/
  )
})

test('a reply goes out from the line of its conversation, or not at all', async t => {
  const page = await mountMessagesView(t)
  const { lines } = bootstrapResource.data
  const [, second] = lines
  const [, thread] = page.threads
  thread.line_id = second.id
  await refreshThreads()
  await page.open('B')
  await page.send('reply')
  assert.deepEqual(page.sends.map(({ input }) => [input.line_id, input.to]), [[second.id, thread.peer]])

  bootstrapResource.data.lines = lines.filter(line => line !== second)
  await page.write('and another')
  await assert.rejects(page.press('Send'), /can be pressed/)
})

test('Enter sends, while Shift+Enter and an input method keep writing', async t => {
  const page = await mountMessagesView(t)
  await page.write('hello')
  const enter = async event => {
    page.input.props.onKeydown({ key: 'Enter', preventDefault() {}, ...event })
    await flushView()
  }
  for (const event of [{ shiftKey: true }, { isComposing: true }, { keyCode: 229 }]) await enter(event)
  assert.equal(page.sends.length, 0)
  await enter({})
  assert.deepEqual(page.sends.map(send => send.input.content), ['hello'])
})

test('message loads and post-send reconciliation use backend line identity', async () => {
  const source = await readFile(workspace, 'utf8')

  assert.match(source, /function messageQueryForThread\(thread: MessageThread\)/)
  assert.match(source, /line_id: thread\.line_id/)
  assert.match(source, /peer: thread\.peer/)
  assert.match(source, /gateway\.listMessages\(messageQueryForThread\(thread\)\)/)
  assert.match(source, /await refreshThreads\(\)\s*return sent/)
  assert.match(source, /thread\.line_id === sent\.line_id/)
  assert.match(
    source,
    /normalizedPhoneIdentity\(thread\.peer\) === normalizedPhoneIdentity\(sent\.peer\)/
  )
  assert.doesNotMatch(source, /thread\.(?:local_phone|imsi|iccid)/)
  assert.doesNotMatch(source, /const key = `\$\{sent\.iccid\}\|\$\{sent\.peer\}`/)
})

test('new messages retain contact preference then global default resolution', async () => {
  const source = await readFile(messagesView, 'utf8')

  assert.match(source, /resolveCommunicationTarget\('message', \{/)
  assert.match(source, /contextKey: composeContextLineKey\.value/)
  assert.match(source, /preferredLineID: selectedRecipientPreferredLineID\.value/)
  assert.match(source, /number: newRecipient\.value/)
  assert.match(source, /if \(!force && lineSelectionOverridden\.value\) return/)
  assert.match(source, /if \(composingNew\.value\) lineSelectionOverridden\.value = true/)
  assert.match(source, /function chooseRecipient[\s\S]*?syncComposeLine\(\)/)
  assert.doesNotMatch(source, /function chooseRecipient[\s\S]*?syncComposeLine\(true\)/)
  assert.match(source, /messageReturnRoute\(composeReturnThreadKey\)/)
  assert.match(
    source,
    /<template v-if="composingNew" #leading>[\s\S]*class="icon-button mobile-compose-cancel"[\s\S]*t\('messages\.cancelNew'\)/
  )
  assert.doesNotMatch(source, /'mobile-back'|t\('messages\.back'\)/)
})

test('the field for a message grows with its text', async () => {
  const source = await readFile(messagesView, 'utf8')

  assert.match(source, /const composerInput = ref<HTMLTextAreaElement \| null>\(null\)/)
  assert.match(source, /function resizeComposer\(\): void[\s\S]*?input\.style\.height = 'auto'/)
  assert.match(source, /resizeComposer\(\)[\s\S]*?input\.style\.overflowY = input\.scrollHeight > maxHeight \? 'auto' : 'hidden'/)
  assert.match(source, /ref="composerInput"[\s\S]*?@input="resizeComposer"/)
})
