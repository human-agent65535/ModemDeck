import assert from 'node:assert/strict'
import test from 'node:test'
import { useMessageComposer } from '../src/composables/useMessageComposer.ts'
import { resetMessageDrafts } from '../src/state/messageDrafts.ts'

const blank = { recipient: '', name: '', lineKey: '' }
const toFriend = { ...blank, recipient: '+12025550101' }
test.beforeEach(resetMessageDrafts)

test('a draft has one owner across thread changes, composing new and cancellation', () => {
  const c = useMessageComposer()
  c.openThread('A'); c.text.value = 'old'
  c.openThread('B'); c.text.value = 'B draft'
  c.openThread('A'); c.text.value = 'edited'
  c.openCompose(blank); c.text.value = 'new message'
  c.openThread('A')
  assert.equal(c.text.value, 'edited')
  c.openThread('B')
  assert.equal(c.text.value, 'B draft')
  c.openCompose(toFriend)
  assert.equal(c.text.value, '')
  c.openCompose(blank)
  assert.equal(c.text.value, 'new message')
  c.close(); c.openCompose(blank)
  assert.equal(c.text.value, '')
})

test('a new message for a contact never opens with another recipient', () => {
  const c = useMessageComposer()
  c.openCompose(toFriend); c.text.value = 'on my way'
  c.openThread('A'); c.openCompose(toFriend)
  assert.equal(c.text.value, 'on my way')
  c.recipient.value = '+12025550102'
  c.openThread('A'); c.openCompose(toFriend)
  assert.equal(c.recipient.value, toFriend.recipient)
  assert.equal(c.text.value, '')
})

test('another page shows the same draft', () => {
  const c = useMessageComposer()
  c.openThread('A'); c.text.value = 'half a sentence'
  const other = useMessageComposer()
  other.openThread('A')
  assert.equal(other.text.value, 'half a sentence')
  c.dispose()
  other.text.value = 'a sentence'
  assert.equal(c.isCurrent(c.presentation()), false)
  assert.equal(other.text.value, 'a sentence')
})
