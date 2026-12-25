import assert from 'node:assert/strict'
import { execFile } from 'node:child_process'
import { mkdtemp, readFile, rm } from 'node:fs/promises'
import os from 'node:os'
import path from 'node:path'
import { promisify } from 'node:util'
import test from 'node:test'
import { fileURLToPath } from 'node:url'

const run = promisify(execFile)
const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)))

test('media exchange retries preserve the offer, deadline and hangup cancellation', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  // The retry under test is the one the outgoing call commit goes through.
  const audio = await readFile(path.join(root, 'ios/App/App/ModemDeckCallAudio.swift'), 'utf8')
  assert.match(audio, /let exchange = ModemDeckMediaRequest\(queue: queue\)[\s\S]*?exchange\.start\(commit, deadline:/)
  assert.match(audio, /commitExchange\?\.cancel\(\); commitExchange = nil/)
  const temporary = await mkdtemp(path.join(os.tmpdir(), 'modemdeck-media-request-test-'))
  try {
    const executable = path.join(temporary, 'media-request-tests')
    const env = { ...process.env, DEVELOPER_DIR: '/Applications/Xcode.app/Contents/Developer' }
    await run('xcrun', ['swiftc', '-swift-version', '5', '-parse-as-library',
      path.join(root, 'ios/App/App/ModemDeckDiagnostics.swift'),
      path.join(root, 'ios/App/App/ModemDeckMediaRequest.swift'),
      path.join(root, 'tests/media-request.swift'), '-o', executable], { env })
    const { stdout } = await run(executable, [], { env, timeout: 10_000 })
    assert.match(stdout, /7 media request behavior tests passed/)
  } finally { await rm(temporary, { recursive: true, force: true }) }
})

test('all native diagnostics honor consent, redaction, retries, persistence and pairing isolation', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  const temporary = await mkdtemp(path.join(os.tmpdir(), 'modemdeck-diagnostics-test-'))
  try {
    const executable = path.join(temporary, 'diagnostics-tests')
    const env = { ...process.env, DEVELOPER_DIR: process.env.DEVELOPER_DIR || '/Applications/Xcode.app/Contents/Developer' }
    await run('xcrun', ['swiftc', '-swift-version', '5', '-parse-as-library',
      path.join(root, 'ios/App/App/ModemDeckDiagnostics.swift'),
      path.join(root, 'tests/diagnostics.swift'), '-o', executable
    ], { env })
    const { stdout } = await run(executable, [], { env, timeout: 15_000, maxBuffer: 2 * 1024 * 1024 })
    assert.match(stdout, /8 diagnostics behavior tests passed/)
  } finally { await rm(temporary, { recursive: true, force: true }) }
})

test('foreground recovery executes automatic retries, coalescing and cancellation', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  const temporary = await mkdtemp(path.join(os.tmpdir(), 'modemdeck-recovery-test-'))
  try {
    const executable = path.join(temporary, 'recovery-tests')
    const env = { ...process.env, DEVELOPER_DIR: process.env.DEVELOPER_DIR || '/Applications/Xcode.app/Contents/Developer' }
    await run('xcrun', ['swiftc', '-swift-version', '6', '-parse-as-library',
      path.join(root, 'ios/App/App/ModemDeckConnectionRecovery.swift'),
      path.join(root, 'tests/connection-recovery.swift'), '-o', executable
    ], { env })
    const { stdout } = await run(executable, [], { env, timeout: 10_000 })
    assert.match(stdout, /6 connection recovery behavior tests passed/)
  } finally {
    await rm(temporary, { recursive: true, force: true })
  }
})

