import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'
import { nextTick } from 'vue'
import { createMemoryHistory, createRouter } from 'vue-router'
import { gateway } from '../src/api/client.ts'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { answerConfirmation, confirmationState } from '../src/state/confirmation.ts'
import { resetWorkspaceState } from '../src/state/workspace.ts'
import {
  contactImportFailureStopsImport,
  parseVCard,
  planContactImport,
  previewContactImport,
  serializeContactsToVCard
} from '../src/utils/contactTransfer.ts'
import {
  GOOGLE_CONTACTS_SCOPE,
  fetchGoogleContacts,
  validGoogleClientID
} from '../src/utils/googleContacts.ts'
import { i18n, translate } from '../src/i18n/index.ts'
import { findNodes, hasClass, loadComponent, mountComponent } from './helpers/component-harness.mjs'

test('vCard transfer preserves contact identity, phones, notes, and embedded avatars', () => {
  const avatar = 'data:image/png;base64,iVBORw0KGgo='
  const source = [
    'BEGIN:VCARD',
    'VERSION:3.0',
    'FN:Alex Rowan',
    'TEL;TYPE=CELL:(202) 555-0103',
    'NOTE:Demo contact\\nPrimary contact',
    'PHOTO;ENCODING=b;TYPE=PNG:iVBORw0KGgo=',
    'END:VCARD'
  ].join('\r\n')

  const { contacts } = parseVCard(source, 'US')
  assert.equal(contacts.length, 1)
  assert.equal(contacts[0]?.display_name, 'Alex Rowan')
  assert.equal(contacts[0]?.phones[0]?.number, '+12025550103')
  assert.equal(contacts[0]?.phones[0]?.label, translate('contacts.mobile'))
  assert.equal(contacts[0]?.notes, 'Demo contact\nPrimary contact')
  assert.equal(contacts[0]?.avatar, avatar)

  const exported = serializeContactsToVCard([{
    id: 'contact-1',
    display_name: contacts[0].display_name,
    avatar,
    favorite: false,
    notes: contacts[0].notes,
    phones: [{
      id: 'phone-1',
      label: 'Mobile',
      number: '+1 202 555 0103',
      normalized_number: '+12025550103',
      region: 'US',
      primary: true
    }]
  }])
  assert.match(exported, /FN:Alex Rowan/)
  assert.match(exported, /TEL;TYPE=CELL:\+12025550103/)
  assert.match(exported, /PHOTO;ENCODING=b;TYPE=PNG:iVBORw0KGgo=/)
})

test('vCard transfer falls back to the structured Apple contact name', () => {
  const { contacts } = parseVCard([
    'BEGIN:VCARD',
    'VERSION:3.0',
    'N:Rowan;Alex;;;',
    'TEL;TYPE=CELL:+12025550103',
    'END:VCARD'
  ].join('\r\n'))

  assert.equal(contacts[0]?.display_name, 'Alex Rowan')
})

test('vCard 2.1 quoted-printable values decode in their declared charset', () => {
  const { contacts } = parseVCard([
    'BEGIN:VCARD',
    'VERSION:2.1',
    'N;CHARSET=UTF-8;ENCODING=QUOTED-PRINTABLE:=E5=BC=A0;=E4=B8=89;;;',
    'FN;CHARSET=UTF-8;ENCODING=QUOTED-PRINTABLE:=E5=BC=A0=E4=B8=89',
    'TEL;CELL:+12025550103',
    // A trailing '=' is a soft line break: the value continues on the next line.
    'NOTE;CHARSET=UTF-8;ENCODING=QUOTED-PRINTABLE:=E6=9D=A5=E8=87=AA=',
    '=E5=8C=97=E4=BA=AC=0A=',
    'Line two',
    'END:VCARD',
    'BEGIN:VCARD',
    'VERSION:2.1',
    'FN;CHARSET=GBK;QUOTED-PRINTABLE:=C0=EE=CB=C4',
    'TEL;CELL:+12025550104',
    'END:VCARD'
  ].join('\r\n'))

  assert.equal(contacts[0]?.display_name, '张三')
  assert.equal(contacts[0]?.notes, '来自北京\nLine two')
  assert.equal(contacts[0]?.phones[0]?.number, '+12025550103')
  assert.equal(contacts[1]?.display_name, '李四')
})

