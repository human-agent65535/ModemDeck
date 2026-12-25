import SwiftUI
import UIKit

extension Color {
    static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((hex >> 16) & 255) / 255,
                           green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }

    static let mdBackground = adaptive(0xF5F7F6, 0x101512)
    static let mdSurface = adaptive(0xFFFFFF, 0x1C2420)
    static let mdSurfaceHover = adaptive(0xE9EEEB, 0x29332D)
    static let mdSelected = adaptive(0xDFEEE7, 0x244238)
    static let mdText = adaptive(0x19241F, 0xEBF0ED)
    static let mdMuted = adaptive(0x58675F, 0xAFBDB4)
    static let mdFaint = adaptive(0x636F68, 0x9BAAA1)
    static let mdBorder = adaptive(0xDEE5E0, 0x354139)
    static let mdAccent = adaptive(0x117864, 0x85D4B8)
    static let mdAccentStrong = adaptive(0x0C624F, 0xA5E3CC)
    static let mdAccentSoft = adaptive(0xE1F0E9, 0x243E33)
    static let mdOnAccent = adaptive(0xFFFFFF, 0x103328)
    static let mdBlue = adaptive(0x2568A6, 0x92C5F3)
    static let mdBlueSoft = adaptive(0xEAF2F9, 0x20384D)
    static let mdDanger = adaptive(0xB93643, 0xFF9B9E)
    static let mdDangerSoft = adaptive(0xFCEBEE, 0x3D2226)
    static let mdWarning = adaptive(0x946200, 0xF0C35C)
    static let mdWarningSoft = adaptive(0xFFF5D8, 0x3A2F14)
    static let mdFavorite = adaptive(0xA86400, 0xF2B544)
    // Filled call controls and the buttons behind a row carry a white glyph: >= 4.5:1
    // against it in both appearances and >= 3:1 against mdBackground.
    static let mdCallEnd = adaptive(0xC72E3D, 0xD03A47)
    static let mdCallAnswer = adaptive(0x1B8449, 0x1C874B)
    static let mdDangerFill = adaptive(0xB93643, 0xD03A47)
    static let mdAccentFill = adaptive(0x117864, 0x1D8068)
    /// Glyphs on filled call controls and settings tiles stay white in both appearances.
    static let mdOnSolid = Color.white
    static let modemDeckTint = mdAccent

    // Settings-app style tiles keep the system colors, so rows can be found by color.
    static let mdTileGray = Color(.systemGray)
    static let mdTileRed = Color(.systemRed)
    static let mdTilePurple = Color(.systemPurple)
    static let mdTileTeal = Color(.systemTeal)
    static let mdTileOrange = Color(.systemOrange)
    static let mdTileIndigo = Color(.systemIndigo)
    static let mdTileCyan = Color(.systemCyan)
    static let mdTileBlue = Color(.systemBlue)

    // Translucent variants of the palette, named by where they are used.
    static let mdBorderSelected = mdAccent.opacity(0.45)
    static let mdBorderFaint = mdBorder.opacity(0.7)
    static let mdWarningBorder = mdWarning.opacity(0.25)
    static let mdAvatarOutline = mdText.opacity(0.08)
    static let mdUnreadDotOutline = mdAccentStrong.opacity(0.52)
    static let mdUnreadDivider = mdAccent.opacity(0.28)
    static let mdDateChip = mdSurfaceHover.opacity(0.86)
}

enum ModemDeckStroke {
    static let regular: CGFloat = 1
    static let thin: CGFloat = 0.5

    /// One physical pixel at the given display scale.
    static func hairline(_ displayScale: CGFloat) -> CGFloat {
        1 / displayScale
    }
}

/// Runs a state change with `animation`, or at once when the user has turned on
/// Reduce Motion. Use it instead of `withAnimation` for interface transitions.
func modemDeckAnimated(_ animation: Animation, _ changes: () -> Void) {
    withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : animation, changes)
}

enum ModemDeckMotion {
    /// Entering and leaving multi-select in lists.
    static let selection = Animation.easeInOut(duration: 0.25)
    /// Call state text, the call clock and the ended-call bar.
    static let stateChange = Animation.easeOut(duration: 0.2)
    /// Showing and hiding the in-call keypad and collapsing the call screen.
    static let keypad = Animation.easeOut(duration: 0.18)
    /// Press feedback on keypad keys and call controls.
    static let pressFeedback = Animation.easeOut(duration: 0.08)
}

/// Line identity colors. Matches the Web `--line-<id>-*` palette and stays
/// apart from mdAccent/mdDanger so a line never reads as a status color.
struct ModemDeckLineColor {
    let foreground: Color
    let soft: Color
    let border: Color

    private init(_ fg: (UInt32, UInt32), _ soft: (UInt32, UInt32), _ border: (UInt32, UInt32)) {
        foreground = .adaptive(fg.0, fg.1)
        self.soft = .adaptive(soft.0, soft.1)
        self.border = .adaptive(border.0, border.1)
    }

    static let teal = Self((0x075E54, 0x7FD8CB), (0xD7F1ED, 0x173B36), (0x78C4BA, 0x2F6E65))
    static let blue = Self((0x1E4F8A, 0x9CC3F2), (0xDFEAFA, 0x1C2F47), (0x87ADD6, 0x3A5F8E))
    static let indigo = Self((0x343D91, 0xB3B9F5), (0xE2E5FB, 0x262B52), (0x9199DC, 0x4D5499))
    static let violet = Self((0x6B3287, 0xD9B0EE), (0xF0E1F8, 0x372443), (0xBF8BD7, 0x704A86))
    static let green = Self((0x35651E, 0xAED89A), (0xE2F1D9, 0x223A1A), (0x91C277, 0x4C7239))
    static let amber = Self((0x765000, 0xF0CD6E), (0xFFF0BD, 0x3A3014), (0xE2BA55, 0x7A6224))
    static let orange = Self((0x8B3E08, 0xF5B286), (0xFFE3CF, 0x40271A), (0xE9A16D, 0x87542F))
    static let red = Self((0x982D22, 0xF2A196), (0xF8DAD5, 0x45221E), (0xDE8072, 0x8E463C))

    static func preset(_ id: String) -> ModemDeckLineColor? {
        switch id {
        case "teal": return .teal
        case "blue": return .blue
        case "indigo": return .indigo
        case "violet": return .violet
        case "green": return .green
        case "amber": return .amber
        case "orange": return .orange
        case "red": return .red
        default: return nil
        }
    }

    /// Same order and FNV-1a hash as Web lineTone.ts, so an unlabeled line
    /// gets the same color on both clients; teal/green/red are never chosen.
    static let automatic: [ModemDeckLineColor] = [.blue, .amber, .violet, .orange, .indigo]

    static func automatic(for lineID: String) -> ModemDeckLineColor {
        let key = lineID.trimmingCharacters(in: .whitespacesAndNewlines)
        var hash: UInt32 = 2_166_136_261
        for scalar in (key.isEmpty ? "line" : key).unicodeScalars {
            hash ^= scalar.value
            hash = hash &* 16_777_619
        }
        return automatic[Int(hash % UInt32(automatic.count))]
    }
}

enum ModemDeckRadius {
    static let small: CGFloat = 8
    static let medium: CGFloat = 12
    static let large: CGFloat = 20
    static let xLarge: CGFloat = 28
}

enum ModemDeckSpacing {
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 8
    static let sm: CGFloat = 12
    static let md: CGFloat = 16
    static let lg: CGFloat = 20
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
}

extension RoundedRectangle {
    static func modemDeck(_ radius: CGFloat) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
    }
}

enum ModemDeckAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct ModemDeckCopyItem: Identifiable, Hashable {
    let label: String
    let value: String

    var id: String { "\(label)\u{0}\(value)" }
}

private struct ModemDeckCopyMenuModifier: ViewModifier {
    let first: [ModemDeckContextAction]
    let items: [ModemDeckCopyItem]
    let actions: [ModemDeckContextAction]
    @Environment(\.modemDeckAllowsContextMenu) private var allowsContextMenu

    @ViewBuilder
    func body(content: Content) -> some View {
        if !allowsContextMenu {
            content.accessibilityActions {
                ForEach(first.filter { !$0.disabled }) { action in
                    Button(action.title, action: action.perform)
                }
                ForEach(items) { item in
                    Button(item.label) { UIPasteboard.general.string = item.value }
                }
            }
        } else if first.isEmpty && items.isEmpty && actions.isEmpty {
            content
        } else {
            content.contextMenu {
                buttons(first)
                if !first.isEmpty { Divider() }
                ForEach(items) { item in
                    Button {
                        UIPasteboard.general.string = item.value
                    } label: {
                        Label(item.label, systemImage: "doc.on.doc")
                    }
                }
                if !items.isEmpty && !actions.isEmpty { Divider() }
                buttons(actions)
            }
        }
    }

    private func buttons(_ actions: [ModemDeckContextAction]) -> some View {
        ForEach(actions) { action in
            Button(role: action.destructive ? .destructive : nil, action: action.perform) {
                Label(action.title, systemImage: action.icon)
            }
            .disabled(action.disabled)
        }
    }
}

extension View {
    /// What a long press offers: `first`, then what can be copied, then the other actions.
    func modemDeckCopyMenu(
        _ items: [ModemDeckCopyItem], first: [ModemDeckContextAction] = [], actions: [ModemDeckContextAction] = []
    ) -> some View {
        modifier(ModemDeckCopyMenuModifier(first: first, items: items.filter { !$0.value.isEmpty }, actions: actions))
    }
}

extension ModemDeckSessionController {
    var usesChinese: Bool {
        // The server reports "auto" (or nothing) when the system language follows each device.
        let configured = session?.language.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let language = configured.isEmpty || configured.lowercased() == "auto"
            ? Locale.preferredLanguages.first ?? "en"
            : configured
        return language.lowercased().hasPrefix("zh")
    }

    func text(_ chinese: String, _ english: String) -> String {
        usesChinese ? chinese : english
    }