test('a path segment never lets an identifier reach another endpoint', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  const { readFile, writeFile } = await import('node:fs/promises')
  const api = await readFile(path.join(root, 'ios/App/App/ModemDeckAPI.swift'), 'utf8')
  const start = api.indexOf('func modemDeckPathSegment(')
  const end = api.indexOf('\n}\n', start)
  assert.ok(start >= 0 && end > start, 'modemDeckPathSegment is missing')

  // Every identifier that goes into a request path uses the one function.
  for (const file of ['ModemDeckAPI.swift', 'ModemDeckCallAudio.swift', 'ModemDeckNative.swift',
    'ModemDeckSession.swift']) {
    const source = await readFile(path.join(root, 'ios/App/App', file), 'utf8')
    assert.doesNotMatch(source, /urlPathAllowed/, `${file} builds a path segment by hand`)
  }

  const temporary = await mkdtemp(path.join(os.tmpdir(), 'modemdeck-path-segment-test-'))
  try {
    const sourceFile = path.join(temporary, 'main.swift')
    await writeFile(sourceFile, `import Foundation
${api.slice(start, end + 3)}
let cases: [(String, String)] = [
  ("call_0123abcDEF-._~", "call_0123abcDEF-._~"),
  ("a/b", "a%2Fb"),
  ("../active", "..%2Factive"),
  ("..", "%2E%2E"),
  (".", "%2E"),
  ("id?x=1#y", "id%3Fx%3D1%23y"),
  ("a b%", "a%20b%25"),
  ("线路", "%E7%BA%BF%E8%B7%AF"),
  ("", "")
]
for (input, expected) in cases {
  precondition(modemDeckPathSegment(input) == expected, "\\(input) -> \\(modemDeckPathSegment(input))")
}
print("path segment cases passed")
`)
    const executable = path.join(temporary, 'path-segment-tests')
    const env = { ...process.env, DEVELOPER_DIR: process.env.DEVELOPER_DIR || '/Applications/Xcode.app/Contents/Developer' }
    await run('xcrun', ['swiftc', '-swift-version', '5', sourceFile, '-o', executable], { env })
    const { stdout } = await run(executable, [], { env, timeout: 10_000 })
    assert.match(stdout, /path segment cases passed/)
  } finally { await rm(temporary, { recursive: true, force: true }) }
})

// Shared pure helpers: each test compiles the product declaration with a small Swift main and
// pins every behaviour that differed between the copies it replaced.
function swiftDeclaration(source, marker) {
  const start = source.indexOf(marker)
  assert.ok(start >= 0, `missing ${marker}`)
  const body = source.indexOf('{', start)
  let depth = 0
  for (let index = body; index < source.length; index++) {
    if (source[index] === '{') depth++
    if (source[index] === '}' && --depth === 0) return source.slice(start, index + 1)
  }
  assert.fail(`unclosed ${marker}`)
}

async function runSwiftHelper(name, declarations, main) {
  const { writeFile } = await import('node:fs/promises')
  const temporary = await mkdtemp(path.join(os.tmpdir(), `modemdeck-${name}-test-`))
  try {
    const sourceFile = path.join(temporary, 'helpers.swift')
    await writeFile(sourceFile, `import Foundation\n${declarations.join('\n')}\n${main}\n`)
    const executable = path.join(temporary, name)
    const env = { ...process.env, DEVELOPER_DIR: process.env.DEVELOPER_DIR || '/Applications/Xcode.app/Contents/Developer' }
    await run('xcrun', ['swiftc', '-swift-version', '5', '-parse-as-library', sourceFile, '-o', executable], { env })
    const { stdout } = await run(executable, [], { env, timeout: 10_000 })
    return stdout
  } finally { await rm(temporary, { recursive: true, force: true }) }
}

async function productSource(file) {
  const { readFile } = await import('node:fs/promises')
  return readFile(path.join(root, 'ios/App/App', file), 'utf8')
}

test('the early end badge applies only to decoded ready recording segments with a failure code', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  const [api, calls] = await Promise.all([
    productSource('ModemDeckAPI.swift'), productSource('ModemDeckCallViews.swift')
  ])
  const stdout = await runSwiftHelper('recording-early-end', [
    swiftDeclaration(api, 'struct ModemDeckRecordingSegment:'),
    swiftDeclaration(calls, 'private extension ModemDeckRecordingSegment')
  ], `@main struct Main { static func main() throws {
  let decoder = JSONDecoder()
  decoder.keyDecodingStrategy = .convertFromSnakeCase
  let cases: [(String, String?, Bool)] = [
    ("ready", "endpoint_io", true),
    ("ready", nil, false),
    ("ready", "", false),
    ("failed", "no_audio", false)
  ]
  for (status, code, expected) in cases {
    var segment: [String: Any] = [
      "id": "segment", "call_id": "call", "segment_index": 1, "status": status,
      "created_at": "2026-12-04T09:00:00Z", "duration_ms": 1000, "size_bytes": 200
    ]
    if let code { segment["failure_code"] = code }
    let data = try JSONSerialization.data(withJSONObject: segment)
    let decoded = try decoder.decode(ModemDeckRecordingSegment.self, from: data)
    precondition(decoded.endedEarly == expected)
  }
  print("recording early end cases passed")
} }`)
  assert.match(stdout, /recording early end cases passed/)
})

