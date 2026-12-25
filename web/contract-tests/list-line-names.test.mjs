import assert from 'node:assert/strict'
import test from 'node:test'
import { createFixtureGateway } from '../src/api/fixture.ts'
import { mountListPage } from './helpers/list-pages.mjs'

// The demo server has records of two lines; those with Casey Morgan came over the second one.
const demo = await createFixtureGateway().getBootstrap()
const [main] = demo.lines

for (const page of ['messages', 'calls', 'recordings', 'dashboard']) {
  test(`${page}: only what a removed line has left behind names its line while a single line is in use`, async t => {
    const list = await mountListPage(t, page, { getBootstrap: async () => ({ ...demo, lines: [main] }) })
    const rows = list.rows()
    assert.ok(rows.length > 1)
    for (const row of rows) {
      if (row.includes('Casey')) assert.match(row, /Line B/)
      else assert.doesNotMatch(row, /Line/)
    }
  })

  test(`${page}: no row names its line while the only modem restarts`, async t => {
    const rows = (await mountListPage(t, page, { getBootstrap: async () => ({ ...demo, lines: [] }) })).rows()
    assert.ok(rows.length > 1)
    for (const row of rows) assert.doesNotMatch(row, /Line/)
  })

  test(`${page}: every row names its line while several are in use`, async t => {
    const rows = (await mountListPage(t, page)).rows()
    assert.ok(rows.length > 1)
    for (const row of rows) assert.match(row, row.includes('Casey') ? /Line B/ : /Line A/)
  })
}