    /// Standard phone labels arrive as English keys ("mobile", "home"); custom labels show as typed.
    func phoneLabelText(_ label: String) -> String {
        switch label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "mobile", "cell": return text("手机", "Mobile")
        case "home": return text("住宅", "Home")
        case "work": return text("工作", "Work")
        case "main": return text("主要", "Main")
        case "iphone": return "iPhone"
        case "fax", "home fax", "work fax": return text("传真", "Fax")
        case "pager": return text("传呼", "Pager")
        case "other": return text("其他", "Other")
        case "": return text("电话", "Phone")
        default: return label
        }
    }

    /// The locale every date in the app is written in.
    var dateLocale: Locale { ModemDeckDateText.locale(chinese: usesChinese) }

    func dateText(_ value: String) -> String {
        ModemDeckDateText.short(value, locale: dateLocale)
    }

    /// Time of day only, for a message or a row that already sits under a day heading.
    func timeOfDayText(_ value: String) -> String {
        ModemDeckDateText.time(value, locale: dateLocale)
    }

    func compactDateText(_ value: String) -> String {
        ModemDeckDateText.compact(value, locale: dateLocale)
    }

    func messageHeadingText(_ heading: ModemDeckDateText.Heading, _ value: String) -> String {
        ModemDeckDateText.text(
            heading,
            value,
            locale: dateLocale,
            today: text("今天", "Today"),
            yesterday: text("昨天", "Yesterday")
        )
    }

    func deliveryText(_ delivery: ModemDeckDelivery) -> String {
        switch delivery {
        case .sending: return text("发送中…", "Sending…")
        case .submitted: return text("已发送", "Sent")
        case .delivered: return text("已送达", "Delivered")
        case .failed: return text("未送达", "Not Delivered")
        case .unconfirmed: return text("未确认送达", "Not Confirmed")
        case .possiblySent: return text("可能已发出", "May Have Been Sent")
        }
    }

    /// What a message shows as its text. Some messages, such as an MMS notification, have none.
    func messageText(_ content: String?) -> String {
        guard let content, !content.isEmpty else {
            return text("没有文字内容，可能是彩信", "No text. It may be an MMS.")
        }
        return content
    }
}

enum ModemDeckDateText {
    /// Reads an ISO 8601 timestamp, with or without fractional seconds. `ISO8601DateFormatter` needs 50 µs for each try
    /// (macOS 27.4): half a second on the main thread to put 200 messages in order.
    static func date(_ value: String) -> Date? {
        try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value)
    }

    /// The words are those of the app's language, the hours those of the system's 24-hour setting.
    static func locale(chinese: Bool, hoursAsIn system: Locale = .current) -> Locale {
        var parts = Locale.Components(identifier: chinese ? "zh_CN" : "en_US")
        parts.hourCycle = system.hourCycle
        return Locale(components: parts)
    }

    /// An ISO 8601 timestamp in UTC, with milliseconds when `fractionalSeconds` is true.
    static func timestamp(_ date: Date, fractionalSeconds: Bool) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: fractionalSeconds))
    }

    /// A new formatter for a localized template. Formatters are not cached, so each one
    /// uses the current time zone and calendar.
    private static func formatter(_ template: String, locale: Locale) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter
    }

    static func short(_ value: String, locale: Locale = .current) -> String {
        guard !value.isEmpty, let date = date(value) else { return value }
        return date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)
        )
    }

    static func compact(_ value: String, locale: Locale = .current) -> String {
        guard !value.isEmpty, let date = date(value) else { return value }
        let calendar = Calendar.current
        let template: String
        if calendar.isDateInToday(date) {
            template = "j:mm"
        } else if calendar.component(.year, from: date) == calendar.component(.year, from: Date()) {
            template = "Md"
        } else {
            template = "yMd"
        }
        return formatter(template, locale: locale).string(from: date)
    }

    static func time(_ value: String, locale: Locale = .current) -> String {
        guard !value.isEmpty, let date = date(value) else { return value }
        return formatter("j:mm", locale: locale).string(from: date)
    }

    /// What stands above a message, so that one sees when it came.
    enum Heading {
        /// The first of a day.
        case dayAndTime
        /// One that came an hour or more after the one before it.
        case time
    }

    static func heading(above value: String, after previous: String?) -> Heading? {
        guard let sent = date(value) else { return nil }
        guard let before = previous.flatMap({ date($0) }), Calendar.current.isDate(before, inSameDayAs: sent) else {
            return .dayAndTime
        }
        return sent.timeIntervalSince(before) >= 3_600 ? .time : nil
    }

    static func text(
        _ heading: Heading,
        _ value: String,
        locale: Locale = .current,
        today: String,
        yesterday: String
    ) -> String {
        guard heading == .dayAndTime, let date = date(value) else { return time(value, locale: locale) }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "\(today) \(time(value, locale: locale))" }
        if calendar.isDateInYesterday(date) { return "\(yesterday) \(time(value, locale: locale))" }
        let template = calendar.component(.year, from: date) == calendar.component(.year, from: Date())
            ? "EEEEMMMMdjmm" : "yMMMEdjmm"
        return formatter(template, locale: locale).string(from: date)
    }

    /// How a length of time is written. Past an hour, both go on as `h:mm:ss`.
    enum DurationStyle {
        /// `m:ss`: call history, recordings and the position in one.
        case length
        /// `mm:ss`: the live call clock (matches Web).
        case callClock
    }

    /// Negative lengths are written as zero.
    static func duration(_ seconds: Int, style: DurationStyle = .length) -> String {
        let total = max(0, seconds)
        let hours = total / 3_600, minutes = (total % 3_600) / 60, rest = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, rest) }
        return String(format: style == .callClock ? "%02d:%02d" : "%d:%02d", minutes, rest)
    }
}

enum ModemDeckLayout {
    /// Measured from the scene, not the device idiom: iPhone Duo's unfolded display reports the
    /// phone idiom, and its 951 pt wide scene fits the rail and two columns.
    static let splitWorkspaceMinimumWidth: CGFloat = 900
    /// Below this scene height (iPhone Duo unfolded and held wide, phones in landscape) a large
    /// title plus the search field would take a quarter of the screen, so titles stay inline.
    static let largeTitleMinimumHeight: CGFloat = 760
    /// A phone screen this wide on its short side is iPhone Duo unfolded, which may rotate;
    /// the cover display and single-screen phones are well below it.
    static let landscapePhoneMinimumShortSide: CGFloat = 600
    /// Comfortable reading width for conversations and forms on wide screens.
    static let readableContentWidth: CGFloat = 720

    /// The list beside its detail. A line of very large text holds only a few characters, so it gets more room then.
    static let listColumnWidth: CGFloat = 320
    static func listColumnWidthForLargeText(sceneWidth: CGFloat) -> CGFloat {
        min(480, max(listColumnWidth, (sceneWidth * 0.4).rounded()))
    }
    static let pageHorizontalPadding: CGFloat = 20
    static let pageHeaderHeight: CGFloat = 76
    static let collectionHeaderHeight: CGFloat = 56
    static let toolbarHorizontalPadding: CGFloat = 20
    static let toolbarVerticalPadding: CGFloat = 4
    static let toolbarGap: CGFloat = 6
    static let controlHitSize: CGFloat = 44
    static let controlVisualSize: CGFloat = 36
    static let listHorizontalPadding: CGFloat = 20
    static let listRowMinHeight: CGFloat = 80
    /// Settings directory rows are single-purpose and denser than communication rows.
    static let settingsRowMinHeight: CGFloat = 64
    static let listAvatarSize: CGFloat = 44
    static let listAvatarTextSpacing: CGFloat = 12
    static let listTextLeading = listHorizontalPadding + listAvatarSize + listAvatarTextSpacing
    static let listUnreadIndicatorSize: CGFloat = 10
    static let listSelectionMarkWidth: CGFloat = 24
    /// Header glyphs keep growing with text up to here, then stay inside their 44 pt targets.
    static let headerGlyphMaximumSize = DynamicTypeSize.xxxLarge

    // Fixed element sizes, named so a repeated value changes in one place.
    /// One-line settings and detail rows, and full-width primary buttons.
    static let compactRowHeight: CGFloat = 52
    /// Paired action buttons on contact and message pages.
    static let detailActionHeight: CGFloat = 42
    /// Icon tiles beside line, status and device rows.
    static let iconTileSize: CGFloat = 34
    /// Settings directory tiles and the composer's sending indicator.
    static let smallIconTileSize: CGFloat = 30
    /// The leading icon column in settings and detail rows.
    static let iconColumnWidth: CGFloat = 22
    /// Filled in-call control and call action circles.
    static let callControlSize: CGFloat = 72
    static let pairingGlyphSize: CGFloat = 108
    static let segmentIndicatorHeight: CGFloat = 2
    static let callBarStripeWidth: CGFloat = 3
    static let callBarIconWidth: CGFloat = 24
    static let callBarMinHeight: CGFloat = 56
    static let sheetGrabberWidth: CGFloat = 36
    static let sheetGrabberHeight: CGFloat = 5
    static let onlineDotSize: CGFloat = 6
    static let indicatorDotSize: CGFloat = 8
    static let badgeMinHeight: CGFloat = 24
    static let dateChipMinHeight: CGFloat = 26
    static let recordingIconWidth: CGFloat = 28
    static let loadEarlierMinHeight: CGFloat = 38
    static let composeFieldMinHeight: CGFloat = 46
    static let dialerSideButtonHeight: CGFloat = 56
    static let settingsStatusRowMinHeight: CGFloat = 62
    static let linePickerMinWidth: CGFloat = 64
    /// Kept free beside every message. The time that a swipe brings in fits there, with a little of the page's
    /// margin: beside what was received, which stays, and in the place of what was sent, which moves over by as much.
    static let messageTimeRoom: CGFloat = 48
    static let accountSessionRowMinHeight: CGFloat = 68
    static let settingsLoadStateMinHeight: CGFloat = 70
    static let homeLineCardMinHeight: CGFloat = 76
    static let callActionColumnWidth: CGFloat = 80
}

/// Rows grouped under a day heading show only the time, so the date is not said twice.
private struct ModemDeckRowsShowTimeOnlyKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ModemDeckListColumnWidthKey: EnvironmentKey {
    static let defaultValue = ModemDeckLayout.listColumnWidth
}

private struct ModemDeckUsesSplitWorkspaceKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ModemDeckTrailingBarColumnKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ModemDeckKeyboardUndockedKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ModemDeckOpenSettingsKey: EnvironmentKey {
    static var defaultValue: (() -> Void)? { nil }
}

private struct ModemDeckCloseSettingsKey: EnvironmentKey {
    static var defaultValue: (() -> Void)? { nil }
}

extension EnvironmentValues {
    var modemDeckRowsShowTimeOnly: Bool {
        get { self[ModemDeckRowsShowTimeOnlyKey.self] }
        set { self[ModemDeckRowsShowTimeOnlyKey.self] = newValue }
    }

    /// The list column's width beside a detail.
    var modemDeckListColumnWidth: CGFloat {
        get { self[ModemDeckListColumnWidthKey.self] }
        set { self[ModemDeckListColumnWidthKey.self] = newValue }
    }

    var modemDeckUsesSplitWorkspace: Bool {
        get { self[ModemDeckUsesSplitWorkspaceKey.self] }
        set { self[ModemDeckUsesSplitWorkspaceKey.self] = newValue }
    }