test('shared date text accepts both timestamp forms and writes lengths of time', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  const app = await productSource('ModemDeckApp.swift')
  const stdout = await runSwiftHelper('date-text', [
    swiftDeclaration(app, 'enum ModemDeckDateText')
  ], `@main struct Main { static func main() {
  func check(_ actual: String, _ expected: String) { precondition(actual == expected, "\\(actual) != \\(expected)") }
  // Every form any former copy accepted: with or without fractional seconds, Z or an offset.
  let second = Date(timeIntervalSince1970: 1_762_916_645)
  precondition(ModemDeckDateText.date("2025-11-12T03:04:05Z") == second)
  precondition(ModemDeckDateText.date("2025-11-12T12:04:05+09:00") == second)
  precondition(ModemDeckDateText.date("2025-11-12T03:04:05.250Z") == second.addingTimeInterval(0.25))
  precondition(ModemDeckDateText.date("2025-11-12T12:04:05.250000+09:00") == second.addingTimeInterval(0.25))
  for rejected in ["", "2025-11-12", "2025-11-12 03:04:05", "garbage"] {
    precondition(ModemDeckDateText.date(rejected) == nil, rejected)
  }
  // A conversation is put in order on the main thread, every time it is opened, refreshed or written in.
  let conversation = (0..<600).map { ModemDeckDateText.timestamp(second.addingTimeInterval(Double(($0 * 7_919) % 600) * 60), fractionalSeconds: false) }
  let started = Date()
  let ordered = conversation.sorted { ModemDeckDateText.date($0)! < ModemDeckDateText.date($1)! }
  precondition(ordered == conversation.sorted() && Date().timeIntervalSince(started) < 0.25, "\\(Date().timeIntervalSince(started)) seconds")
  // Written timestamps: the call state payload keeps milliseconds, the UAT fixture does not.
  let written = Date(timeIntervalSince1970: 1_700_000_000.25)
  check(ModemDeckDateText.timestamp(written, fractionalSeconds: true), "2023-11-14T22:13:20.250Z")
  check(ModemDeckDateText.timestamp(written, fractionalSeconds: false), "2023-11-14T22:13:20Z")
  // Call history, recordings and the position in one, on every screen the same: 1:12:15, never 72:15.
  for (seconds, text) in [(-5, "0:00"), (0, "0:00"), (65, "1:05"), (3_599, "59:59"), (3_600, "1:00:00"), (4_335, "1:12:15"), (36_005, "10:00:05")] {
    check(ModemDeckDateText.duration(seconds), text)
  }
  // The live call clock pads its minutes.
  for (seconds, text) in [(-5, "00:00"), (0, "00:00"), (65, "01:05"), (3_599, "59:59"), (3_725, "1:02:05")] {
    check(ModemDeckDateText.duration(seconds, style: .callClock), text)
  }
  print("date text cases passed")
} }`)
  assert.match(stdout, /date text cases passed/)
})

