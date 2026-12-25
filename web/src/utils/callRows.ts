import type { CallRecord } from '../api/types'
import { translate } from '../i18n'
import { phoneIdentitiesMatch } from './lineIdentity'

/** What a row in a list of calls stands for: one call, or a day's missed ones in a row from one caller, the latest first. */
export type CallRow = [latest: CallRecord, ...earlier: CallRecord[]]

/** The rows of a list of these calls, the latest on top. */
export function callRows(calls: readonly CallRecord[]): CallRow[] {
  const rows: CallRow[] = []
  const latestFirst = [...calls].sort((a, b) => Date.parse(b.started_at) - Date.parse(a.started_at))
  for (const call of latestFirst) {
    const row = rows.at(-1)
    if (row && missedAgain(row[0], call)) row.push(call)
    else rows.push([call])
  }
  return rows
}

function missedAgain(latest: CallRecord, call: CallRecord): boolean {
  return (
    latest.missed &&
    call.missed &&
    latest.line_id === call.line_id &&
    phoneIdentitiesMatch(latest.remote_number, call.remote_number) &&
    new Date(latest.started_at).toDateString() === new Date(call.started_at).toDateString()
  )
}

export function isFavoriteRow(row: CallRow): boolean {
  return row.every(call => call.favorite)
}

export function hasUnreadCall(calls: readonly CallRecord[]): boolean {
  return calls.some(call => call.missed && !call.read)
}

export function callRowDeletionMessage(row: CallRow, name: string): string {
  if (row.length > 1) return translate('calls.deleteMissedMessage', { name, count: row.length })
  return translate(
    row[0].has_recordings ? 'calls.deleteConfirmWithRecordings' : 'calls.deleteConfirmMessage',
    { name }
  )
}