    /// Large or inline page titles, from the scene's height.
    var modemDeckTitleDisplayMode: NavigationBarItem.TitleDisplayMode {
        get { self[ModemDeckTitleDisplayModeKey.self] }
        set { self[ModemDeckTitleDisplayModeKey.self] = newValue }
    }

    /// Short scenes keep collection pages to one bar: filters and search join the toolbar.
    var modemDeckShortScene: Bool { modemDeckTitleDisplayMode == .inline }

    /// The scene keeps a trailing column for the status bar and trailing bar buttons (iPhone Duo).
    var modemDeckTrailingBarColumn: Bool {
        get { self[ModemDeckTrailingBarColumnKey.self] }
        set { self[ModemDeckTrailingBarColumnKey.self] = newValue }
    }

    /// The keyboard floats, or is one without any height.
    var modemDeckKeyboardUndocked: Bool {
        get { self[ModemDeckKeyboardUndockedKey.self] }
        set { self[ModemDeckKeyboardUndockedKey.self] = newValue }
    }

    /// Settings opens from a button at the leading edge of each top-level page, which lets the
    /// tab bar hold four sections and the keypad.
    var modemDeckOpenSettings: (() -> Void)? {
        get { self[ModemDeckOpenSettingsKey.self] }
        set { self[ModemDeckOpenSettingsKey.self] = newValue }
    }

    /// Set while Settings is presented, for its Done button.
    var modemDeckCloseSettings: (() -> Void)? {
        get { self[ModemDeckCloseSettingsKey.self] }
        set { self[ModemDeckCloseSettingsKey.self] = newValue }
    }
}

struct ModemDeckRootView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var callController: ModemDeckCallController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var started = false
    @AppStorage("modemdeck.appearance") private var appearance = ModemDeckAppearance.system.rawValue

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        _callController = ObservedObject(wrappedValue: controller.callController)
    }

    private var callExpanded: Bool { callController.expanded }

    var body: some View {
        ZStack {
            content
                .allowsHitTesting(!callController.endedCallClosing && (callController.visibleCall == nil || !callExpanded))
                .accessibilityHidden(callController.visibleCall != nil && callExpanded)

            if let call = callController.visibleCall {
                ModemDeckActiveCallView(
                    call: call,
                    controller: controller,
                    callController: callController,
                    collapse: { callController.expanded = false }
                )
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(callExpanded ? .isModal : [])
                .opacity(callExpanded && !callController.endedCallClosing ? 1 : 0)
                .animation(reduceMotion ? nil : ModemDeckMotion.stateChange, value: callController.endedCallClosing)
                .allowsHitTesting(callExpanded && !callController.endedCallClosing)
                .accessibilityHidden(!callExpanded)
                .transition(reduceMotion ? .identity : .opacity)
                .zIndex(20)
            }
        }
        .preferredColorScheme(ModemDeckAppearance(rawValue: appearance)?.colorScheme)
        .accentColor(.mdAccent)
        .textSelection(.enabled)
        .alert(
            controller.text("通话连接失败", "Call Connection Failed"),
            isPresented: Binding(
                get: { !callController.connectionFailureMessage.isEmpty },
                set: { if !$0 { callController.connectionFailureMessage = "" } }
            )
        ) {
            Button(controller.text("好", "OK"), role: .cancel) {
                callController.connectionFailureMessage = ""
            }
        } message: {
            Text(callController.connectionFailureMessage)
        }
        .alert(
            controller.text("无法发起通话", "Call Could Not Start"),
            isPresented: Binding(
                get: { callController.startFailure != nil && callController.call == nil },
                set: { if !$0 { callController.startFailure = nil } }
            ),
            presenting: callController.startFailure
        ) { failure in
            if failure.microphoneDenied, let url = URL(string: UIApplication.openSettingsURLString) {
                Button(controller.text("打开设置", "Open Settings")) {
                    callController.startFailure = nil
                    UIApplication.shared.open(url)
                }
            }
            Button(controller.text("好", "OK"), role: .cancel) {
                callController.startFailure = nil
            }
        } message: { failure in
            Text(failure.microphoneDenied
                ? controller.text("拨打电话前需要允许麦克风访问。", "Microphone access is required before placing a call.")
                : failure.message)
        }
        .task {
            guard !started else { return }
            started = true
            await controller.start()
            consumePendingNotificationRoute()
        }
        // The 24-hour setting was changed: every time on screen is written again.
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification).receive(on: RunLoop.main)) { _ in
            controller.objectWillChange.send()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            callController.refreshFromCallKit()
            controller.refreshMicrophoneStatus()
            Task { await controller.resume() }
            // The system can take long to answer this, and what came in meanwhile must not wait for it.
            Task { await controller.refreshNotificationStatus() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            controller.suspend()
        }
        .onReceive(NotificationCenter.default.publisher(for: .modemDeckRemoteNotification)) { notification in
            guard notification.object == nil else { return }
            guard controller.phase == .paired else { return }
            Task { await controller.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .modemDeckNotificationResponse)) { _ in
            consumePendingNotificationRoute()
        }
        .onReceive(NotificationCenter.default.publisher(for: .modemDeckAuthenticationFailed)) { _ in
            Task { await controller.handleAuthenticationFailure() }
        }
        .onChange(of: callController.call?.id) { _, callID in
            guard callID != nil else { return }
            callController.expanded = true
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil,
                from: nil,
                for: nil
            )
        }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.phase {
        case .launching, .loading:
            ModemDeckLaunchView(
                title: controller.text("正在连接 ModemDeck…", "Connecting to ModemDeck…")
            )
        case .unpaired:
            ModemDeckPairingView(session: controller)
        case .paired:
            ModemDeckAdaptiveShell(controller: controller)
                // Without notifications nothing tells of a new message. The system asks once in all; whoever declined
                // allows them in Settings.
                .onChange(of: controller.notificationStatus, initial: true) { _, status in
                    if status == "not_determined" { Task { await controller.requestNotificationPermission() } }
                }
        case .unavailable:
            ModemDeckUnavailableView(controller: controller)
        }
    }

    private func consumePendingNotificationRoute() {
        guard let route = ModemDeckPushCoordinator.shared.consumePendingNotificationRoute() else {
            return
        }
        controller.openMessage(threadKey: route.threadKey)
    }
}

/// The offline notice under a page's navigation bar and the collapsed call at its bottom edge, above
/// the tab bar or the page's composer. Pages make room for both themselves: from iOS 26, a safe area
/// inset outside a navigation stack does not reach the pages in it, so there the bars covered their
/// buttons. Side by side, the list carries them for both columns.
private struct ModemDeckPageNotices: ViewModifier {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var callController: ModemDeckCallController
    let error: String
    @Environment(\.modemDeckInSplitDetail) private var inSplitDetail

    init(controller: ModemDeckSessionController, error: String) {
        self.controller = controller
        self.error = error
        _callController = ObservedObject(wrappedValue: controller.callController)
    }

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            // A row of its own: when a list's top inset grows instead, its first rows stay under the notice.
            if !inSplitDetail, controller.connectionState == .offline {
                ModemDeckOfflineBanner(controller: controller).zIndex(1)
            }
            content
        }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                ModemDeckInlineError(message: error)
                    .padding(.horizontal, ModemDeckSpacing.md)
                if !inSplitDetail, let call = callController.collapsedCall {
                    ModemDeckMiniCallBar(call: call, controller: controller, callController: callController,
                                         restore: { callController.expanded = true })
                        .padding(.horizontal, ModemDeckSpacing.sm).padding(.vertical, ModemDeckSpacing.xs)
                }
            }
        }
    }
}

extension View {
    /// Put this on the part of a page that scrolls, so a composer below it stays below the call.
    /// `error` is the page's own failure, shown above the call.
    func modemDeckPageNotices(_ controller: ModemDeckSessionController, error: String = "") -> some View {
        modifier(ModemDeckPageNotices(controller: controller, error: error))
    }
}

/// Only a keyboard at the bottom edge takes space from a page. iPadOS 27.3 also gives space to one that
/// floats and, after typing and then turning the iPad, when it announces a keyboard of height zero, to
/// the one that is gone: pages ended in a blank block, with the composer or the call above it. In a tab that was hidden
/// meanwhile, that keyboard still covers the space below the home indicator, so the color of the page ignores both.
struct ModemDeckKeyboardSpace: ViewModifier {
    @Environment(\.modemDeckKeyboardUndocked) private var keyboardUndocked

    func body(content: Content) -> some View {
        content
            .ignoresSafeArea(.keyboard, edges: keyboardUndocked ? .bottom : [])
            .background { Color.mdBackground.ignoresSafeArea() }
    }
}

/// A line across the top of a page that says what is not as usual, with the one thing to do about it.
/// The line is lower than a finger needs, and the navigation bar takes the touches above it, so its button
/// is touched down to 10 points below it. For that, the line has to lie above what follows it.
struct ModemDeckNoticeBar: View {
    let icon: String
    let text: String
    var hint = ""
    var action: ModemDeckContextAction?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
            Text(text)
                .font(.caption.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHint(hint)
            Spacer(minLength: 8)
            if let action {
                Button(action: action.perform) {
                    Text(action.title)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, ModemDeckSpacing.sm).padding(.top, 9).padding(.bottom, 19)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, -ModemDeckSpacing.sm).padding(.top, -9).padding(.bottom, -19)
                .opacity(action.disabled ? 0.4 : 1)
                .disabled(action.disabled)
            }
        }
        .foregroundColor(.mdText)
        .padding(.horizontal, ModemDeckSpacing.sm)
        .padding(.vertical, ModemDeckSpacing.xxs)
        .frame(minHeight: 34)
        .background(Color.mdWarningSoft, ignoresSafeAreaEdges: .horizontal)
        .accessibilityElement(children: .contain)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.mdWarningBorder).frame(height: 1)
        }
    }
}

private struct ModemDeckOfflineBanner: View {
    @ObservedObject var controller: ModemDeckSessionController

    var body: some View {
        ModemDeckNoticeBar(
            icon: "wifi.slash",
            text: controller.text("暂时离线 · 自动重连中", "Offline · Reconnecting"),
            hint: controller.text("历史内容仍可查看和复制。", "Saved history remains available to read and copy."),
            action: ModemDeckContextAction(title: controller.text("重试", "Retry"), icon: "arrow.clockwise", disabled: controller.reconnecting) {
                Task { await controller.refresh() }
            }
        )
        .accessibilityIdentifier("connection-offline")
    }
}

private struct ModemDeckLaunchView: View {
    let title: String

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 46, weight: .medium))
                .foregroundColor(.mdAccent)
            ProgressView(title)
                .foregroundColor(.mdMuted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.mdBackground.ignoresSafeArea())
    }
}