test('a conversation says when its messages came without a swipe', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  const app = await productSource('ModemDeckApp.swift')
  const stdout = await runSwiftHelper('message-headings', [
    swiftDeclaration(app, 'enum ModemDeckDateText')
  ], `@main struct Main { static func main() {
  let calendar = Calendar.current
  func moment(_ day: Date, _ hour: Int, _ minute: Int) -> String {
    ModemDeckDateText.timestamp(calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)!, fractionalSeconds: false)
  }
  let today = Date(), yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
  /// What stands above each message, from the first to the last.
  func above(_ messages: [String], chinese: Bool = true) -> [String?] {
    messages.indices.map { index in
      ModemDeckDateText.heading(above: messages[index], after: index == 0 ? nil : messages[index - 1]).map { heading in
        ModemDeckDateText.text(heading, messages[index], locale: Locale(identifier: chinese ? "zh_CN" : "en_US"),
          today: chinese ? "今天" : "Today", yesterday: chinese ? "昨天" : "Yesterday")
          .replacingOccurrences(of: "\\u{202F}", with: " ")
      }
    }
  }
  func check(_ actual: [String?], _ expected: [String?]) { precondition(actual == expected, "\\(actual) != \\(expected)") }

  // The first of a day, then again after an hour without any. A lively exchange stays uncluttered however long it is.
  let day = [moment(today, 9, 5), moment(today, 9, 50), moment(today, 10, 49), moment(today, 11, 49), moment(today, 11, 49)]
  check(above(day), ["今天 09:05", nil, nil, "11:49", nil])
  check(above(day, chinese: false), ["Today 9:05 AM", nil, nil, "11:49 AM", nil])
  // A new day is named even when little time has passed.
  check(above([moment(yesterday, 23, 50), moment(today, 0, 5)]), ["昨天 23:50", "今天 00:05"])
  // How a date is put together is the system's business; it has to say which day and when.
  let past = [2025, calendar.component(.year, from: today)].map { calendar.date(from: DateComponents(year: $0, month: 1, day: 2))! }
  for (day, starts) in zip(past, ["2025年1月2日", "1月2日"]) where !calendar.isDateInToday(day) && !calendar.isDateInYesterday(day) {
    let heading = above([moment(day, 12, 33), moment(day, 15, 0)])
    precondition(heading[0]!.hasPrefix(starts) && heading[0]!.hasSuffix("12:33") && heading[1] == "15:00", "\\(heading)")
  }
  let english = above([moment(past[0], 12, 33)], chinese: false)[0]!
  precondition(english.contains("Jan 2, 2025") && english.hasSuffix("12:33 PM"), english)
  print("message heading cases passed")
} }`)
  assert.match(stdout, /message heading cases passed/)
})

test('every time is written with the hours of the system and the words of the app', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  const app = await productSource('ModemDeckApp.swift')
  const stdout = await runSwiftHelper('hours', [
    swiftDeclaration(app, 'enum ModemDeckDateText')
  ], `@main struct Main { static func main() {
  let calendar = Calendar.current
  func moment(_ day: Date) -> String {
    ModemDeckDateText.timestamp(calendar.date(bySettingHour: 17, minute: 45, second: 0, of: day)!, fractionalSeconds: false)
  }
  let today = moment(Date()), lastYear = moment(calendar.date(from: DateComponents(year: 2025, month: 1, day: 2))!)
  // Stands in for the system: "en_US" has twelve hours, "zh_CN" twenty-four.
  for (chinese, system, time) in [(true, "zh_CN", "17:45"), (true, "en_US", "下午5:45"), (false, "zh_CN", "17:45"), (false, "en_US", "5:45 PM")] {
    let locale = ModemDeckDateText.locale(chinese: chinese, hoursAsIn: Locale(identifier: system))
    func check(_ text: String, _ words: String) {
      let text = text.replacingOccurrences(of: "\\u{202F}", with: " ")
      precondition(text.hasSuffix(time) && text.hasPrefix(words), "\\(chinese) \\(system): \\(text)")
    }
    check(ModemDeckDateText.time(today, locale: locale), "")
    check(ModemDeckDateText.compact(today, locale: locale), "")
    check(ModemDeckDateText.short(lastYear, locale: locale), chinese ? "2025年1月2日" : "Jan 2, 2025")
    check(ModemDeckDateText.text(.time, today, locale: locale, today: "", yesterday: ""), "")
    check(ModemDeckDateText.text(.dayAndTime, today, locale: locale, today: chinese ? "今天" : "Today", yesterday: ""), chinese ? "今天" : "Today")
    check(ModemDeckDateText.text(.dayAndTime, lastYear, locale: locale, today: "", yesterday: ""), chinese ? "2025年1月2日" : "Thu, Jan 2, 2025")
  }
  print("hours cases passed")
} }`)
  assert.match(stdout, /hours cases passed/)
})