test('quoted-printable text goes on with the space that begins its next line', () => {
  const { contacts } = parseVCard([
    'BEGIN:VCARD',
    'VERSION:2.1',
    'FN;ENCODING=QUOTED-PRINTABLE:Alex=',
    ' Rowan',
    'NOTE;CHARSET=UTF-8;ENCODING=QUOTED-PRINTABLE:=E6=9D=A5=E8=87=AA=',
    '\t=E5=8C=97=E4=BA=AC=',
    ' and Tokyo',
    'TEL;CELL:+12025550103',
    'END:VCARD',
    // Elsewhere a leading space only marks a continued line.
    'BEGIN:VCARD',
    'VERSION:3.0',
    'FN:Sam Row',
    ' an',
    'TEL:+12025550104',
    'END:VCARD'
  ].join('\r\n'))

  assert.deepEqual(contacts.map(contact => [contact.display_name, contact.notes]), [
    ['Alex Rowan', '来自\t北京 and Tokyo'],
    ['Sam Rowan', undefined]
  ])
})

test('vCard text in an unknown encoding or charset is rejected instead of imported raw', () => {
  const card = line => ['BEGIN:VCARD', 'VERSION:2.1', line, 'TEL:+12025550103', 'END:VCARD'].join('\r\n')

  assert.throws(() => parseVCard(card('FN;ENCODING=BASE64:5byg5LiJ')), /unsupported encoding: BASE64/)
  assert.throws(() => parseVCard(card('FN;CHARSET=X-UNKNOWN;ENCODING=QUOTED-PRINTABLE:=E5')))
  assert.throws(() => parseVCard(card('FN;ENCODING=QUOTED-PRINTABLE:=ZZ')), /invalid escape/)
})

test('imports update a single phone owner and preserve ModemDeck-only preferences', () => {
  const existing = {
    id: 'contact-1',
    display_name: 'Alex',
    avatar: 'data:image/png;base64,AAAA',
    favorite: true,
    notes: 'Local note',
    preferred_line_id: 'line-main',
    revision: 4,
    phones: [{
      id: 'phone-1',
      label: 'Mobile',
      number: '(202) 555-0103',
      normalized_number: '+12025550103',
      region: 'US',
      primary: true
    }]
  }
  const plan = planContactImport({
    display_name: 'Alex Rowan',
    phones: [
      { label: 'Mobile', number: '+12025550103' },
      { label: 'Work', number: '+12025550105' }
    ]
  }, [existing])

  assert.equal(plan.conflict, false)
  assert.equal(plan.existing?.id, 'contact-1')
  assert.equal(plan.input?.display_name, 'Alex Rowan')
  assert.equal(plan.input?.favorite, true)
  assert.equal(plan.input?.preferred_line_id, 'line-main')
  assert.equal(plan.input?.revision, 4)
  assert.equal(plan.input?.phones.length, 2)
})

test('Google contact conversion uses read-only scope and canonical phone numbers', async () => {
  assert.equal(
    GOOGLE_CONTACTS_SCOPE,
    'https://www.googleapis.com/auth/contacts.readonly'
  )
  assert.equal(
    validGoogleClientID('123456789-example.apps.googleusercontent.com'),
    true
  )
  const { contacts, skipped } = await fetchGoogleContacts('token', 'US', async () => Response.json({
    connections: [
      {
        names: [{ displayName: 'Alex Rowan' }],
        phoneNumbers: [{
          canonicalForm: '+12025550103',
          value: '(202) 555-0103',
          formattedType: 'Mobile'
        }]
      },
      { names: [{ displayName: 'Service line' }], phoneNumbers: [{ value: '10086' }] }
    ]
  }))
  assert.deepEqual(contacts.map(contact => [contact.display_name, contact.phones[0].number]), [
    ['Alex Rowan', '+12025550103']
  ])
  assert.equal(skipped, 1)
})

test('contact transfer exists only in settings, not on the contacts page', async () => {
  const [settings, panel, contacts] = await Promise.all([
    readFile(new URL('../src/views/SettingsView.vue', import.meta.url), 'utf8'),
    readFile(new URL('../src/components/ContactSyncSettings.vue', import.meta.url), 'utf8'),
    readFile(new URL('../src/views/ContactsView.vue', import.meta.url), 'utf8')
  ])

  assert.match(settings, /^  contacts: [A-Z]\w+,?$/m)
  assert.match(settings, /<ContactSyncSettings/)
  assert.match(panel, /requestGoogleContactsToken/)
  assert.match(panel, /parseVCard/)
  assert.match(panel, /serializeContactsToVCard/)
  assert.doesNotMatch(contacts, /ContactSyncSettings|parseVCard|importVCard|exportVCard/)
})