private struct ModemDeckUnavailableView: View {
    @ObservedObject var controller: ModemDeckSessionController

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 50))
                .foregroundColor(.mdWarning)
            Text(controller.text("暂时无法连接", "Unable to Connect"))
                .font(.title2.bold())
                .foregroundColor(.mdText)
            Text(controller.errorMessage)
                .foregroundColor(.mdMuted)
                .multilineTextAlignment(.center)
            Button(controller.text("重试", "Try Again")) {
                Task { await controller.refresh() }
            }
            .buttonStyle(.borderedProminent)
            .tint(.mdAccent)
            Button(controller.text("重新配对", "Pair Again"), role: .destructive) {
                Task { await controller.disconnect() }
            }
        }
        .padding(ModemDeckSpacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.mdBackground.ignoresSafeArea())
    }
}

enum ModemDeckSection: String, CaseIterable, Identifiable {
    case home
    case contacts
    case messages
    case dial
    case calls
    case recordings
    case settings

    var id: String { rawValue }

    /// The tab bar's sections. The keypad sits apart at its end and Settings opens from each
    /// page's leading button; five sections plus the keypad would push both behind More.
    static var tabSections: [ModemDeckSection] {
        [.home, .messages, .contacts, .calls]
    }

    static var initialSection: ModemDeckSection {
        #if DEBUG
        let value = ProcessInfo.processInfo.environment["MODEMDECK_UAT_INITIAL_SECTION"] ?? ""
        return ModemDeckSection(rawValue: value) ?? .home
        #else
        return .home
        #endif
    }
}

/// A form a section shows over its pages.
enum ModemDeckSectionForm: Identifiable {
    case newMessage(recipient: String)
    /// Nil makes a new contact, with this number in it.
    case contact(ModemDeckContact?, number: String = "")
    /// Puts a number into one of the contacts.
    case addNumber(String)

    var id: String {
        switch self {
        case .newMessage(let recipient): return "new-message-\(recipient)"
        case .contact(let contact, let number): return "contact-\(contact?.id ?? "")-\(number)"
        case .addNumber(let number): return "add-number-\(number)"
        }
    }
}

/// What a section has open: the item opened from its list, then every page opened from there. One
/// column pushes all of it over the list. Side by side, the first page is the item selected in the
/// list and the rest are pushed beside it, so a layout change moves pages but never closes one.
@MainActor
final class ModemDeckSectionNavigation: ObservableObject {
    @Published var path: [ModemDeckRoute] = [] {
        didSet {
            pausePlayback(except: path.last)
            players = players.filter { path.contains(.recording($0.key)) }
            known = known.filter { path.contains($0.key) }
        }
    }
    @Published var form: ModemDeckSectionForm?
    /// Only the list of Calls can be narrowed; the other sections show every call.
    let callsFilter = ModemDeckCallsFilter()
    /// A recording plays on through a layout change, which rebuilds the view of its page.
    private var players: [String: ModemDeckRecordingPlayer] = [:]
    /// The calls that were there when an open page was last looked at.
    private var known: [ModemDeckRoute: Set<String>] = [:]
    /// Bumped when the user leaves this section, so its open swipe actions close while it is hidden.
    @Published var swipeResetRevision = 0

    /// Recordings is opened from Calls and has a list of its own; the pages after it came from there.
    private var listStart: Int { path.lastIndex(of: .recordings).map { $0 + 1 } ?? 0 }

    var showsRecordings: Bool { listStart > 0 }

    /// The item open from the list, which side by side is the one selected in it.
    var selection: ModemDeckRoute? { path.dropFirst(listStart).first }

    /// The pages opened from that item.
    var detailPath: [ModemDeckRoute] {
        get { Array(path.dropFirst(listStart + 1)) }
        set { path = Array(path.prefix(listStart + 1)) + newValue }
    }

    /// Opens an item of the list in place of the one that was open, with every page opened from it.
    func open(_ route: ModemDeckRoute) {
        path = Array(path.prefix(listStart)) + [route]
    }

    func closeSelection() {
        path.removeSubrange(listStart...)
    }

    func closeRecordings() {
        guard let index = path.lastIndex(of: .recordings) else { return }
        path.removeSubrange(index...)
    }

    /// Which of these calls are new to a page that is looked at: all of them when it opens, later those that came in. To
    /// come back from a page over it, to turn the device or to narrow the list does not open it again.
    func unknown(_ calls: Set<String>, on page: ModemDeckRoute) -> Set<String> {
        calls.subtracting(known.updateValue(calls, forKey: page) ?? [])
    }

    func player(for recording: ModemDeckRecording, api: ModemDeckAPIClient) -> ModemDeckRecordingPlayer {
        if let player = players[recording.id] { return player }
        let player = ModemDeckRecordingPlayer(api: api, callID: recording.call.id, segmentID: recording.segment.id)
        players[recording.id] = player
        return player
    }

    /// Only the recording in front plays; one that is covered, by a page or by another tab, waits where it was.
    func pausePlayback(except shown: ModemDeckRoute? = nil) {
        for (id, player) in players where shown != .recording(id) { player.pause() }
    }
}

/// One navigation path per section for the life of the shell, so a tab returns where it was.
@MainActor
private final class ModemDeckShellNavigation: ObservableObject {
    private var paths: [ModemDeckSection: ModemDeckSectionNavigation] = [:]
    /// The tab on screen. Deliberately not published: changing view state during a tab switch
    /// re-renders the shell mid-transition and breaks the arriving page's back gesture.
    var shownSection: ModemDeckSection = .home

    func navigation(for section: ModemDeckSection) -> ModemDeckSectionNavigation {
        if let existing = paths[section] { return existing }
        let created = ModemDeckSectionNavigation()
        paths[section] = created
        return created
    }
}

/// Side by side, what is open is closed once it is gone: deleted here or elsewhere. What a filter of the
/// list hides is still there and stays open.
private struct ModemDeckClosesWhatIsGone: ViewModifier {
    @ObservedObject var navigation: ModemDeckSectionNavigation
    @ObservedObject private var contacts: ModemDeckContactsStore
    @ObservedObject private var messages: ModemDeckMessagesStore
    @ObservedObject private var calls: ModemDeckCallsStore
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace

    init(navigation: ModemDeckSectionNavigation, controller: ModemDeckSessionController) {
        self.navigation = navigation
        contacts = controller.contactsStore
        messages = controller.messagesStore
        calls = controller.callsStore
    }

    private var gone: Bool {
        switch navigation.selection {
        case .contact(let id): return !contacts.contacts.contains { $0.id == id }
        case .message(let id, _): return !messages.threads.contains { $0.id == id }
        case .call(let id): return !calls.calls.contains { $0.id == id }
        case .recording(let id): return !calls.recordings.contains { $0.id == id }
        case .recordings, .writeTo, nil: return false
        }
    }

    func body(content: Content) -> some View {
        content.onChange(of: gone && usesSplitWorkspace) { _, closes in
            if closes { navigation.closeSelection() }
        }
    }
}

private struct ModemDeckSectionRoot: View {
    let section: ModemDeckSection
    @ObservedObject var controller: ModemDeckSessionController
    let openSettings: (() -> Void)?
    @ObservedObject var navigation: ModemDeckSectionNavigation
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace

    var body: some View {
        Group {
            if usesSplitWorkspace, navigation.showsRecordings {
                // Recordings has its own list and detail, so it takes the place of the section's page.
                ModemDeckRecordingsView(controller: controller, close: navigation.closeRecordings)
                    .environment(\.modemDeckOpenSettings, nil)
            } else if usesSplitWorkspace {
                destination
            } else {
                NavigationStack(path: $navigation.path) {
                    destination
                        .modifier(ModemDeckKeyboardSpace())
                        .navigationDestination(for: ModemDeckRoute.self) { route in
                            ModemDeckRouteContent(route: route, controller: controller)
                                .modifier(ModemDeckKeyboardSpace())
                        }
                }
            }
        }
        .modifier(ModemDeckClosesWhatIsGone(navigation: navigation, controller: controller))
        .environment(\.modemDeckNavigation, navigation)
        .environment(\.modemDeckSelection, usesSplitWorkspace ? navigation.selection : nil)
        .environment(\.modemDeckSwipeResetRevision, navigation.swipeResetRevision)
        .environment(\.modemDeckOpenSettings, openSettings)
        // Once: this view is built anew when the layout changes while another tab shows.
        .onChange(of: controller.requestedCallsKind, initial: true) {
            guard section == .calls, let kind = controller.requestedCallsKind else { return }
            navigation.path.removeAll()
            navigation.callsFilter.kind = kind
            controller.acceptRequestedCalls()
        }
        // Above the layout switch, so turning the device keeps an open form and what was typed in it.
        .sheet(item: $navigation.form) { form in
            switch form {
            case .newMessage(let recipient):
                ModemDeckNewMessageView(controller: controller, recipient: recipient)
                    .modifier(ModemDeckKeyboardSpace())
            case .contact(let contact, let number):
                ModemDeckContactEditor(controller: controller, contact: contact, number: number) { saved in
                    if section == .contacts, contact == nil, usesSplitWorkspace { navigation.open(.contact(saved.id)) }
                }
            case .addNumber(let number):
                ModemDeckAddNumberView(controller: controller, number: number)
            }
        }
    }

    @ViewBuilder
    private var destination: some View {
        switch section {
        case .home:
            ModemDeckHomeView(controller: controller)
        case .contacts:
            ModemDeckContactsView(controller: controller)
        case .messages:
            ModemDeckMessagesView(controller: controller)
        case .calls:
            ModemDeckCallsView(controller: controller, filter: navigation.callsFilter)
        case .recordings:
            ModemDeckRecordingsView(controller: controller)
        case .settings:
            ModemDeckSettingsView(controller: controller)
        case .dial:
            EmptyView()
        }
    }
}