test('phone identity keeps the contact, conversation, avatar and import rules apart', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  const api = await productSource('ModemDeckAPI.swift')
  const stdout = await runSwiftHelper('phone-identity', ['enum ModemDeckPhoneIdentity', 'struct ModemDeckContactPhone:', 'struct ModemDeckContact:',
    'extension Collection where Element == ModemDeckContact', 'enum ModemDeckDelivery:', 'struct ModemDeckMessageThread:',
    'extension Collection where Element == ModemDeckMessageThread'].map(marker => swiftDeclaration(api, marker)),
    `@main struct Main { static func main() {
  typealias P = ModemDeckPhoneIdentity
  func check(_ actual: String?, _ expected: String?) { precondition(actual == expected, "\\(String(describing: actual)) != \\(String(describing: expected))") }
  check(P.compact(" (+86) 138.0013/8000-1 "), "+86138001380001")
  // Contacts: only a + number of 8 to 15 ASCII digits not starting with 0.
  check(P.canonical(" +86 (138) 0013-8000 "), "+8613800138000")
  check(P.canonical("+1234567"), nil)
  check(P.canonical("+1234567890123456"), nil)
  check(P.canonical("+0123456789"), nil)
  check(P.canonical("008613800138000"), nil)
  check(P.canonical("13800138000"), nil)
  check(P.canonical("+１３８００１３８０００"), nil)
  // Without a country, only the same digits are the same number.
  func contact(_ id: String, _ written: String, _ canonical: String?) -> ModemDeckContact {
    ModemDeckContact(id: id, displayName: id, avatar: nil, phones: [.init(id: nil, label: "", originalNumber: written, canonicalE164: canonical, region: nil, primary: true)],
                     favorite: false, notes: nil, preferredLineId: nil, revision: nil, createdAt: nil, updatedAt: nil)
  }
  let contacts = [contact("notices", "1069 0000 005", "+8610690000005"), contact("friend", "138-0013-8000", "+8613800138000"), contact("abroad", "+1 202 555 0101", nil)]
  func found(_ number: String) -> String? { contacts.modemDeckContact(id: nil, number: number)?.id }
  check(found("10690000005"), "notices")
  check(found("+8610690000005"), "notices")
  check(found("13800138000"), "friend")
  check(found("+12025550101"), "abroad")
  for number in ["12025550101", "3800138000", "008613800138000", "+13800138000", "", " ", "-", "NOTICES"] { check(found(number), nil) }
  check((contacts + [contact("another", "13800138000", "+84138001380")]).modemDeckContact(id: nil, number: "13800138000")?.id, nil)
  // From a contact to the conversation with it. The server gives every number of a contact a country, but leaves that of
  // a sender of notices as it came.
  func thread(_ line: String, _ peer: String) -> ModemDeckMessageThread {
    .init(key: line + "|" + peer, lineId: line, peer: peer, contactId: nil, contactName: nil, lastMessageId: 1, lastTimestamp: "", lastContent: nil,
          lastDeliveryStatus: nil, unreadCount: 0, firstUnreadMessageId: nil, markedUnread: false, favorite: false)
  }
  let threads = [thread("a", "10690000005"), thread("a", "+8613800138000"), thread("b", "+12025550101")]
  func conversation(_ contact: Int, _ line: String) -> String? { threads.modemDeckThread(lineID: line, phone: contacts[contact].phones[0])?.peer }
  check(conversation(0, "a"), "10690000005")
  check(conversation(0, "b"), nil)
  check(conversation(1, "a"), "+8613800138000")
  check(conversation(2, "b"), "+12025550101")
  // The number that found a contact tells which of its phones it is.
  let phones = [contacts[0].phones[0], contacts[1].phones[0]]
  let both = ModemDeckContact(id: "both", displayName: "", avatar: nil, phones: phones, favorite: false, notes: nil, preferredLineId: nil, revision: nil, createdAt: nil, updatedAt: nil)
  for (number, phone) in [("10690000005", 0), ("+8610690000005", 0), ("13800138000", 1), ("+86 138 0013 8000", 1)] {
    precondition([both].modemDeckContact(id: nil, number: number) == both && both.phone(for: number) == phones[phone], number)
  }
  precondition(both.phone(for: "3800138000") == nil)
  // Conversations: canonical when both sides have one, otherwise the digits as written.
  precondition(P.sameThreadPeer("+86 138 0013 8000", "+8613800138000"))
  precondition(P.sameThreadPeer("138-0013-8000", "13800138000"))
  precondition(!P.sameThreadPeer("008613800138000", "+8613800138000"))
  precondition(!P.sameThreadPeer("13800138000", "+8613800138000"))
  precondition(P.sameThreadPeer("UAT-SERVICE", "UATSERVICE"))
  // Avatars: 00 reads as +, and text compares case- and width-insensitively.
  check(P.avatarKey("0086 138 0013 8000"), "+8613800138000")
  check(P.avatarKey("00"), "00")
  check(P.avatarKey("  Alice   Smith "), "alice smith")
  check(P.avatarKey("Ｂob"), "bob")
  check(P.avatarKey(""), "")
  // Import: + and every character Swift counts as a number, separators dropped.
  check(P.importKey("+86 (138) 0013-8000"), "+8613800138000")
  check(P.importKey("٨٦١٣٨"), "٨٦١٣٨")
  check(P.importKey("ext. abc"), "")
  // Saving: what the server takes for a contact, as on the Web. A service code or the name of a sender is none.
  for number in ["+86 138 0013 8000", "138-0013-8000", "008613800138000", "5550177"] { precondition(P.canBeSaved(number), number) }
  for number in ["", "10086", "955888", "UAT-SERVICE", "+0123456789", "1234567890123456", "+1 202+555 0177"] { precondition(!P.canBeSaved(number), number) }
  print("phone identity cases passed")
} }`)
  assert.match(stdout, /phone identity cases passed/)
})