test('an import is counted before anything is written and waits for confirmation', async () => {
  const existing = {
    id: 'contact-1',
    display_name: 'Alex',
    favorite: false,
    revision: 1,
    phones: [{ id: 'phone-1', label: 'Mobile', number: '+12025550103', normalized_number: '+12025550103', region: 'US', primary: true }]
  }
  const other = {
    id: 'contact-2',
    display_name: 'Sam',
    favorite: false,
    revision: 1,
    phones: [{ id: 'phone-2', label: 'Mobile', number: '+12025550104', normalized_number: '+12025550104', region: 'US', primary: true }]
  }
  const preview = previewContactImport({
    contacts: [
      { display_name: 'Alex Rowan', phones: [{ label: 'Mobile', number: '+12025550103' }] },
      { display_name: 'New Person', phones: [{ label: 'Mobile', number: '+12025550109' }] },
      { display_name: 'Shared', phones: [{ label: 'A', number: '+12025550103' }, { label: 'B', number: '+12025550104' }] },
      { display_name: 'No phone', phones: [] }
    ],
    skipped: 0
  }, [existing, other])
  assert.deepEqual(preview, { created: 1, updated: 1, skipped: 2 })

  const settings = await readFile(new URL('../src/components/ContactSyncSettings.vue', import.meta.url), 'utf8')
  const importBody = settings.slice(settings.indexOf('async function importContacts'))
  const confirmation = importBody.indexOf('requestConfirmation(')
  const write = importBody.indexOf('saveContact(')
  assert.ok(confirmation > 0 && write > confirmation, 'the confirmation must come before the first write')
  assert.match(importBody, /if \(!confirmed\) return null/)
})

test('an import counts what it leaves out as skipped, before and after it runs', async t => {
  resetWorkspaceState()
  const original = { ...gateway }
  Object.assign(gateway, createFixtureGateway())
  const window = Object.assign(new EventTarget(), {
    localStorage: { getItem: () => null }, location: { origin: 'https://deck.example' }
  })
  globalThis.window = window
  const settings = await loadComponent(
    new URL('../src/components/ContactSyncSettings.vue', import.meta.url), { globals: { window } }
  )
  const router = createRouter({ history: createMemoryHistory(), routes: [{ path: '/', component: settings }] })
  const { container, unmount } = mountComponent(settings, { plugins: [i18n, router] })
  t.after(() => {
    unmount()
    delete globalThis.window
    Object.assign(gateway, original)
    resetWorkspaceState()
  })
  const settle = async () => { await new Promise(resolve => setTimeout(resolve, 20)); await nextTick() }

  const file = new File([[
    'BEGIN:VCARD', 'VERSION:3.0', 'FN:Service line', 'TEL:10086', 'END:VCARD',
    'BEGIN:VCARD', 'VERSION:3.0', 'FN:Alex Rowan', 'TEL:+12025550163', 'TEL:95588', 'TEL:', 'END:VCARD',
    'BEGIN:VCARD', 'VERSION:3.0', 'FN:Sam Rowan', 'TEL:+12025550164', 'TEL:+1 (202) 555-0164', 'END:VCARD',
    'BEGIN:VCARD', 'VERSION:3.0', 'FN:Kim Rowan', 'TEL:ask Alex', 'EMAIL:kim@example.com', 'END:VCARD'
  ].join('\r\n')], 'contacts.vcf')
  findNodes(container, node => node.props?.type === 'file')[0].props.onChange({ currentTarget: { files: [file] } })
  await settle()

  // Two contacts have no usable number, and one loses its short number.
  const counts = { created: 2, updated: 0, skipped: 3 }
  assert.equal(confirmationState.request?.message, translate('contactSync.importConfirmMessage', counts))
  answerConfirmation(true)
  await settle()
  const [notice] = findNodes(container, node => hasClass(node, 'contact-sync-notice'))
  assert.equal(
    findNodes(notice, node => node.tag === 'span')[0].text,
    translate('contactSync.importSummary', { ...counts, failed: 0 })
  )
})

test('an import stops on a failure that would repeat for every contact', async () => {
  const apiError = status => Object.assign(new Error('failed'), { status })
  for (const status of [400, 404, 409, 422]) {
    assert.equal(contactImportFailureStopsImport(apiError(status)), false, `HTTP ${status} is about one contact`)
  }
  for (const error of [apiError(0), apiError(401), apiError(403), apiError(429), apiError(500), apiError(503), new Error('offline'), null]) {
    assert.equal(contactImportFailureStopsImport(error), true)
  }

  const settings = await readFile(new URL('../src/components/ContactSyncSettings.vue', import.meta.url), 'utf8')
  assert.match(settings, /if \(contactImportFailureStopsImport\(error\)\) \{[\s\S]*?unprocessed: pending\.length - position/)
  assert.match(settings, /if \(result\.unprocessed > 0\) \{[\s\S]*?error\.value = t\('contactSync\.importStopped'/)
})