private struct ModemDeckAdaptiveShell: View {
    @ObservedObject var controller: ModemDeckSessionController
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        GeometryReader { geometry in
            // iPhone Duo keeps its status bar in a trailing safe-area column, so measure the
            // whole scene rather than the inset content width.
            let sceneWidth = geometry.size.width + geometry.safeAreaInsets.leading + geometry.safeAreaInsets.trailing
            let usesSplitWorkspace = sceneWidth >= ModemDeckLayout.splitWorkspaceMinimumWidth
            let sceneHeight = geometry.size.height + geometry.safeAreaInsets.top + geometry.safeAreaInsets.bottom
            ModemDeckWorkspaceShell(controller: controller)
                .environment(\.modemDeckUsesSplitWorkspace, usesSplitWorkspace)
                .environment(\.modemDeckTrailingBarColumn, geometry.safeAreaInsets.trailing > 0)
                .environment(
                    \.modemDeckTitleDisplayMode,
                    sceneHeight < ModemDeckLayout.largeTitleMinimumHeight ? .inline : .large
                )
                .environment(\.modemDeckListColumnWidth, dynamicTypeSize.isAccessibilitySize
                    ? ModemDeckLayout.listColumnWidthForLargeText(sceneWidth: sceneWidth)
                    : ModemDeckLayout.listColumnWidth)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The system tab view: a bottom tab bar on iPhone, a sidebar or floating tab bar on iPad, and on
/// iPhone Duo the system's vertical tab bar in the status-bar column, with the page's toolbar
/// buttons beside it.
private struct ModemDeckWorkspaceShell: View {
    @ObservedObject var controller: ModemDeckSessionController
    @StateObject private var navigation = ModemDeckShellNavigation()
    @State private var showingDialer: Bool
    @State private var shownDialRequest = 0
    @State private var showingSettings = false
    @State private var keyboardSeen = false
    @State private var keyboardUndocked = false
    @Environment(\.colorScheme) private var colorScheme
    private let badges: ModemDeckSectionBadgeSource

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        _showingDialer = State(initialValue: ModemDeckSection.initialSection == .dial)
        badges = ModemDeckSectionBadgeSource(controller: controller)
    }

    var body: some View {
        tabs
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.mdBackground.ignoresSafeArea())
        .sheet(isPresented: $showingDialer) {
            ModemDeckDialerPanel(controller: controller, close: { showingDialer = false })
                .modifier(ModemDeckKeyboardSpace())
                .presentationDetents([.height(640), .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingSettings) { settingsSheet }
        // The sheets above are told as well.
        .environment(\.modemDeckKeyboardUndocked, keyboardUndocked)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { notification in
            guard let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                  let screen = notification.object as? UIScreen else { return }
            // An iPad announces an empty keyboard when the app starts, before any page made space for one.
            if !frame.isEmpty { keyboardSeen = true }
            keyboardUndocked = keyboardSeen && (frame.isEmpty || frame.maxY < screen.bounds.maxY)
        }
        .onReceive(controller.callController.$call) { call in
            if call != nil { showingDialer = false }
        }
        .onAppear {
            navigation.shownSection = tabSection(controller.selectedSection)
            presentRequestedSettings()
            presentRequestedDialer()
            presentRequestedMessage()
        }
        .onChange(of: controller.dialRequestRevision) { presentRequestedDialer() }
        .onChange(of: controller.requestedComposeRecipient) { presentRequestedMessage() }
        // The conversation itself opens in Messages, as soon as its list has it.
        .onChange(of: controller.requestedMessageThreadKey) { _, thread in
            if thread != nil { makeWay() }
        }
        .onChange(of: controller.selectedSection) { _, section in
            presentRequestedSettings()
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil
            )
            settleSectionLeft(for: tabSection(section))
        }
    }

    private func tabSection(_ section: ModemDeckSection) -> ModemDeckSection {
        section == .dial || section == .settings ? .home : section
    }

    /// Closes swipe actions left open in the section the user just left, and pauses its recording, for
    /// taps on the tab bar and for switches the app makes itself. It waits for the switch to settle,
    /// since changing the hidden section during the tab change disturbs the arriving section's back
    /// gesture, and does nothing if the user has already come back.
    private func settleSectionLeft(for section: ModemDeckSection) {
        let left = navigation.shownSection
        navigation.shownSection = section
        guard left != section else { return }
        let leftNavigation = navigation.navigation(for: left)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard tabSection(controller.selectedSection) != left else { return }
            leftNavigation.swipeResetRevision &+= 1
            leftNavigation.pausePlayback()
        }
    }

    /// The dialer and Settings are sheets, not tabs; a request for either keeps the current
    /// section underneath, and the keypad's tab bar button opens the dialer without leaving it.
    private var selection: Binding<ModemDeckSection> {
        Binding(
            get: { tabSection(controller.selectedSection) },
            set: { section in
                if section == .dial { openDialer() } else { controller.selectedSection = section }
            }
        )
    }

    private var tabs: some View {
        TabView(selection: selection) {
            ForEach(ModemDeckSection.tabSections) { section in
                Tab(section.title(controller), systemImage: section.systemImage, value: section) {
                    tabContent(section)
                }
                .badge(badges.count(for: section))
            }
            // The system sets this one button apart at the end of the tab bar.
            Tab(controller.text("拨号", "Dial"), systemImage: "circle.grid.3x3.fill",
                value: ModemDeckSection.dial, role: .search) {
                Color.mdBackground
            }
        }
        .tabViewStyle(.sidebarAdaptable)
    }

    private var settingsSheet: some View {
        ModemDeckSectionRoot(
            section: .settings,
            controller: controller,
            openSettings: nil,
            navigation: navigation.navigation(for: .settings)
        )
        // A sheet is too narrow for two columns, and Settings returns with Done.
        .environment(\.modemDeckUsesSplitWorkspace, false)
        .environment(\.modemDeckCloseSettings, { showingSettings = false })
        // The display mode is chosen in this sheet, and an open sheet does not follow the page below
        // by itself. With nil for the system's mode it kept the mode chosen before.
        .preferredColorScheme(colorScheme)
    }

    /// Settings is no longer a tab; a request for it, such as a test's initial section, opens the sheet.
    private func presentRequestedSettings() {
        guard controller.selectedSection == .settings else { return }
        controller.selectedSection = .home
        showingSettings = true
    }

    private func tabContent(_ section: ModemDeckSection) -> some View {
        ModemDeckSectionRoot(
            section: section,
            controller: controller,
            openSettings: { showingSettings = true },
            navigation: navigation.navigation(for: section)
        )
    }

    private func openDialer() {
        if controller.callController.call != nil { controller.callController.expanded = true } else { showingDialer = true }
    }

    /// A request made before this shell existed (a cold launch from Phone Recents) is
    /// still pending when it appears; each request opens the dialer once.
    private func presentRequestedDialer() {
        guard controller.dialRequestRevision != shownDialRequest else { return }
        shownDialRequest = controller.dialRequestRevision
        makeWay()
        openDialer()
    }

    /// Each system request opens New Message once, with the number filled in.
    private func presentRequestedMessage() {
        guard let number = controller.requestedComposeRecipient else { return }
        makeWay()
        navigation.navigation(for: .messages).form = .newMessage(recipient: number)
        controller.acceptRequestedCompose()
    }

    /// What was asked for outside the app, a call, a message or a notification, has to be seen, so whatever
    /// lies over the page makes way. A new message keeps what is written in it. A contact stays open, as what
    /// was changed in it would be lost.
    private func makeWay() {
        showingSettings = false
        showingDialer = false
        let shown = navigation.navigation(for: navigation.shownSection)
        if case .newMessage = shown.form { shown.form = nil }
    }
}

/// Unread messages and unread missed calls shown on the section navigation.
@MainActor
private struct ModemDeckSectionBadgeSource: DynamicProperty {
    @ObservedObject var messages: ModemDeckMessagesStore
    @ObservedObject var calls: ModemDeckCallsStore

    init(controller: ModemDeckSessionController) {
        _messages = ObservedObject(wrappedValue: controller.messagesStore)
        _calls = ObservedObject(wrappedValue: controller.callsStore)
    }

    func count(for section: ModemDeckSection) -> Int {
        switch section {
        case .messages: return messages.unreadSummary.unreadThreadCount
        case .calls: return calls.unseenCount
        default: return 0
        }
    }
}

private struct ModemDeckNavigationKey: EnvironmentKey {
    static let defaultValue: ModemDeckSectionNavigation? = nil
}

private struct ModemDeckSelectionKey: EnvironmentKey {
    static let defaultValue: ModemDeckRoute? = nil
}

private struct ModemDeckTitleDisplayModeKey: EnvironmentKey {
    static let defaultValue: NavigationBarItem.TitleDisplayMode = .large
}

private struct ModemDeckInSplitDetailKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ModemDeckSwipeResetRevisionKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    /// Opens and closes the section's pages. Lists use it without observing it: redrawing a list on
    /// every push or pop interrupts the interactive back gesture.
    var modemDeckNavigation: ModemDeckSectionNavigation? {
        get { self[ModemDeckNavigationKey.self] }
        set { self[ModemDeckNavigationKey.self] = newValue }
    }

    /// The list's item shown beside it; nil in one column, where an open item covers the list.
    var modemDeckSelection: ModemDeckRoute? {
        get { self[ModemDeckSelectionKey.self] }
        set { self[ModemDeckSelectionKey.self] = newValue }
    }

    /// True inside a split view's detail column, where the tab bar or sidebar stays put.
    var modemDeckInSplitDetail: Bool {
        get { self[ModemDeckInSplitDetailKey.self] }
        set { self[ModemDeckInSplitDetailKey.self] = newValue }
    }

    /// Changes only for the section the user just left; rows key their swipe surface on it.
    var modemDeckSwipeResetRevision: Int {
        get { self[ModemDeckSwipeResetRevisionKey.self] }
        set { self[ModemDeckSwipeResetRevisionKey.self] = newValue }
    }
}

/// A list beside its detail, as a system split view: each column has its own navigation bar, so
/// scrolling one never moves the other, and deeper pages push inside the detail column.
struct ModemDeckSplitColumns<ListColumn: View, DetailColumn: View>: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ViewBuilder var list: () -> ListColumn
    @ViewBuilder var detail: () -> DetailColumn
    @Environment(\.modemDeckNavigation) private var navigation
    @Environment(\.modemDeckSelection) private var selection
    @Environment(\.modemDeckListColumnWidth) private var listWidth

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            list()
                .modifier(ModemDeckKeyboardSpace())
                // The list column always shows; there is nothing for a sidebar toggle to hide.
                .toolbar(removing: .sidebarToggle)
                // Last: a width set before the toggle is removed does not reach the split view (iPadOS 27.3).
                .navigationSplitViewColumnWidth(listWidth)
        } detail: {
            if let navigation {
                ModemDeckSplitDetailStack(controller: controller, navigation: navigation) {
                    detail().modifier(ModemDeckDetailSettingsButton(controller: controller))
                }
                // The whole column belongs to the selected item, the pages opened from it included.
                .id(selection)
            }
        }
        .navigationSplitViewStyle(.balanced)
    }
}

/// iPhone Duo keeps a trailing column beside its screens, and the system moves a full-width
/// page's trailing bar buttons there. Side by side, Settings joins the detail's bar so it lands
/// in that column too, as it does folded; scenes without the column keep it at the list's leading edge.
private struct ModemDeckDetailSettingsButton: ViewModifier {
    @ObservedObject var controller: ModemDeckSessionController
    @Environment(\.modemDeckOpenSettings) private var openSettings
    @Environment(\.modemDeckTrailingBarColumn) private var trailingBarColumn