test('the state of a line is said in words, with what helps while it has no service', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  const [api, settings] = await Promise.all(['ModemDeckAPI.swift', 'ModemDeckSettingsView.swift'].map(productSource))
  const stdout = await runSwiftHelper('line-service', [
    ...['struct ModemDeckLineCapabilities:', 'struct ModemDeckLine:', 'extension ModemDeckLine {'].map(marker => swiftDeclaration(api, marker)),
    swiftDeclaration(settings, 'extension ModemDeckLine {')
  ], `@main struct Main { static func main() {
  func said(_ registration: String, state: String = "", radio: Bool? = nil) -> String {
    ModemDeckLine(id: "line", phoneNumber: "", operatorName: "", homeCountryIso: nil, servingOperatorName: "", registrationState: registration,
                  roaming: false, deviceName: "", lineLabel: "", lineColor: nil, state: state, signalQuality: nil, capabilities: nil,
                  radioDesiredEnabled: radio ?? false, radioDesiredEnabledKnown: radio != nil)
      .serviceText { chinese, _ in chinese }
  }
  // Every state the modem service reports (agent/internal/modemmanager/parse.go).
  for (registration, words) in [("home", "已连上网络"), ("home-csfb-not-preferred", "已连上网络"), ("roaming", "漫游中"), ("roaming-csfb-not-preferred", "漫游中"),
                                ("home-sms-only", "只能收发短信"), ("roaming-sms-only", "只能收发短信")] { precondition(said(registration) == words, registration) }
  for (registration, helps) in [("searching", "信号好的地方"), ("denied", "欠费或停用"), ("emergency-only", "欠费或停用"), ("idle", "重新插拔"), ("unknown", "重新插拔"),
                                ("attached-rlos", "重新插拔"), ("", "重新插拔")] { precondition(said(registration).contains(helps), registration) }
  precondition(said("", state: "registered") == "已连上网络")
  // Airplane mode, which somebody turned on for the modem, is no fault of the SIM card.
  for registration in ["idle", "unknown", ""] {
    precondition(said(registration, radio: false).contains("飞行模式") && said(registration, radio: false).contains("设置 → 设备"), said(registration, radio: false))
    precondition(said(registration, radio: true).contains("重新插拔"), registration)
  }
  print("line states passed")
} }`)
  assert.match(stdout, /line states passed/)
})