    func body(content: Content) -> some View {
        if trailingBarColumn, let openSettings {
            content.toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    ModemDeckSettingsButton(controller: controller, open: openSettings)
                }
            }
        } else {
            content
        }
    }
}

private struct ModemDeckSplitDetailStack<Root: View>: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject var navigation: ModemDeckSectionNavigation
    @ViewBuilder var root: () -> Root

    var body: some View {
        NavigationStack(path: $navigation.detailPath) {
            detailPage(root())
                .navigationDestination(for: ModemDeckRoute.self) { route in
                    detailPage(ModemDeckRouteContent(route: route, controller: controller))
                }
        }
    }

    /// Pages here are single-column, and leave the sidebar or tab bar alone. Each page is told so:
    /// one pushed in a split view's column does not inherit what is set on the stack around it.
    private func detailPage(_ page: some View) -> some View {
        page
            .modifier(ModemDeckKeyboardSpace())
            .environment(\.modemDeckUsesSplitWorkspace, false)
            .environment(\.modemDeckInSplitDetail, true)
    }
}

private struct ModemDeckImmersiveScreenModifier: ViewModifier {
    let pushed: Bool
    @Environment(\.modemDeckInSplitDetail) private var inSplitDetail

    func body(content: Content) -> some View {
        content.modemDeckTabBarVisible(!pushed || inSplitDetail)
    }
}

extension View {
    /// Hides the system tab bar for this page while it is shown, as Messages does for a
    /// conversation; the system animates the bar and the page's safe area together.
    @ViewBuilder func modemDeckTabBarVisible(_ visible: Bool) -> some View {
        if visible { self } else { toolbar(.hidden, for: .tabBar) }
    }

    /// A detail page takes its navigation bar's inline title, pushed or in a split detail column.
    func modemDeckDetailTitle(_ title: String) -> some View {
        navigationTitle(title).navigationBarTitleDisplayMode(.inline)
    }

    /// Marks a pushed screen (a conversation or composer) that owns the bottom edge on iPhone.
    /// A detail embedded beside its list leaves the tab bar alone.
    func modemDeckImmersiveScreen(_ pushed: Bool = true) -> some View {
        modifier(ModemDeckImmersiveScreenModifier(pushed: pushed))
    }
}

/// A one-pixel separator that stays crisp at every display scale.
struct ModemDeckHairline: View {
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle().fill(Color.mdBorder).frame(height: ModemDeckStroke.hairline(displayScale))
    }
}

extension ModemDeckSection {
    var systemImage: String {
        switch self {
        case .home: return "clock.arrow.circlepath"
        case .messages: return "bubble.left.and.bubble.right"
        case .contacts: return "person.2"
        case .calls: return "phone"
        case .settings: return "gearshape"
        case .recordings: return "waveform"
        case .dial: return "phone.arrow.up.right"
        }
    }

    @MainActor func title(_ controller: ModemDeckSessionController) -> String {
        switch self {
        case .home: return controller.text("最近", "Recents")
        case .messages: return controller.text("短信", "Messages")
        case .contacts: return controller.text("联系人", "Contacts")
        case .calls: return controller.text("通话", "Calls")
        case .settings: return controller.text("设置", "Settings")
        case .recordings: return controller.text("录音", "Recordings")
        case .dial: return controller.text("拨号", "Dial")
        }
    }
}

struct ModemDeckHomeLineGrid: View {
    @ObservedObject var controller: ModemDeckSessionController
    let lines: [ModemDeckLine]

    var body: some View {
        Group {
            if lines.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "simcard")
                        .foregroundColor(.mdFaint)
                    Text(controller.text("没有可用线路", "No available lines"))
                        .font(.footnote)
                        .foregroundColor(.mdMuted)
                }
                .padding(.horizontal, ModemDeckSpacing.sm)
                .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
                .background(Color.mdSurface)
                .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.medium))
                .overlay(
                    RoundedRectangle.modemDeck(ModemDeckRadius.medium)
                        .stroke(Color.mdBorder, lineWidth: ModemDeckStroke.regular)
                )
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        if index > 0 { Divider().padding(.leading, 62) }
                        HStack(spacing: 0) {
                            ModemDeckHomeLineCard(controller: controller, line: line)
                            ModemDeckLineIncomingPolicyMenu(controller: controller, line: line)
                        }
                    }
                }
                .padding(ModemDeckSpacing.xxs)
                .background(Color.mdSurface)
                .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.large))
            }
        }
    }
}

/// One line's own incoming-call policy, on its home card: a handset, or a coloured moon while
/// do-not-disturb applies to the line, whether by its own choice or because the account-wide mode
/// covers it. Nothing shows until the policy is known.
private struct ModemDeckLineIncomingPolicyMenu: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var store: ModemDeckIncomingCallModeStore
    let line: ModemDeckLine
    @State private var failure = ""

    init(controller: ModemDeckSessionController, line: ModemDeckLine) {
        self.controller = controller
        self.line = line
        store = controller.incomingCallMode
    }

    var body: some View {
        if let incoming = store.linePolicies[line.id] {
            let doNotDisturb = store.doNotDisturb(incoming)
            Menu {
                if store.accountDoNotDisturb(incoming) {
                    // The account-wide mode is what applies now, so it leads the
                    // menu; the line's own choice below only returns after it.
                    Section(ModemDeckIncomingCallPolicyText.accountSummary(controller.text)) {
                        if controller.session?.role == "admin" {
                            Button {
                                turnOffAccountDoNotDisturb()
                            } label: {
                                Label(ModemDeckIncomingCallPolicyText.turnOffAccount(controller.text), systemImage: "phone")
                            }
                        }
                    }
                    Section(ModemDeckIncomingCallPolicyText.afterAccountOff(controller.text)) {
                        ownPolicyPicker(incoming)
                    }
                } else {
                    ownPolicyPicker(incoming)
                }
            } label: {
                Image(systemName: doNotDisturb ? "moon.fill" : "phone")
                    .font(.subheadline.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundColor(doNotDisturb ? .mdWarning : .mdMuted)
                    .frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.controlHitSize)
                    .contentShape(Rectangle())
            }
            .disabled(store.savingLineID != nil || store.saving || !controller.isOnline)
            .accessibilityLabel(controller.text("\(line.displayName) 来电策略", "\(line.displayName) incoming call policy"))
            .accessibilityValue(ModemDeckIncomingCallPolicyText.spokenSummary(incoming, controller.text))
            .accessibilityIdentifier("home-line-incoming-policy-" + line.id)
            .alert(
                controller.text("无法更改来电策略", "Couldn’t Change the Call Policy"),
                isPresented: Binding(get: { !failure.isEmpty }, set: { if !$0 { failure = "" } })
            ) {
                Button(controller.text("好", "OK"), role: .cancel) {}
            } message: {
                Text(failure)
            }
        }
    }

    /// Buttons rather than an inline Picker: a menu drops the title of a section
    /// that holds a Picker, and that title is what says when the checked choice applies.
    private func ownPolicyPicker(_ incoming: ModemDeckLineIncomingCalls) -> some View {
        ForEach(ModemDeckIncomingCallPolicyText.choices, id: \.self) { policy in
            let title = ModemDeckIncomingCallPolicyText.title(policy, controller.text)
            Button {
                choose(policy)
            } label: {
                if ModemDeckIncomingCallPolicyText.choice(incoming.policy) == policy {
                    Label(title, systemImage: "checkmark")
                } else {
                    Text(title)
                }
            }
        }
    }

    private func turnOffAccountDoNotDisturb() {
        Task { failure = await store.choose(doNotDisturb: false) }
    }

    private func choose(_ policy: String) {
        Task {
            do { try await store.setLinePolicy(policy, lineID: line.id) } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                failure = error.localizedDescription
            }
        }
    }
}

private struct ModemDeckHomeLineCard: View {
    @ObservedObject var controller: ModemDeckSessionController
    let line: ModemDeckLine
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "simcard.fill")
                .font(.subheadline.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundColor(line.tint)
                .frame(width: ModemDeckLayout.iconTileSize, height: ModemDeckLayout.iconTileSize)
                .background(line.palette.soft)
                .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.small))

            VStack(alignment: .leading, spacing: 4) {
                if dynamicTypeSize.isAccessibilitySize {
                    name
                    status
                    detail
                } else {
                    HStack(spacing: 5) {
                        name.lineLimit(1)
                        Spacer(minLength: 2)
                        status
                    }
                    detail.lineLimit(1)
                }
            }
            .padding(.vertical, ModemDeckSpacing.sm)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.homeLineCardMinHeight, alignment: .leading)
        .background(Color.mdSurface)
        .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.medium))
        .accessibilityElement(children: .combine)
        .modemDeckCopyMenu([
            .init(label: controller.text("复制号码", "Copy Number"), value: line.phoneNumber),
            .init(label: controller.text("复制线路名称", "Copy Line Name"), value: line.displayName)
        ])
    }

    private var name: some View {
        Text(line.displayName)
            .font(.subheadline.weight(.semibold))
            .foregroundColor(.mdText)
    }

    private var status: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(controller.isOnline && isOnline ? Color.mdAccent : Color.mdFaint)
                .frame(width: ModemDeckLayout.onlineDotSize, height: ModemDeckLayout.onlineDotSize)
            Text(statusText)
                .font(.caption2)
                .foregroundColor(controller.isOnline && isOnline ? .mdAccentStrong : .mdMuted)
                .fixedSize()
        }
    }

    @ViewBuilder private var detail: some View {
        if !detailText.isEmpty {
            Text(detailText)
                .font(.caption)
                .foregroundColor(.mdMuted)
        }
    }

    private var isOnline: Bool { line.registered }

    private var statusText: String {
        guard controller.isOnline else { return controller.text("待同步", "Not synced") }
        return isOnline
            ? controller.text("在线", "Online")
            : controller.text("离线", "Offline")
    }

    private var detailText: String {
        let number = line.phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        if !number.isEmpty && number != line.displayName {
            return number
        }
        let network = line.networkName.trimmingCharacters(in: .whitespacesAndNewlines)
        return network.isEmpty ? line.id : network
    }
}

struct ModemDeckLoadErrorState: View {
    @ObservedObject var controller: ModemDeckSessionController
    let detail: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.largeTitle)
                .foregroundColor(.mdMuted)
            Text(controller.text("暂时无法载入", "Unable to Load"))
                .font(.headline)
                .foregroundColor(.mdText)
            Text(detail)
                .font(.subheadline)
                .foregroundColor(.mdMuted)
                .multilineTextAlignment(.center)
            Button(controller.text("重试", "Try Again"), action: retry)
                .buttonStyle(.borderedProminent)
                .tint(.mdAccent)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

/// Gives a top-level page the system large title. It draws nothing itself.
struct ModemDeckPageHeader: View {
    let title: String
    @ObservedObject var controller: ModemDeckSessionController
    @Environment(\.modemDeckTitleDisplayMode) private var titleDisplayMode
    @Environment(\.modemDeckOpenSettings) private var openSettings
    @Environment(\.modemDeckCloseSettings) private var closeSettings
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace
    @Environment(\.modemDeckTrailingBarColumn) private var trailingBarColumn

    var body: some View {
        Color.clear
            .frame(height: 0)
            .accessibilityHidden(true)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(titleDisplayMode)
            .toolbar {
                if let openSettings, !(usesSplitWorkspace && trailingBarColumn) {
                    ToolbarItem(placement: .topBarLeading) {
                        ModemDeckSettingsButton(controller: controller, open: openSettings)
                    }
                }
                if let closeSettings {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(controller.text("完成", "Done"), action: closeSettings)
                            .accessibilityIdentifier("settings-done")
                    }
                }
            }
    }
}

/// Opens Settings from the leading edge of a top-level page. Every page's button is named
/// "Settings"; the headers and the split detail bar all build it here.
struct ModemDeckSettingsButton: View {
    @ObservedObject var controller: ModemDeckSessionController
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Image(systemName: "gearshape")
        }
        .accessibilityLabel(controller.text("设置", "Settings"))
        .accessibilityIdentifier("open-settings")
    }
}


/// What a list row says, the same on every page: who and when, and below it the line it came over and what it was.
/// At accessibility sizes a few characters fill a line, so who and what it was wrap instead of being cut off.
/// VoiceOver says who and what it was first, then when, the line and the marks, however they are laid out.
struct ModemDeckRowText<Title: View, Detail: View>: View {
    var time: Text?
    var line: ModemDeckLine?
    /// How many lines what it was may take up, below the accessibility sizes.
    var detailLines = 1
    /// What VoiceOver says for the mark of a recording. The star it hears from the row itself.
    var recorded: String?
    var favorite = false
    @ViewBuilder var title: Title
    @ViewBuilder var detail: Detail
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if dynamicTypeSize.isAccessibilitySize {
                title.lineLimit(3).accessibilitySortPriority(4)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) { when.layoutPriority(1); lineAndMarks }
                    VStack(alignment: .leading, spacing: 4) { when; lineAndMarks }
                }
                detail.lineLimit(3).accessibilitySortPriority(3)
            } else {
                HStack(spacing: 8) {
                    title.lineLimit(1).accessibilitySortPriority(4)
                    Spacer(minLength: 6)
                    when
                }
                HStack(alignment: detailLines > 1 ? .firstTextBaseline : .center, spacing: 7) {
                    lineTag
                    detail.lineLimit(detailLines).accessibilitySortPriority(3)
                    Spacer(minLength: 0)
                    marks
                }
            }
        }
    }

    @ViewBuilder private var when: some View {
        if let time { time.font(.caption).foregroundColor(.mdFaint).accessibilitySortPriority(2) }
    }

    @ViewBuilder private var lineTag: some View {
        if let line {
            ModemDeckLineTag(line: line, compact: true)
                .font(.caption.weight(.medium))
                .foregroundColor(.mdMuted)
                .accessibilitySortPriority(1)
        }
    }

    private var lineAndMarks: some View {
        HStack(spacing: 7) {
            lineTag
            Spacer(minLength: 0)
            marks
        }
    }

    private var marks: some View {
        Group {
            if let recorded {
                Image(systemName: "waveform").font(.caption).foregroundColor(.mdAccent).accessibilityLabel(recorded)
            }
            if favorite {
                Image(systemName: "star.fill").font(.caption).foregroundColor(.mdFavorite).accessibilityHidden(true)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

/// The main action of a collection page, always the trailing bar button.
struct ModemDeckCollectionPrimaryAction {
    let icon: String
    let title: String
    var disabled = false
    let action: () -> Void
}

/// Nothing to see, but a UIKit view that does not scroll.
private struct ModemDeckStillView: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ view: UIView, context: Context) {}
}

/// Gives every collection page the same title, search and bar. From leading to trailing the
/// bar holds: search (short scenes, where the drawer would cost a row), the page's other
/// buttons (the filters too in short scenes), then its main action or the dialer. Pages have
/// few buttons, so all stay visible rather than behind a More menu that costs a second tap.
/// Selection starts with a long press on a row, so no page offers a Select button. While the
/// page is selecting, the selection bar's header supplies the title and buttons instead.
/// The page keeps its query and filters when a retained tab is revisited.
struct ModemDeckCollectionHeader<Actions: View>: View {
    @ObservedObject var controller: ModemDeckSessionController
    let title: String
    @Binding var query: String
    var selecting = false
    var primary: ModemDeckCollectionPrimaryAction? = nil
    /// Pushed pages such as Recordings have a back button where Settings would go.
    var showsSettings = true
    @ViewBuilder var actions: () -> Actions
    @Environment(\.modemDeckTitleDisplayMode) private var titleDisplayMode
    @Environment(\.modemDeckOpenSettings) private var openSettings
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace
    @Environment(\.modemDeckTrailingBarColumn) private var trailingBarColumn
    @State private var searchOpen = false
    @State private var searchPresented = false
    /// Briefly true after selection ends. iPhone Duo lays bar buttons out in the trailing
    /// column; restored before the tab bar returns, they spread out for a frame and then
    /// collapse. Holding them back until the tab bar is in place keeps the column still.
    @State private var barButtonsSettling = false

    private var minimizedSearch: Bool { titleDisplayMode == .inline }

    var body: some View {
        Group {
            if selecting {
                // The selection bar's header owns the title and bar buttons while selecting.
                top
            } else {
                page
            }
        }
        .onChange(of: selecting) { _, selecting in
            guard !selecting else { return }
            barButtonsSettling = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { barButtonsSettling = false }
        }
    }

    /// The list scrolls below the bar, which stays as it is. A bar follows the first UIKit view in a page if that
    /// scrolls, and iOS 27.3 then opens the page scrolled by the height of the search field, with the title folded away.
    private var top: some View {
        ModemDeckStillView().frame(height: 1).accessibilityHidden(true)
    }

    private var page: some View {
        top
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(titleDisplayMode)
            .modifier(ModemDeckCollectionSearch(
                query: $query,
                prompt: controller.text("搜索", "Search"),
                minimized: minimizedSearch,
                open: $searchOpen,
                presented: $searchPresented
            ))
            .toolbar {
                if !barButtonsSettling, showsSettings, let openSettings, !(usesSplitWorkspace && trailingBarColumn) {
                    ToolbarItem(placement: .topBarLeading) {
                        ModemDeckSettingsButton(controller: controller, open: openSettings)
                    }
                }
                if !barButtonsSettling {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if showsSearchButton {
                            Button {
                                searchOpen = true
                                // Activate once the drawer exists so the field takes focus.
                                DispatchQueue.main.async { searchPresented = true }
                            } label: {
                                Image(systemName: "magnifyingglass")
                            }
                            .accessibilityLabel(controller.text("搜索", "Search"))
                            .accessibilityIdentifier("collection-search")
                        }
                        actions()
                        if let primary {
                            Button(action: primary.action) {
                                Image(systemName: primary.icon)
                            }
                            .disabled(primary.disabled)
                            .accessibilityLabel(primary.title)
                        }
                    }
                }
            }
            .onChange(of: controller.selectedSection) {
                UIApplication.shared.sendAction(
                    #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil
                )
            }
    }

    private var showsSearchButton: Bool {
        minimizedSearch && !searchOpen && query.isEmpty
    }
}

/// The search drawer below the bar. A short scene opens the drawer only while searching,
/// from the header's search button; the system's minimized toolbar search overflows the
/// list column of a split view.
private struct ModemDeckCollectionSearch: ViewModifier {
    @Binding var query: String
    let prompt: String
    let minimized: Bool
    @Binding var open: Bool
    @Binding var presented: Bool

    func body(content: Content) -> some View {
        if minimized && !open && query.isEmpty {
            content
        } else {
            content
                .searchable(
                    text: $query,
                    isPresented: $presented,
                    placement: .navigationBarDrawer(displayMode: minimized ? .always : .automatic),
                    prompt: prompt
                )
                .onChange(of: presented) { _, active in
                    if !active && query.isEmpty { open = false }
                }
        }
    }
}

struct ModemDeckCollectionFilters<Extra: View>: View {
    @ObservedObject var controller: ModemDeckSessionController
    @Binding var line: String
    @Binding var favoriteOnly: Bool
    var extraCount = 0
    var clearExtra: () -> Void = {}
    /// In the navigation bar the filters use the bar's own button style, not the row's chip.
    var inToolbar = false
    @ViewBuilder var extra: () -> Extra

    private var count: Int { (line.isEmpty ? 0 : 1) + (favoriteOnly ? 1 : 0) + extraCount }

    var body: some View {
        Menu {
            Picker(controller.text("线路", "Line"), selection: $line) {
                Text(controller.text("全部线路", "All lines")).tag("")
                ForEach(controller.bootstrap?.lineCatalog ?? []) { item in
                    Text(item.displayName).tag(item.id)
                }
            }
            Toggle(controller.text("仅收藏", "Favorites only"), isOn: $favoriteOnly)
            extra()
            if count > 0 {
                Button(controller.text("清除筛选", "Clear filters")) {
                    line = ""
                    favoriteOnly = false
                    clearExtra()
                }
            }
        } label: {
            if inToolbar {
                Image(systemName: count > 0
                      ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            } else {
                filterButtonLabel
            }
        }
        .accessibilityIdentifier("collection-filters")
        .accessibilityLabel(controller.text("筛选", "Filters"))
        .accessibilityValue(count > 0 ? controller.text("\(count) 项筛选", "\(count) \(count == 1 ? "filter" : "filters")") : controller.text("未筛选", "No filters"))
        .accessibilityAddTraits(count > 0 ? .isSelected : [])
    }

    private var filterButtonLabel: some View {
            HStack(spacing: 3) {
                Image(systemName: "line.3.horizontal.decrease").font(.body.weight(.medium))
                if count > 0 { Text("\(count)").font(.caption.weight(.bold)) }
            }
            .dynamicTypeSize(...ModemDeckLayout.headerGlyphMaximumSize)
            .foregroundColor(count > 0 ? .mdAccent : .mdMuted)
            .frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.controlHitSize)
            .background(count > 0 ? Color.mdAccentSoft : .clear)
            .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.medium))
            .contentShape(Rectangle())
    }
}