test('page following stops on a repeated or missing cursor and returns the first unread cursor', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  const api = await productSource('ModemDeckAPI.swift')
  const stdout = await runSwiftHelper('follow-pages', [swiftDeclaration(api, 'func modemDeckFollowPages(')],
    `struct ModemDeckPageMeta { let limit: Int; let nextCursor: String; let hasMore: Bool }
enum ModemDeckAPIError: Error { case invalidResponse }
func pages(_ next: [String: (String, Bool)], emptyCursorEnds: Bool, stopAfter: Int = .max) async -> (fetched: [String], result: Result<String, Error>) {
  var fetched: [String] = []
  do {
    let cursor = try await modemDeckFollowPages(emptyCursorEnds: emptyCursorEnds, wantsMore: { fetched.count < stopAfter }) { cursor in
      fetched.append(cursor)
      let (nextCursor, hasMore) = next[cursor] ?? ("", false)
      return ModemDeckPageMeta(limit: 100, nextCursor: nextCursor, hasMore: hasMore)
    }
    return (fetched, .success(cursor))
  } catch { return (fetched, .failure(error)) }
}
func invalid(_ result: Result<String, Error>) -> Bool {
  if case .failure(ModemDeckAPIError.invalidResponse) = result { return true }; return false
}
@main struct Main { static func main() async {
  let chain = ["": ("a", true), "a": ("b", true), "b": ("", false)]
  for ends in [true, false] {
    let all = await pages(chain, emptyCursorEnds: ends)
    precondition(all.fetched == ["", "a", "b"] && (try? all.result.get()) == "")
    // A server that hands out a cursor again stops the listing instead of looping.
    let looping = await pages(["": ("a", true), "a": ("b", true), "b": ("a", true)], emptyCursorEnds: ends)
    precondition(looping.fetched == ["", "a", "b"] && invalid(looping.result))
    let same = await pages(["": ("a", true), "a": ("a", true)], emptyCursorEnds: ends)
    precondition(same.fetched == ["", "a"] && invalid(same.result))
    // Stopping early returns the next cursor unfetched, and a repeat there is not checked.
    let early = await pages(chain, emptyCursorEnds: ends, stopAfter: 1)
    precondition(early.fetched == [""] && (try? early.result.get()) == "a")
    let earlyRepeat = await pages(["": ("a", true), "a": ("a", true)], emptyCursorEnds: ends, stopAfter: 2)
    precondition(earlyRepeat.fetched == ["", "a"] && (try? earlyRepeat.result.get()) == "a")
  }
  // A page that has more but no cursor: the end of the listing, or an invalid response.
  let missing = ["": ("a", true), "a": ("", true)]
  let ended = await pages(missing, emptyCursorEnds: true)
  precondition(ended.fetched == ["", "a"] && (try? ended.result.get()) == "")
  let rejected = await pages(missing, emptyCursorEnds: false)
  precondition(rejected.fetched == ["", "a"] && invalid(rejected.result))
  print("page following cases passed")
} }`)
  assert.match(stdout, /page following cases passed/)
})

test('retry schedules keep each loop\'s delays', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  const recovery = await productSource('ModemDeckConnectionRecovery.swift')
  const stdout = await runSwiftHelper('backoff', [swiftDeclaration(recovery, 'enum ModemDeckBackoff')],
    `@main struct Main { static func main() {
  let connection = (0..<7).map { ModemDeckBackoff.delay(ModemDeckBackoff.connectionSeconds, attempt: $0) }
  precondition(connection == [1, 2, 5, 10, 30, 30, 30], "\\(connection)")
  let push = (0..<6).map { ModemDeckBackoff.delay(ModemDeckBackoff.pushSeconds, attempt: $0) }
  precondition(push == [5, 15, 30, 60, 60, 60], "\\(push)")
  let streams = (0..<7).map { ModemDeckBackoff.eventStreamDelay(attempt: $0) }
  precondition(streams == [2, 4, 8, 16, 30, 30, 30], "\\(streams)")
  print("backoff cases passed")
} }`)
  assert.match(stdout, /backoff cases passed/)
})

test('Select All toggles only the visible items', {
  skip: process.platform !== 'darwin', timeout: 60_000
}, async () => {
  const interaction = await productSource('ModemDeckListInteraction.swift')
  const stdout = await runSwiftHelper('select-all', [swiftDeclaration(interaction, 'extension Set where Element == String {')],
    `@main struct Main { static func main() {
  func toggled(_ selected: Set<String>, _ visible: [String]) -> Set<String> {
    var value = selected; value.modemDeckToggleAll(visible); return value
  }
  precondition(toggled([], ["a", "b"]) == ["a", "b"])
  precondition(toggled(["a"], ["a", "b"]) == ["a", "b"])
  precondition(toggled(["a", "b", "hidden"], ["a", "b"]) == ["hidden"])
  precondition(toggled(["hidden"], []) == ["hidden"])
  print("select all cases passed")
} }`)
  assert.match(stdout, /select all cases passed/)
})