struct ModemDeckToolbarButton: View {
    let icon: String
    var active = false
    var accessibilityText = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle.modemDeck(ModemDeckRadius.small)
                    .fill(active ? Color.mdAccentSoft : Color.mdSurface)
                    .overlay(
                        RoundedRectangle.modemDeck(ModemDeckRadius.small)
                            .stroke(active ? Color.mdBorderSelected : Color.mdBorder, lineWidth: ModemDeckStroke.regular)
                    )
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(active ? .mdAccent : .mdMuted)
            }
            .frame(
                width: ModemDeckLayout.controlVisualSize,
                height: ModemDeckLayout.controlVisualSize
            )
            .frame(
                width: ModemDeckLayout.controlHitSize,
                height: ModemDeckLayout.controlHitSize
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct ModemDeckSegmentOption: Identifiable {
    let id: String
    let title: String
}

struct ModemDeckSegmentPicker: View {
    let options: [ModemDeckSegmentOption]
    @Binding var selection: String
    var compact = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // Accessibility sizes cannot fit several tabs on one line; one menu keeps every label whole.
        if dynamicTypeSize.isAccessibilitySize {
            accessibilityMenu
        } else {
            segments
        }
    }

    private var accessibilityMenu: some View {
        Menu {
            Picker(selection: $selection) {
                ForEach(options) { option in Text(option.title).tag(option.id) }
            } label: { EmptyView() }
        } label: {
            HStack(spacing: 6) {
                Text(options.first { $0.id == selection }?.title ?? "")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Image(systemName: "chevron.down").font(.caption.weight(.semibold))
            }
            .foregroundColor(.mdAccent)
            .padding(.horizontal, 14)
            .padding(.vertical, ModemDeckSpacing.xs)
            .background(Capsule().fill(Color.mdAccentSoft))
            .frame(minHeight: ModemDeckLayout.controlHitSize)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    private var segments: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                Button {
                    selection = option.id
                } label: {
                    ZStack {
                        if selection == option.id && !compact {
                            RoundedRectangle.modemDeck(ModemDeckRadius.small)
                                .fill(Color.mdSurface)
                                .padding(.vertical, ModemDeckSpacing.xxs)
                        }
                        Text(option.title)
                            .font((compact ? Font.subheadline : .caption).weight(selection == option.id ? .semibold : .medium))
                            .foregroundColor(selection == option.id ? (compact ? .mdAccent : .mdText) : .mdMuted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.controlHitSize)
                    .contentShape(Rectangle())
                    .overlay(alignment: .bottom) {
                        if compact && selection == option.id {
                            Capsule().fill(Color.mdAccent).frame(height: ModemDeckLayout.segmentIndicatorHeight).padding(.horizontal, ModemDeckSpacing.sm)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == option.id ? .isSelected : [])
            }
        }
        .frame(height: ModemDeckLayout.controlHitSize)
        .background(compact ? Color.clear : Color.mdSurfaceHover)
        .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.medium))
    }
}

extension View {
    func modemDeckListToolbar(showsDivider: Bool = false) -> some View {
        padding(.horizontal, ModemDeckLayout.toolbarHorizontalPadding)
            .padding(.vertical, ModemDeckLayout.toolbarVerticalPadding)
            .background(Color.mdBackground)
    }

    func modemDeckListFilterBar() -> some View {
        padding(.horizontal, ModemDeckLayout.toolbarHorizontalPadding)
            .padding(.bottom, ModemDeckLayout.toolbarVerticalPadding)
            .background(Color.mdBackground)
    }
}

struct ModemDeckLineTag: View {
    let line: ModemDeckLine
    /// Dot + name without the tag chrome, for secondary rows such as the call subtitle.
    var compact = false

    var body: some View {
        if compact {
            HStack(spacing: 6) {
                Circle()
                    .fill(line.palette.foreground)
                    .frame(width: ModemDeckLayout.indicatorDotSize, height: ModemDeckLayout.indicatorDotSize)
                    .accessibilityHidden(true)
                Text(line.displayName)
                    .lineLimit(1)
            }
        } else {
            tag
        }
    }

    private var tag: some View {
        Text(line.displayName)
            .font(.caption.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundColor(line.palette.foreground)
            .padding(.horizontal, ModemDeckSpacing.xs)
            .padding(.vertical, 3)
            .frame(minHeight: 22)
            .background(Capsule().fill(line.palette.soft))
    }
}

struct ModemDeckListDivider: View {
    var leading: CGFloat = ModemDeckLayout.listTextLeading

    var body: some View {
        Rectangle()
            .fill(Color.mdBorder)
            .frame(height: 1)
            .padding(.leading, leading)
    }
}

struct ModemDeckSelectionMark: View {
    let selected: Bool

    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 20, weight: .medium))
            .foregroundColor(selected ? .mdAccent : .mdFaint)
            .frame(width: ModemDeckLayout.listSelectionMarkWidth)
    }
}

/// Long press is the primary selection gesture; this menu also supports switch control and keyboard users.
struct ModemDeckBatchCopyMenu: View {
    @ObservedObject var controller: ModemDeckSessionController
    let items: [ModemDeckCopyItem]
    var body: some View {
        Menu {
            ForEach(items.filter { !$0.value.isEmpty }) { item in
                Button(item.label) { UIPasteboard.general.string = item.value }
            }
        } label: {
            ModemDeckBatchToolbarLabel(title: controller.text("复制", "Copy"), icon: "doc.on.doc")
        }
        .disabled(items.allSatisfy { $0.value.isEmpty })
        .accessibilityLabel(controller.text("复制", "Copy"))
    }
}

/// While a list is selecting, the system bars carry the selection: "Select All · N selected ·
/// Done" in the navigation bar and the actions in the bottom toolbar, in the tab bar's place
/// as in Mail and Photos. Using the system bars lets iPhone Duo move them into its trailing
/// column like every other bar button. The view itself draws nothing.
struct ModemDeckBatchActionBar<Actions: View>: View {
    let selectedCount: Int
    let totalCount: Int
    let busy: Bool
    let selectedText: String
    let selectAllText: String
    let clearAllText: String
    let doneText: String
    let selectAll: () -> Void
    let done: () -> Void
    private let actions: Actions

    init(
        selectedCount: Int,
        totalCount: Int,
        busy: Bool,
        selectedText: String,
        selectAllText: String,
        clearAllText: String,
        doneText: String,
        selectAll: @escaping () -> Void,
        done: @escaping () -> Void,
        @ViewBuilder actions: () -> Actions
    ) {
        self.selectedCount = selectedCount
        self.totalCount = totalCount
        self.busy = busy
        self.selectedText = selectedText
        self.selectAllText = selectAllText
        self.clearAllText = clearAllText
        self.doneText = doneText
        self.selectAll = selectAll
        self.done = done
        self.actions = actions()
    }

    private var allSelected: Bool {
        totalCount > 0 && selectedCount == totalCount
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .navigationTitle(String(format: selectedText, selectedCount))
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(allSelected ? clearAllText : selectAllText, action: selectAll)
                        .disabled(busy || totalCount == 0)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if busy {
                        ProgressView()
                    } else {
                        Button(doneText, action: done)
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("selection-done")
                    }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    actions
                }
            }
            .toolbar(.hidden, for: .tabBar)
    }
}

struct ModemDeckBatchActionButton: View {
    let title: String
    let icon: String
    var destructive = false
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(role: destructive ? .destructive : nil, action: action) {
            ModemDeckBatchToolbarLabel(title: title, icon: icon)
        }
        .tint(destructive ? .mdDanger : nil)
        .disabled(disabled)
    }
}

/// A bar button's glyph; the title is its accessibility label, as in the system toolbars.
struct ModemDeckBatchToolbarLabel: View {
    let title: String
    let icon: String

    var body: some View {
        Label(title, systemImage: icon)
            .labelStyle(.iconOnly)
    }
}

extension ModemDeckLine {
    var palette: ModemDeckLineColor {
        ModemDeckLineColor.preset(lineColor ?? "") ?? .automatic(for: id)
    }

    var tint: Color { palette.foreground }
}

/// An empty or informational state: a glyph, a title and an optional line of detail.
/// `fillsPane` centres it in the whole pane (a list with nothing in it, a detail
/// column with nothing selected); otherwise it sits inside a scrolling page.
struct ModemDeckStateView: View {
    let icon: String
    let title: String
    var detail = ""
    var fillsPane = false

    var body: some View {
        VStack(spacing: 8) {
            ModemDeckStateIcon(icon: icon)
                .padding(.bottom, ModemDeckSpacing.xxs)
            Text(title)
                .font(.headline)
                .foregroundColor(.mdText)
                .multilineTextAlignment(.center)
            if !detail.isEmpty {
                Text(detail)
                    .font(.subheadline)
                    .foregroundColor(.mdMuted)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, fillsPane ? 28 : 36)
        .frame(maxWidth: .infinity, maxHeight: fillsPane ? .infinity : nil)
        .background(fillsPane ? Color.mdBackground : Color.clear)
        .accessibilityElement(children: .combine)
    }
}

/// A title with its value, the row every grouped detail and settings card is built
/// from. Text uses the system text styles, so it follows the user's text size.
struct ModemDeckValueRow: View {
    let title: String
    let value: String
    var icon: String?
    var valueColor = Color.mdMuted

    var body: some View {
        HStack(spacing: 11) {
            if let icon {
                // Any larger, it would cover the title.
                Image(systemName: icon)
                    .font(.body.weight(.medium))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundColor(.mdMuted)
                    .frame(width: ModemDeckLayout.iconColumnWidth)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.body)
                .foregroundColor(.mdText)
            // All the room the title leaves: a spacer in between would take half of it and cut the value off.
            Text(value)
                .font(.subheadline)
                .foregroundColor(valueColor)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, ModemDeckSpacing.xs)
        .frame(minHeight: ModemDeckLayout.compactRowHeight)
    }
}

/// The separator between rows of a grouped card, inset past the icon column.
struct ModemDeckRowDivider: View {
    var body: some View {
        Rectangle().fill(Color.mdBorder).frame(height: 1).padding(.leading, 48)
    }
}

/// The shared empty/state glyph: a muted symbol on a soft circular tile.
struct ModemDeckStateIcon: View {
    let icon: String
    @ScaledMetric(relativeTo: .title) private var size: CGFloat = 56

    var body: some View {
        Image(systemName: icon)
            .font(.title2.weight(.medium))
            .symbolRenderingMode(.hierarchical)
            .foregroundColor(.mdMuted)
            .frame(width: size, height: size)
            .background(Circle().fill(Color.mdSurfaceHover))
            .accessibilityHidden(true)
    }
}

struct ModemDeckInlineError: View {
    let message: String

    var body: some View {
        if !message.isEmpty {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundColor(.mdDanger)
                .padding(.horizontal, ModemDeckSpacing.sm)
                .padding(.vertical, ModemDeckSpacing.xs)
                .background(Color.mdSurface)
                .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.small))
        }
    }
}
