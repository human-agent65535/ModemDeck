import SwiftUI
import UIKit

private enum ModemDeckSettingsSection: String, Identifiable {
    case preferences
    case security
    case notifications
    case calls
    case pairing
    case contacts
    case users
    case devices
    case telegram
    case access
    case diagnostics
    case deviceDiagnostics
    case about

    var id: String { rawValue }
}

struct ModemDeckSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace
    @State private var selectedSection: ModemDeckSettingsSection = .preferences

    private var usesTwoColumns: Bool {
        usesSplitWorkspace
    }

    var body: some View {
        Group {
            if usesTwoColumns {
                ModemDeckSplitColumns(controller: controller, detailID: selectedSection) {
                    titledDirectory
                } detail: {
                    settingsDestination(selectedSection)
                        .environment(\.modemDeckSettingsShowsBackButton, false)
                        .id(selectedSection)
                }
            } else {
                titledDirectory
            }
        }
        .background(Color.mdBackground)
        .task {
            await controller.refreshNotificationStatus()
            controller.refreshMicrophoneStatus()
        }
    }

    private var titledDirectory: some View {
        VStack(spacing: 0) {
            ModemDeckPageHeader(title: controller.text("设置", "Settings"), controller: controller)
            settingsDirectory
        }
    }

    private var settingsDirectory: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                // Who is signed in leads the page, as in the system Settings app.
                profileRow
                    .modemDeckSettingsGroup()
                    .padding(.top, ModemDeckSpacing.xs)

                settingsGroupLabel(controller.text("个人", "Personal"))
                VStack(spacing: 0) {
                directoryItem(
                    .preferences,
                    icon: "slider.horizontal.3",
                    title: controller.text("偏好设置", "Preferences"),
                    subtitle: controller.text("语言、默认线路与账户资料", "Language, default line, and profile")
                )
                ModemDeckListDivider(leading: 74)
                directoryItem(
                    .security,
                    icon: "person.badge.key",
                    title: controller.text("账户与安全", "Account & Security"),
                    subtitle: controller.text("密码、权限与 Apple 设备", "Password, access, and Apple devices")
                )
                ModemDeckListDivider(leading: 74)
                directoryItem(
                    .notifications,
                    icon: "bell.badge",
                    title: controller.text("通知", "Notifications"),
                    subtitle: notificationSubtitle
                )
                ModemDeckListDivider(leading: 74)
                directoryItem(
                    .calls,
                    icon: "phone.connection",
                    title: controller.text("来电与音频", "Calls & Audio"),
                    subtitle: controller.text("CallKit、麦克风与通话录音", "CallKit, microphone, and call recording")
                )
                ModemDeckListDivider(leading: 74)
                directoryItem(
                    .deviceDiagnostics,
                    icon: "waveform.path.ecg",
                    title: controller.text("手机诊断", "Device Diagnostics"),
                    subtitle: controller.text("App 诊断回传与上传状态", "App diagnostic uploads and status")
                )
                ModemDeckListDivider(leading: 74)
                directoryItem(
                    .pairing,
                    icon: "qrcode",
                    title: controller.text("配对", "Pairing"),
                    subtitle: pairingSubtitle
                )
                ModemDeckListDivider(leading: 74)
                directoryItem(
                    .contacts,
                    icon: "person.crop.circle.badge.plus",
                    title: controller.text("联系人", "Contacts"),
                    subtitle: controller.text("从本机通讯录导入", "Import from this device")
                )

                }
                .modemDeckSettingsGroup()

                settingsGroupLabel(controller.text("管理", "Management"))
                VStack(spacing: 0) {
                if controller.session?.role == "admin" {
                    directoryItem(
                        .users,
                        icon: "person.3",
                        title: controller.text("用户", "Users"),
                        subtitle: controller.text("账户、线路权限与 Apple 设备", "Accounts, line access, and Apple devices")
                    )
                    ModemDeckListDivider(leading: 74)
                }
                directoryItem(
                    .devices,
                    icon: "simcard.2",
                    title: controller.text("线路与设备", "Lines & Devices"),
                    subtitle: controller.text("状态、信号、型号与固件", "Status, signal, model, and firmware")
                )
                ModemDeckListDivider(leading: 74)
                directoryItem(
                    .telegram,
                    icon: "paperplane",
                    title: "Telegram",
                    subtitle: controller.text("通知机器人与线路范围", "Notification bots and line scopes")
                )
                if controller.session?.role == "admin" {
                    ModemDeckListDivider(leading: 74)
                    directoryItem(
                        .access,
                        icon: "network.badge.shield.half.filled",
                        title: controller.text("访问", "Access"),
                        subtitle: controller.text("API 连接、凭据与 Apple 推送", "API connection, credential, and Apple push")
                    )
                    ModemDeckListDivider(leading: 74)
                    directoryItem(
                        .diagnostics,
                        icon: "stethoscope",
                        title: controller.text("服务器诊断", "Server Diagnostics"),
                        subtitle: controller.text("数据库、硬件服务与通话运行状态", "Database, hardware service, and call runtime")
                    )
                    ModemDeckListDivider(leading: 74)
                    directoryItem(
                        .about,
                        icon: "info.circle",
                        title: controller.text("关于与更新", "About & Updates"),
                        subtitle: controller.text("版本信息与服务器更新", "Versions and server updates")
                    )
                }

                }
                .modemDeckSettingsGroup()
            }
            .padding(.bottom, ModemDeckSpacing.xl)
        }
        .background(Color.mdBackground)
    }

    private var profileRow: some View {
        let label = HStack(spacing: 13) {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 44))
                .foregroundColor(.mdMuted)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(controller.session?.username ?? "—")
                    .font(.headline)
                    .foregroundColor(.mdText)
                Text(controller.session?.role == "admin"
                     ? controller.text("管理员账户 · 账户与安全", "Administrator · Account & Security")
                     : controller.text("成员账户 · 账户与安全", "Member · Account & Security"))
                    .font(.footnote)
                    .foregroundColor(.mdMuted)
            }
            Spacer(minLength: 10)
            if !usesTwoColumns {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.mdFaint)
            }
        }
        .padding(.horizontal, ModemDeckLayout.listHorizontalPadding)
        .frame(minHeight: ModemDeckLayout.listRowMinHeight)
        .background(usesTwoColumns && selectedSection == .security ? Color.mdSelected : Color.clear)
        .contentShape(Rectangle())
        return Group {
            if usesTwoColumns {
                Button { selectedSection = .security } label: { label }
                    .buttonStyle(.plain)
            } else {
                NavigationLink {
                    settingsDestination(.security)
                } label: { label }
                .buttonStyle(.plain)
            }
        }
        .accessibilityIdentifier("settings-profile")
    }

    private var pairingSubtitle: String {
        let state = controller.isOnline ? controller.text("已连接", "Connected") : controller.text("离线", "Offline")
        return "\(state) · \(controller.serverDisplayName)"
    }

    @ViewBuilder
    private func directoryItem(
        _ section: ModemDeckSettingsSection,
        icon: String,
        title: String,
        subtitle: String
    ) -> some View {
        if usesTwoColumns {
            Button { selectedSection = section } label: {
                ModemDeckSettingsDirectoryRow(
                    icon: icon,
                    title: title,
                    subtitle: subtitle,
                    selected: selectedSection == section,
                    showsChevron: false
                )
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink {
                settingsDestination(section)
            } label: {
                ModemDeckSettingsDirectoryRow(icon: icon, title: title, subtitle: subtitle)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func settingsDestination(_ section: ModemDeckSettingsSection) -> some View {
        switch section {
        case .preferences: ModemDeckPreferencesSettingsView(controller: controller)
        case .security: ModemDeckSecuritySettingsView(controller: controller)
        case .notifications: ModemDeckNotificationSettingsView(controller: controller)
        case .calls: ModemDeckCallSettingsView(controller: controller)
        case .pairing: ModemDeckConnectionSettingsView(controller: controller)
        case .contacts: ModemDeckContactImportSettingsView(controller: controller)
        case .users: ModemDeckUsersSettingsView(controller: controller)
        case .devices: ModemDeckDevicesSettingsView(controller: controller)
        case .telegram: ModemDeckTelegramSettingsView(controller: controller)
        case .access: ModemDeckAccessSettingsView(controller: controller)
        case .diagnostics: ModemDeckDiagnosticsSettingsView(controller: controller)
        case .deviceDiagnostics: ModemDeckDeviceDiagnosticsSettingsView(controller: controller)
        case .about: ModemDeckAboutSettingsView(controller: controller)
        }
    }

    /// The directory row names an unset or unknown state by what the page is for.
    private var notificationSubtitle: String {
        controller.permissionText(
            controller.notificationStatus,
            notDetermined: nil,
            other: controller.text("管理推送通知", "Manage push notifications")
        )
    }

    private func settingsGroupLabel(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundColor(.mdMuted)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, ModemDeckSpacing.md + ModemDeckLayout.listHorizontalPadding)
            .padding(.top, ModemDeckSpacing.lg)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ModemDeckSettingsDirectoryRow: View {
    let icon: String
    let title: String
    let subtitle: String
    var selected = false
    /// Rows that push a page show a chevron; rows that fill the detail column beside them don't.
    var showsChevron = true

    /// Settings-app style tiles: one stable color per destination so rows can be found by color.
    static func tileColor(for icon: String) -> Color {
        switch icon {
        case "slider.horizontal.3": return .mdTileGray
        case "person.badge.key": return .mdBlue
        case "bell.badge": return .mdTileRed
        case "phone.connection": return .mdCallAnswer
        case "waveform.path.ecg", "stethoscope": return .mdTilePurple
        case "qrcode": return .mdTileTeal
        case "person.crop.circle.badge.plus": return .mdTileOrange
        case "person.3": return .mdTileIndigo
        case "simcard.2": return .mdAccent
        case "paperplane": return .mdTileCyan
        case "network.badge.shield.half.filled": return .mdTileBlue
        default: return .mdTileGray
        }
    }

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .symbolVariant(.fill)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.mdOnSolid)
                .frame(width: ModemDeckLayout.smallIconTileSize, height: ModemDeckLayout.smallIconTileSize)
                .background(ModemDeckSettingsDirectoryRow.tileColor(for: icon))
                .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.small))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.mdText)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundColor(.mdMuted)
                    .lineLimit(2)
            }
            Spacer(minLength: 10)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.mdFaint)
            }
        }
        .padding(.horizontal, ModemDeckLayout.listHorizontalPadding)
        .padding(.vertical, ModemDeckSpacing.xs)
        .frame(minHeight: ModemDeckLayout.settingsRowMinHeight)
        .background(selected ? Color.mdSelected : Color.clear)
        .contentShape(Rectangle())
    }
}

private extension View {
    /// An inset-grouped card on the page background, matching the settings detail pages.
    func modemDeckSettingsGroup() -> some View {
        background(Color.mdSurface)
            .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.large))
            .padding(.horizontal, ModemDeckSpacing.md)
    }
}

private struct ModemDeckSettingsShowsBackButtonKey: EnvironmentKey {
    static let defaultValue = true
}

private extension EnvironmentValues {
    var modemDeckSettingsShowsBackButton: Bool {
        get { self[ModemDeckSettingsShowsBackButtonKey.self] }
        set { self[ModemDeckSettingsShowsBackButtonKey.self] = newValue }
    }
}

private struct ModemDeckSettingsDetailScaffold<Content: View>: View {
    let title: String
    let backTitle: String
    let content: Content
    @Environment(\.presentationMode) private var presentationMode
    @Environment(\.modemDeckSettingsShowsBackButton) private var showsBackButton

    init(title: String, backTitle: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.backTitle = backTitle
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                content
                    .frame(maxWidth: ModemDeckLayout.readableContentWidth)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, ModemDeckSpacing.md)
            }
        }
        .background(Color.mdBackground)
        .modemDeckDetailTitle(title)
        .modemDeckInteractiveBack(showsBackButton)
    }
}

private struct ModemDeckSettingsModule<Content: View>: View {
    let title: String
    let footer: String
    let content: Content

    init(title: String, footer: String = "", @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundColor(.mdMuted)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 18)
                .padding(.bottom, 7)
            VStack(spacing: 0) {
                content
            }
            .background(Color.mdSurface)
            .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.medium))
            .overlay(
                RoundedRectangle.modemDeck(ModemDeckRadius.medium)
                    .stroke(Color.mdBorderFaint, lineWidth: ModemDeckStroke.thin)
            )
            .padding(.horizontal, ModemDeckSpacing.md)
            if !footer.isEmpty {
                Text(footer)
                    .font(.footnote)
                    .foregroundColor(.mdMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 18)
                    .padding(.top, 7)
            }
        }
        .padding(.bottom, ModemDeckSpacing.lg)
    }
}

private struct ModemDeckSettingsActionRow: View {
    let title: String
    let icon: String
    var destructive = false
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                if busy {
                    ProgressView().frame(width: ModemDeckLayout.iconColumnWidth)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: ModemDeckLayout.iconColumnWidth)
                }
                Text(title)
                    .font(.subheadline.weight(.medium))
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .opacity(0.45)
            }
            .foregroundColor(destructive ? .mdDanger : .mdAccent)
            .padding(.horizontal, 14)
            .frame(minHeight: ModemDeckLayout.compactRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

private struct ModemDeckSettingsChoice: Identifiable {
    let id: String
    let title: String
}

private struct ModemDeckSettingsMenuRow: View {
    let title: String
    let icon: String
    let value: String
    let choices: [ModemDeckSettingsChoice]
    /// The chosen item, when the row's value says more than that item's title.
    var selectedID: String?
    /// Heads the choices when the chosen item is not what applies now.
    var choicesTitle: String?
    var disabled = false
    let select: (String) -> Void

    var body: some View {
        Menu {
            if let choicesTitle {
                Section(choicesTitle) { choiceButtons }
            } else {
                choiceButtons
            }
        } label: {
            HStack(spacing: 11) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.mdMuted)
                    .frame(width: ModemDeckLayout.iconColumnWidth)
                Text(title)
                    .font(.subheadline)
                    .foregroundColor(.mdText)
                Spacer(minLength: 14)
                Text(value)
                    .font(.subheadline)
                    .foregroundColor(.mdAccent)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.mdFaint)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: ModemDeckLayout.compactRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private var choiceButtons: some View {
        ForEach(choices) { choice in
            Button {
                select(choice.id)
            } label: {
                if selectedID.map({ $0 == choice.id }) ?? (choice.title == value) {
                    Label(choice.title, systemImage: "checkmark")
                } else {
                    Text(choice.title)
                }
            }
        }
    }
}

private struct ModemDeckSettingsStatusRow: View {
    let icon: String
    let title: String
    let detail: String
    var active = true

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(active ? .mdAccent : .mdFaint)
                .frame(width: ModemDeckLayout.iconTileSize, height: ModemDeckLayout.iconTileSize)
                .background(active ? Color.mdAccentSoft : Color.mdSurfaceHover)
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.mdText)
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.mdMuted)
                    .lineLimit(3)
            }
            Spacer(minLength: 10)
            Circle()
                .fill(active ? Color.mdAccent : Color.mdFaint)
                .frame(width: ModemDeckLayout.indicatorDotSize, height: ModemDeckLayout.indicatorDotSize)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: ModemDeckLayout.settingsStatusRowMinHeight)
    }
}

private struct ModemDeckSettingsLoadState: View {
    let loading: Bool
    let error: String
    let emptyText: String

    var body: some View {
        if loading {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 90)
        } else if !error.isEmpty {
            Text(error)
                .font(.footnote)
                .foregroundColor(.mdDanger)
                .padding(14)
                .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.settingsLoadStateMinHeight, alignment: .leading)
        } else {
            Text(emptyText)
                .font(.footnote)
                .foregroundColor(.mdMuted)
                .padding(14)
                .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.settingsLoadStateMinHeight, alignment: .leading)
        }
    }
}

private struct ModemDeckPreferencesSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @StateObject private var contactsStore: ModemDeckContactsStore
    @AppStorage("modemdeck.appearance") private var appearance = ModemDeckAppearance.system.rawValue
    @State private var language = "auto"
    @State private var defaultLineID = ""
    @State private var profileContactID = ""
    @State private var languageBusy = false
    @State private var lineBusy = false
    @State private var profileBusy = false
    @State private var errorMessage = ""

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        _contactsStore = StateObject(wrappedValue: controller.contactsStore)
    }

    private var languageChoices: [ModemDeckSettingsChoice] {
        [
            .init(id: "auto", title: controller.text("自动", "Automatic")),
            .init(id: "zh-CN", title: "简体中文"),
            .init(id: "en-US", title: "English")
        ] + webOnlyLanguageChoice
    }

    /// This app is written in Simplified Chinese and English. The account's language is
    /// shared with the Web client, which has more; one of those is shown as the current
    /// choice so it is not silently replaced, but it is not offered here.
    private static let webOnlyLanguages = [
        "zh-TW": "繁體中文", "ja-JP": "日本語", "vi-VN": "Tiếng Việt", "es-ES": "Español",
        "de-DE": "Deutsch", "fr-FR": "Français", "pt-BR": "Português"
    ]

    private var webOnlyLanguageChoice: [ModemDeckSettingsChoice] {
        guard let name = Self.webOnlyLanguages[language] else { return [] }
        return [.init(id: language, title: name)]
    }

    private var lineChoices: [ModemDeckSettingsChoice] {
        (controller.bootstrap?.lineCatalog ?? []).map {
            .init(id: $0.id, title: $0.displayName)
        }
    }

    private var profileChoices: [ModemDeckSettingsChoice] {
        [
            .init(id: "", title: controller.text("不使用资料联系人", "No Profile Contact"))
        ] + contactsStore.contacts.map {
            .init(id: $0.id, title: $0.displayName)
        }
    }

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: controller.text("偏好设置", "Preferences"),
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            ModemDeckSettingsModule(title: controller.text("个人资料", "Profile")) {
                ModemDeckValueRow(
                    title: controller.text("账户", "Account"),
                    value: controller.session?.username ?? "—",
                    icon: "person.crop.circle"
                )
                ModemDeckRowDivider()
                ModemDeckSettingsMenuRow(
                    title: controller.text("资料联系人", "Profile Contact"),
                    icon: "person.text.rectangle",
                    value: profileContactText,
                    choices: profileChoices,
                    disabled: profileBusy || contactsStore.loading
                ) { updateProfileContact($0) }
            }

            ModemDeckSettingsModule(
                title: controller.text("应用偏好", "App Preferences"),
                footer: controller.text(
                    "语言和默认线路会同步到同一账户的 Web 与 Apple 设备。本应用提供简体中文和英文，其他语言只在 Web 上显示。",
                    "Language and default line sync across Web and Apple devices on this account. This app is in Simplified Chinese and English; other languages appear on the Web only."
                )
            ) {
                ModemDeckSettingsMenuRow(
                    title: controller.text("语言", "Language"),
                    icon: "globe",
                    value: languageTitle,
                    choices: languageChoices,
                    disabled: languageBusy
                ) { updateLanguage($0) }
                ModemDeckRowDivider()
                ModemDeckSettingsMenuRow(
                    title: controller.text("默认线路", "Default Line"),
                    icon: "simcard",
                    value: defaultLineTitle,
                    choices: lineChoices,
                    disabled: lineBusy || lineChoices.isEmpty
                ) { updateDefaultLine($0) }
            }

            ModemDeckSettingsModule(title: controller.text("外观", "Appearance"),
                footer: controller.text("仅用于这台设备。", "Applies to this device.")) {
                ModemDeckSettingsMenuRow(title: controller.text("显示模式", "Display Mode"), icon: "circle.lefthalf.filled",
                    value: appearanceChoices.first(where: { $0.id == appearance })?.title ?? appearance,
                    choices: appearanceChoices) { appearance = $0 }
            }

            if !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundColor(.mdDanger)
                    .padding(.horizontal, 18)
            }
        }
        .onAppear { synchronize() }
        .onChange(of: controller.bootstrap) { _ in synchronize() }
        .task { await contactsStore.load() }
    }

    private var appearanceChoices: [ModemDeckSettingsChoice] {
        [
            .init(id: "system", title: controller.text("跟随系统", "System")),
            .init(id: "light", title: controller.text("浅色", "Light")),
            .init(id: "dark", title: controller.text("深色", "Dark"))
        ]
    }

    private var languageTitle: String {
        languageChoices.first(where: { $0.id == language })?.title ?? language
    }

    private var defaultLineTitle: String {
        lineChoices.first(where: { $0.id == defaultLineID })?.title ??
            controller.text("未设置", "Not Set")
    }

    private var profileContactText: String {
        profileChoices.first(where: { $0.id == profileContactID })?.title ??
            controller.text("未设置", "Not Set")
    }

    private func synchronize() {
        language = controller.bootstrap?.systemSettings.language ?? controller.session?.language ?? "auto"
        defaultLineID = controller.bootstrap?.lineSettings.defaultLineId ?? ""
        profileContactID = controller.session?.profileContactId ?? ""
    }

    private func updateProfileContact(_ next: String) {
        guard next != profileContactID, !profileBusy else { return }
        let previous = profileContactID
        profileContactID = next
        profileBusy = true
        errorMessage = ""
        Task {
            do {
                try await controller.api.setAccountContact(next)
                await controller.refresh()
            } catch {
                profileContactID = previous
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                errorMessage = error.localizedDescription
            }
            profileBusy = false
        }
    }

    private func updateLanguage(_ next: String) {
        guard next != language, let revision = controller.bootstrap?.systemSettings.revision else { return }
        let previous = language
        language = next
        languageBusy = true
        errorMessage = ""
        Task {
            do {
                _ = try await controller.api.updateSystemSettings(language: next, revision: revision)
                await controller.refresh()
            } catch {
                language = previous
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                errorMessage = error.localizedDescription
            }
            languageBusy = false
        }
    }

    private func updateDefaultLine(_ next: String) {
        guard next != defaultLineID, let revision = controller.bootstrap?.lineSettings.revision else { return }
        let previous = defaultLineID
        defaultLineID = next
        lineBusy = true
        errorMessage = ""
        Task {
            do {
                _ = try await controller.api.updateLineSettings(defaultLineID: next, revision: revision)
                await controller.refresh()
            } catch {
                defaultLineID = previous
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                errorMessage = error.localizedDescription
            }
            lineBusy = false
        }
    }
}

private struct ModemDeckSecuritySettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @State private var sessions: [ModemDeckAccountSession] = []
    @State private var loading = true
    @State private var errorMessage = ""
    @State private var passwordSheetOpen = false
    @State private var revokingSessionID = ""
    @State private var sessionToRevoke: ModemDeckAccountSession?

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: controller.text("账户与安全", "Account & Security"),
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            ModemDeckSettingsModule(title: controller.text("当前身份", "Current Identity")) {
                ModemDeckValueRow(
                    title: controller.text("用户名", "Username"),
                    value: controller.session?.username ?? "—",
                    icon: "person.crop.circle"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("角色", "Role"),
                    value: roleText,
                    icon: "person.badge.key"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("可用线路", "Allowed Lines"),
                    value: allowedLinesText,
                    icon: "simcard.2"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("凭据存储", "Credential Storage"),
                    value: "iOS Keychain",
                    icon: "key.fill",
                    valueColor: .mdAccent
                )
            }

            ModemDeckSettingsModule(
                title: controller.text("密码", "Password"),
                footer: controller.text(
                    "修改密码会注销全部网页会话与已配对 Apple 设备，本机也需要重新配对。",
                    "Changing the password signs out every Web session and paired Apple device, including this one."
                )
            ) {
                ModemDeckSettingsActionRow(
                    title: controller.text("修改账户密码", "Change Account Password"),
                    icon: "key"
                ) {
                    passwordSheetOpen = true
                }
            }

            ModemDeckSettingsModule(
                title: controller.text("Apple 设备", "Apple Devices"),
                footer: controller.text(
                    "可在这里注销其他已配对设备；当前设备请从“配对”中撤销。",
                    "Sign out other paired devices here. Disconnect the current device from Pairing."
                )
            ) {
                if sessions.isEmpty {
                    ModemDeckSettingsLoadState(
                        loading: loading,
                        error: errorMessage,
                        emptyText: controller.text("没有设备信息。", "No device information.")
                    )
                } else {
                    ForEach(Array(sessions.enumerated()), id: \.element.id) { index, session in
                        if index > 0 { ModemDeckRowDivider() }
                        ModemDeckAccountSessionSettingsRow(
                            title: sessionTitle(session),
                            detail: sessionDetail(session),
                            current: session.current,
                            busy: revokingSessionID == session.id,
                            signOutTitle: controller.text("注销设备", "Sign Out"),
                            currentTitle: controller.text("本机", "This iPhone")
                        ) { sessionToRevoke = session }
                    }
                }
            }
        }
        .task { await load() }
        .sheet(isPresented: $passwordSheetOpen) {
            ModemDeckPasswordChangeSheet(controller: controller) {
                passwordSheetOpen = false
                Task { await controller.passwordChanged() }
            }
        }
        .alert(item: $sessionToRevoke) { session in
            Alert(
                title: Text(controller.text("注销这台设备？", "Sign Out This Device?")),
                message: Text(controller.text(
                    "\(sessionTitle(session)) 将需要重新扫描配对二维码。",
                    "\(sessionTitle(session)) will need to scan a new pairing QR code."
                )),
                primaryButton: .destructive(Text(controller.text("注销", "Sign Out"))) {
                    revoke(session)
                },
                secondaryButton: .cancel(Text(controller.text("取消", "Cancel")))
            )
        }
    }

    private var roleText: String {
        controller.session?.role == "admin"
            ? controller.text("管理员", "Administrator")
            : controller.text("成员", "Member")
    }

    private var allowedLinesText: String {
        let ids = controller.session?.allowedLineIds ?? []
        if ids.isEmpty { return controller.text("全部", "All") }
        let names = ids.map { id in
            controller.bootstrap?.catalogLine(id: id)?.displayName ?? id
        }
        return names.joined(separator: ", ")
    }

    private func sessionTitle(_ session: ModemDeckAccountSession) -> String {
        if let device = session.device { return device.displayName }
        let agent = session.userAgent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return agent.isEmpty
            ? (session.kind == "ios" ? controller.text("Apple 设备", "Apple Device") : controller.text("网页会话", "Web Session"))
            : agent
    }

    private func sessionDetail(_ session: ModemDeckAccountSession) -> String {
        var parts: [String] = []
        if let device = session.device {
            let system = [device.osName, device.osVersion]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if !system.isEmpty { parts.append(system) }
            let version = [device.appVersion, device.appBuild.map { "(\($0))" }]
                .compactMap { $0 }
                .joined(separator: " ")
            if !version.isEmpty { parts.append("ModemDeck \(version)") }
        }
        if let last = session.lastSeenAt, !last.isEmpty {
            parts.append(controller.text("最近活动 \(controller.dateText(last))", "Last active \(controller.dateText(last))"))
        }
        if session.current { parts.append(controller.text("当前设备", "Current device")) }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        loading = true
        do {
            sessions = try await controller.api.accountSessions()
                .sorted { left, right in
                    if left.current != right.current { return left.current }
                    return (left.lastSeenAt ?? left.createdAt) > (right.lastSeenAt ?? right.createdAt)
                }
            errorMessage = ""
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
        }
        loading = false
    }

    private func revoke(_ session: ModemDeckAccountSession) {
        guard !session.current, revokingSessionID.isEmpty else { return }
        revokingSessionID = session.id
        errorMessage = ""
        Task {
            do {
                try await controller.api.revokeAccountSession(id: session.id)
                sessions.removeAll { $0.id == session.id }
            } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                errorMessage = error.localizedDescription
            }
            revokingSessionID = ""
        }
    }
}

private struct ModemDeckAccountSessionSettingsRow: View {
    let title: String
    let detail: String
    let current: Bool
    let busy: Bool
    let signOutTitle: String
    var currentTitle = "Current"
    let signOut: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "iphone")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.mdAccent)
                .frame(width: ModemDeckLayout.iconTileSize, height: ModemDeckLayout.iconTileSize)
                .background(Color.mdAccentSoft)
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.mdText)
                    .lineLimit(1)
                Text(detail)
                    .font(.footnote)
                    .foregroundColor(.mdMuted)
                    .lineLimit(3)
            }
            Spacer(minLength: 8)
            if current {
                Text(currentTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.mdAccentStrong)
                    .padding(.horizontal, ModemDeckSpacing.xs)
                    .frame(minHeight: ModemDeckLayout.badgeMinHeight)
                    .background(Color.mdAccentSoft)
                    .clipShape(Capsule())
            } else {
                Button(action: signOut) {
                    Group {
                        if busy {
                            ProgressView()
                        } else {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                        }
                    }
                    .font(.body.weight(.semibold))
                    .foregroundColor(.mdDanger)
                    .frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.controlHitSize)
                    .background(Color.mdDangerSoft)
                    .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.medium))
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel(signOutTitle)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: ModemDeckLayout.accountSessionRowMinHeight)
    }
}

private struct ModemDeckPasswordChangeSheet: View {
    @ObservedObject var controller: ModemDeckSessionController
    let changed: () -> Void
    @Environment(\.presentationMode) private var presentationMode
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmation = ""
    @State private var saving = false
    @State private var errorMessage = ""

    private var canSubmit: Bool {
        !currentPassword.isEmpty && !newPassword.isEmpty && !confirmation.isEmpty && !saving
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    SecureField(controller.text("当前密码", "Current Password"), text: $currentPassword)
                        .textContentType(.password)
                    SecureField(controller.text("新密码", "New Password"), text: $newPassword)
                        .textContentType(.newPassword)
                    SecureField(controller.text("确认新密码", "Confirm New Password"), text: $confirmation)
                        .textContentType(.newPassword)
                } footer: {
                    Text(controller.text(
                        "至少 8 个字符。修改后所有设备都需要重新登录或配对。",
                        "Use at least 8 characters. Every device must sign in or pair again afterward."
                    ))
                }

                if !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundColor(.mdDanger)
                    }
                }
            }
            .navigationTitle(controller.text("修改密码", "Change Password"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(controller.text("取消", "Cancel")) {
                        presentationMode.wrappedValue.dismiss()
                    }
                    .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        submit()
                    } label: {
                        if saving {
                            ProgressView()
                        } else {
                            Text(controller.text("保存", "Save"))
                        }
                    }
                    .disabled(!canSubmit)
                }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(saving)
    }

    private func submit() {
        guard canSubmit else { return }
        if let validation = validationError {
            errorMessage = validation
            return
        }
        saving = true
        errorMessage = ""
        Task {
            do {
                try await controller.api.changePassword(
                    currentPassword: currentPassword,
                    newPassword: newPassword
                )
                changed()
            } catch let error as ModemDeckAPIError {
                errorMessage = error.passwordChangeDescription(chinese: controller.usesChinese)
                saving = false
            } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                errorMessage = error.localizedDescription
                saving = false
            }
        }
    }

    private var validationError: String? {
        if newPassword.count < 8 {
            return controller.text("新密码至少需要 8 个字符。", "The new password needs at least 8 characters.")
        }
        if newPassword.utf8.count > 1024 || newPassword.contains("\0") {
            return controller.text("新密码包含不支持的内容。", "The new password contains unsupported content.")
        }
        if newPassword == currentPassword {
            return controller.text("新密码不能与当前密码相同。", "The new password must differ from the current password.")
        }
        if newPassword != confirmation {
            return controller.text("两次输入的新密码不一致。", "The new passwords do not match.")
        }
        return nil
    }
}

private struct ModemDeckNotificationSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @State private var statusMessage = ""
    @State private var statusIsError = false

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: controller.text("通知", "Notifications"),
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            ModemDeckSettingsModule(
                title: controller.text("推送通知", "Push Notifications"),
                footer: controller.text(
                    "短信提醒通过 APNs 到达；来电通过 PushKit 唤醒 CallKit。",
                    "SMS alerts arrive through APNs; incoming calls wake CallKit through PushKit."
                )
            ) {
                ModemDeckValueRow(
                    title: controller.text("通知权限", "Notification Permission"),
                    value: notificationStatusText,
                    icon: "bell.badge",
                    valueColor: notificationStatusColor
                )
                ModemDeckRowDivider()
                if controller.notificationStatus == "not_determined" {
                    ModemDeckSettingsActionRow(
                        title: controller.text("允许通知", "Allow Notifications"),
                        icon: "checkmark.circle"
                    ) {
                        Task { await controller.requestNotificationPermission() }
                    }
                } else {
                    ModemDeckSettingsActionRow(
                        title: controller.text("打开系统通知设置", "Open Notification Settings"),
                        icon: "gearshape"
                    ) {
                        controller.openNotificationSettings()
                    }
                }
                ModemDeckRowDivider()
                ModemDeckSettingsActionRow(
                    title: controller.text("发送本机测试通知", "Send Local Test Notification"),
                    icon: "paperplane"
                ) {
                    Task {
                        let scheduled = await controller.scheduleLocalTestNotification()
                        statusIsError = !scheduled
                        statusMessage = scheduled
                            ? controller.text("测试通知已安排。", "Test notification scheduled.")
                            : controller.errorMessage
                    }
                }
            }

            if !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.footnote)
                    .foregroundColor(statusIsError ? .mdDanger : .mdAccent)
                    .padding(.horizontal, 18)
            }
        }
        .task { await controller.refreshNotificationStatus() }
    }

    private var notificationStatusText: String {
        controller.permissionText(
            controller.notificationStatus,
            notDetermined: controller.text("未设置", "Not Set"),
            other: controller.text("未知", "Unknown")
        )
    }

    private var notificationStatusColor: Color {
        switch controller.notificationStatus {
        case "authorized", "provisional": return .mdAccent
        case "denied": return .mdDanger
        default: return .mdMuted
        }
    }
}

private struct ModemDeckCallSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var callController: ModemDeckCallController
    @ObservedObject private var incomingCallMode: ModemDeckIncomingCallModeStore
    @State private var recordingSettings: ModemDeckRecordingSettings?
    @State private var recordingBusy = false
    @State private var testCallBusy = false
    @State private var statusMessage = ""

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        _callController = ObservedObject(wrappedValue: controller.callController)
        _incomingCallMode = ObservedObject(wrappedValue: controller.incomingCallMode)
    }

    /// Only an administrator may read or change the account-wide call mode.
    private var managesIncomingCallMode: Bool { controller.session?.role == "admin" }

    private var callBehaviorFooter: String {
        let audio = controller.text(
            "接听后由 CallKit 管理系统音频；App 内保留静音、键盘和录音控制。",
            "CallKit owns system audio after answering. Mute, keypad, and recording remain in the app."
        )
        guard managesIncomingCallMode else { return audio }
        return controller.text(
            "免打扰对所有线路生效：来电不响铃，并自动拒接；线路不支持拒接时只静默。也可在首页切换。",
            "Do Not Disturb covers every line: a call rings nobody and is rejected; a line that cannot reject only stays silent. Also on Recents."
        ) + "\n" + audio
    }

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: controller.text("来电与音频", "Calls & Audio"),
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            ModemDeckSettingsModule(
                title: controller.text("通话行为", "Call Behavior"),
                footer: callBehaviorFooter
            ) {
                if managesIncomingCallMode {
                    ModemDeckSettingsMenuRow(
                        title: controller.text("来电模式", "Incoming Calls"),
                        icon: incomingCallMode.doNotDisturb == true ? "moon.fill" : "moon",
                        value: incomingCallModeText(incomingCallMode.doNotDisturb),
                        choices: [false, true].map {
                            ModemDeckSettingsChoice(id: $0 ? "do_not_disturb" : "receive", title: incomingCallModeText($0))
                        },
                        disabled: incomingCallMode.settings == nil || incomingCallMode.saving
                    ) { updateDoNotDisturb($0 == "do_not_disturb") }
                    .accessibilityIdentifier("settings-incoming-call-mode")
                    ModemDeckRowDivider()
                }
                Toggle(
                    controller.text("默认录制通话", "Record Calls by Default"),
                    isOn: Binding(
                        get: { recordingSettings?.defaultEnabled ?? false },
                        set: { updateRecordingDefault($0) }
                    )
                )
                .font(.subheadline)
                .foregroundColor(.mdText)
                .tint(.mdAccent)
                .padding(.horizontal, 14)
                .frame(minHeight: ModemDeckLayout.compactRowHeight)
                .disabled(recordingSettings == nil || recordingBusy)
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: "CallKit",
                    value: controller.text("已接入", "Enabled"),
                    icon: "phone.connection",
                    valueColor: .mdAccent
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("麦克风", "Microphone"),
                    value: microphoneStatusText,
                    icon: "mic",
                    valueColor: controller.microphoneStatus == "denied" ? .mdDanger : .mdMuted
                )
                if controller.microphoneStatus != "authorized" {
                    ModemDeckRowDivider()
                    ModemDeckSettingsActionRow(
                        title: controller.microphoneStatus == "denied"
                            ? controller.text("打开麦克风设置", "Open Microphone Settings")
                            : controller.text("允许麦克风", "Allow Microphone"),
                        icon: "mic.badge.plus"
                    ) {
                        requestMicrophone()
                    }
                }
            }

            ModemDeckSettingsModule(
                title: controller.text("通话测试", "Call Test"),
                footer: controller.text(
                    "5 秒后会收到测试来电，可先锁屏。接听后，听提示音、说几句话，再听声音回放；60 秒自动结束。不使用 SIM，声音只在内存中短暂回放。",
                    "A test call arrives in 5 seconds, so you can lock your screen first. Answer, listen for the tone, speak, then hear your voice played back. Ends after 60 seconds. No SIM is used; audio stays briefly in memory."
                )
            ) {
                ModemDeckSettingsActionRow(
                    title: testCallBusy
                        ? controller.text("正在安排测试来电…", "Scheduling Test Call…")
                        : controller.text("开始通话测试", "Start Call Test"),
                    icon: "phone.arrow.down.left",
                    busy: testCallBusy
                ) {
                    sendTestCall()
                }
                .disabled(callController.call != nil)
            }

            if !testStatusMessage.isEmpty {
                Text(testStatusMessage)
                    .font(.footnote)
                    .foregroundColor(.mdAccent)
                    .padding(.horizontal, 18)
            }
            if !controller.errorMessage.isEmpty {
                Text(controller.errorMessage)
                    .font(.footnote)
                    .foregroundColor(.mdDanger)
                    .padding(.horizontal, 18)
            }
        }
        .task {
            controller.refreshMicrophoneStatus()
            if managesIncomingCallMode { await loadCallSettings() }
            await loadRecordingSettings()
        }
    }

    /// The microphone has no provisional state, so "provisional" reads as unknown here.
    private var microphoneStatusText: String {
        controller.permissionText(
            controller.microphoneStatus,
            recognizesProvisional: false,
            notDetermined: controller.text("未设置", "Not Set"),
            other: controller.text("未知", "Unknown")
        )
    }

    private func requestMicrophone() {
        if controller.microphoneStatus == "denied" {
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
        } else {
            Task { await controller.requestMicrophonePermission() }
        }
    }

    private func loadRecordingSettings() async {
        do {
            recordingSettings = try await controller.api.recordingSettings()
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            controller.errorMessage = error.localizedDescription
        }
    }

    private func incomingCallModeText(_ doNotDisturb: Bool?) -> String {
        guard let doNotDisturb else { return "—" }
        return doNotDisturb
            ? controller.text("免打扰", "Do Not Disturb")
            : controller.text("接听来电", "Receive Calls")
    }

    private func loadCallSettings() async {
        do {
            try await incomingCallMode.load()
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            controller.errorMessage = error.localizedDescription
        }
    }

    private func updateDoNotDisturb(_ enabled: Bool) {
        Task {
            do {
                try await incomingCallMode.setDoNotDisturb(enabled)
                controller.errorMessage = ""
            } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                controller.errorMessage = error.localizedDescription
            }
        }
    }

    private func updateRecordingDefault(_ enabled: Bool) {
        guard let current = recordingSettings, !recordingBusy else { return }
        recordingBusy = true
        Task {
            do {
                recordingSettings = try await controller.api.updateRecordingSettings(
                    enabled: enabled,
                    revision: current.revision
                )
                controller.errorMessage = ""
            } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                controller.errorMessage = error.localizedDescription
            }
            recordingBusy = false
        }
    }

    private func sendTestCall() {
        guard !testCallBusy, callController.call == nil else { return }
        testCallBusy = true
        statusMessage = ""
        callController.testCallResult = ""
        controller.errorMessage = ""
        Task {
            defer { testCallBusy = false }
            do {
                let granted = await withCheckedContinuation { continuation in
                    ModemDeckPushCoordinator.shared.requestMicrophoneAccess { continuation.resume(returning: $0) }
                }
                controller.refreshMicrophoneStatus()
                guard granted else {
                    controller.errorMessage = controller.text("请允许麦克风访问后再开始通话测试。", "Allow microphone access before starting the call test.")
                    return
                }
                guard callController.call == nil else { return }
                let result = try await controller.api.sendIOSTestCall(language: controller.usesChinese ? "zh" : "en")
                statusMessage = controller.text("测试来电将在 5 秒后发起，现在可以锁屏。", "Your test call starts in 5 seconds. You can lock the screen now.")
                for _ in 0..<25 {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    let status = try await controller.api.audioTestStatus(id: result.id)
                    if status.phase == "failed" {
                        statusMessage = ""
                        controller.errorMessage = controller.text("测试来电发送失败，请检查推送注册与服务器连接。", "The test call could not be delivered. Check push registration and the server connection.")
                        return
                    }
                    if status.phase == "active" || status.testPhase == "ringing" {
                        statusMessage = controller.text("测试来电已发送，请接听并按照提示测试声音。", "Test call sent. Answer and follow the audio test prompts.")
                        return
                    }
                    if status.phase == "ended" { statusMessage = controller.text("测试已结束。", "Test ended."); return }
                }
                statusMessage = controller.text("服务器尚未确认来电送达，请稍后重试。", "The server has not confirmed call delivery. Try again shortly.")
            } catch {
                statusMessage = ""
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                controller.errorMessage = error.localizedDescription
            }
        }
    }

    private var testStatusMessage: String {
        switch callController.testCallResult {
        case "connected": return controller.text("测试音频连接已建立。能听到自己的回放，表示收音与播放均可用。", "Test audio connected. Hearing your own playback confirms that capture and playback work.")
        case "failed": return controller.text("测试连接失败，请查看失败提示后重试。", "The test connection failed. Check the error and try again.")
        case "cancelled": return controller.text("测试已结束，未建立音频连接。", "The test ended before audio connected.")
        default: return statusMessage
        }
    }
}

private struct ModemDeckDevicesSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var incomingCallMode: ModemDeckIncomingCallModeStore
    @State private var devices: [ModemDeckManagedDevice] = []
    @State private var loading = true
    @State private var errorMessage = ""
    @State private var policyError = ""

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        _incomingCallMode = ObservedObject(wrappedValue: controller.incomingCallMode)
    }

    private var lines: [ModemDeckLine] {
        controller.bootstrap?.lineCatalog ?? []
    }

    private var linePolicies: [String: ModemDeckLineIncomingCalls] { incomingCallMode.linePolicies }

    private func policyTitle(_ policy: String) -> String {
        ModemDeckIncomingCallPolicyText.title(policy, controller.text)
    }

    /// What applies to the line now: the account-wide mode while it overrides
    /// the line, otherwise the line's own choice.
    private func policyValue(_ incoming: ModemDeckLineIncomingCalls?) -> String {
        guard let incoming else {
            return incomingCallMode.linePoliciesLoaded ? controller.text("不可用", "Unavailable") : "—"
        }
        return ModemDeckIncomingCallPolicyText.summary(incoming, controller.text)
    }

    private var policyFooter: String {
        var text = controller.text(
            "全局免打扰对所有线路生效，关闭后恢复各线路自己的设置。免打扰时来电不响铃，并自动拒接。",
            "Do Not Disturb for the account covers every line; each line’s own setting returns when it is off. A call then rings nobody and is rejected."
        )
        let silentOnly = lines.filter { linePolicies[$0.id]?.enforcement.available == false }.map(\.displayName)
        if !silentOnly.isEmpty {
            text += "\n" + controller.text(
                "不支持拒接、只会静默的线路：",
                "Cannot reject, so only stays silent: "
            ) + silentOnly.joined(separator: controller.text("、", ", "))
        }
        return text
    }

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: controller.text("线路与设备", "Lines & Devices"),
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            ModemDeckSettingsModule(title: controller.text("蜂窝线路", "Cellular Lines")) {
                if lines.isEmpty {
                    ModemDeckSettingsLoadState(
                        loading: controller.bootstrap == nil,
                        error: "",
                        emptyText: controller.text("没有线路。", "No lines.")
                    )
                } else {
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        if index > 0 { ModemDeckRowDivider() }
                        ModemDeckSettingsStatusRow(
                            icon: "simcard",
                            title: line.displayName,
                            detail: lineDetail(line),
                            active: line.registered
                        )
                    }
                }
            }

            if !lines.isEmpty {
                ModemDeckSettingsModule(
                    title: controller.text("来电策略", "Incoming Call Policy"),
                    footer: policyFooter
                ) {
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        if index > 0 { ModemDeckRowDivider() }
                        let incoming = linePolicies[line.id]
                        ModemDeckSettingsMenuRow(
                            title: line.displayName,
                            icon: incoming.map(incomingCallMode.doNotDisturb) == true ? "moon.fill" : "moon",
                            value: policyValue(incoming),
                            choices: ModemDeckIncomingCallPolicyText.choices.map {
                                ModemDeckSettingsChoice(id: $0, title: policyTitle($0))
                            },
                            selectedID: incoming.map { ModemDeckIncomingCallPolicyText.choice($0.policy) },
                            choicesTitle: incoming.flatMap {
                                incomingCallMode.accountDoNotDisturb($0)
                                    ? ModemDeckIncomingCallPolicyText.afterAccountOff(controller.text)
                                    : nil
                            },
                            disabled: incoming == nil || incomingCallMode.savingLineID != nil || !controller.isOnline
                        ) { setPolicy($0, line: line) }
                        .accessibilityValue(incoming.map {
                            ModemDeckIncomingCallPolicyText.spokenSummary($0, controller.text)
                        } ?? policyValue(nil))
                        .accessibilityIdentifier("line-incoming-policy-" + line.id)
                    }
                }
                if !policyError.isEmpty {
                    Text(policyError)
                        .font(.footnote)
                        .foregroundColor(.mdDanger)
                        .padding(.horizontal, 18)
                        .padding(.bottom, ModemDeckSpacing.lg)
                }
            }

            ModemDeckSettingsModule(
                title: controller.text("模组", "Modems"),
                footer: controller.text(
                    "设备配置仍由 Web 管理台完成；这里显示当前运行状态。",
                    "Configuration remains in the Web console; this page shows live status."
                )
            ) {
                if devices.isEmpty {
                    ModemDeckSettingsLoadState(
                        loading: loading,
                        error: errorMessage,
                        emptyText: controller.text("没有设备。", "No devices.")
                    )
                } else {
                    ForEach(Array(devices.enumerated()), id: \.element.id) { index, device in
                        if index > 0 { ModemDeckRowDivider() }
                        ModemDeckSettingsStatusRow(
                            icon: "antenna.radiowaves.left.and.right",
                            title: device.name.isEmpty ? device.model : device.name,
                            detail: deviceDetail(device),
                            active: device.present
                        )
                    }
                }
            }
        }
        .task { await load() }
        .task(id: lines.map(\.id)) { await loadLinePolicies() }
    }

    private func loadLinePolicies() async {
        let lineIDs = lines.map(\.id)
        guard !lineIDs.isEmpty else { return }
        if controller.session?.role == "admin" {
            // Failure is not shown: each line still carries the global value it was read with.
            do { try await incomingCallMode.load() } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            }
        }
        await incomingCallMode.loadLinePolicies(lineIDs: lineIDs)
    }

    private func setPolicy(_ policy: String, line: ModemDeckLine) {
        Task {
            do {
                try await incomingCallMode.setLinePolicy(policy, lineID: line.id)
                policyError = ""
            } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                policyError = error.localizedDescription
            }
        }
    }

    private func lineDetail(_ line: ModemDeckLine) -> String {
        var parts = [line.phoneNumber, line.networkName, line.registrationState]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let signal = line.signalQuality { parts.append("\(signal)%") }
        if !line.deviceName.isEmpty { parts.append(line.deviceName) }
        return parts.joined(separator: " · ")
    }

    private func deviceDetail(_ device: ModemDeckManagedDevice) -> String {
        var parts = [device.model, device.firmware, device.port]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let signal = device.signalQuality { parts.append("\(signal)%") }
        let iccid = device.currentIccid.trimmingCharacters(in: .whitespacesAndNewlines)
        if !iccid.isEmpty { parts.append("SIM ••••\(iccid.suffix(4))") }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        loading = true
        do {
            devices = try await controller.api.managedDevices()
            errorMessage = ""
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
        }
        loading = false
    }
}

private struct ModemDeckUsersSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @State private var users: [ModemDeckUserSummary] = []
    @State private var loading = true
    @State private var errorMessage = ""

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: controller.text("用户", "Users"),
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            ModemDeckSettingsModule(
                title: controller.text("账户与权限", "Accounts & Access"),
                footer: controller.text(
                    "创建用户、修改线路范围和重置密码请使用 Web 管理台。",
                    "Use the Web console to create users, edit line scopes, or reset passwords."
                )
            ) {
                if users.isEmpty {
                    ModemDeckSettingsLoadState(
                        loading: loading,
                        error: errorMessage,
                        emptyText: controller.text("没有用户。", "No users.")
                    )
                } else {
                    ForEach(Array(users.enumerated()), id: \.element.id) { index, user in
                        if index > 0 { ModemDeckRowDivider() }
                        ModemDeckSettingsStatusRow(
                            icon: user.role == "admin" ? "person.badge.key.fill" : "person.fill",
                            title: userTitle(user),
                            detail: userDetail(user),
                            active: user.enabled
                        )
                    }
                }
            }
        }
        .task { await load() }
    }

    private func userTitle(_ user: ModemDeckUserSummary) -> String {
        let profileName = user.profileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return profileName.isEmpty ? user.username : profileName
    }

    private func userDetail(_ user: ModemDeckUserSummary) -> String {
        var parts = [
            user.role == "admin"
                ? controller.text("管理员", "Administrator")
                : controller.text("成员", "Member")
        ]
        if user.role != "admin" {
            let names = user.lineIds.compactMap { id in
                controller.bootstrap?.catalogLine(id: id)?.displayName
            }
            parts.append(names.isEmpty
                         ? controller.text("无线路", "No lines")
                         : names.joined(separator: ", "))
        }
        if user.iosPairingEnabled {
            parts.append(controller.text(
                "Apple 设备 \(user.iosPairingDeviceCount)/3",
                "Apple devices \(user.iosPairingDeviceCount)/3"
            ))
        }
        if !user.enabled { parts.append(controller.text("已停用", "Disabled")) }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        loading = true
        do {
            users = try await controller.api.users()
            errorMessage = ""
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
        }
        loading = false
    }
}

private struct ModemDeckTelegramSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @State private var units: [ModemDeckTelegramUnitSummary] = []
    @State private var loading = true
    @State private var errorMessage = ""

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: "Telegram",
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            ModemDeckSettingsModule(
                title: controller.text("通知机器人", "Notification Bots"),
                footer: controller.text(
                    "机器人密钥和收件人配置请在 Web 管理台修改。",
                    "Edit bot secrets and recipients in the Web console."
                )
            ) {
                if units.isEmpty {
                    ModemDeckSettingsLoadState(
                        loading: loading,
                        error: errorMessage,
                        emptyText: controller.text("没有 Telegram 机器人。", "No Telegram bots.")
                    )
                } else {
                    ForEach(Array(units.enumerated()), id: \.element.id) { index, unit in
                        if index > 0 { ModemDeckRowDivider() }
                        ModemDeckSettingsStatusRow(
                            icon: "paperplane.fill",
                            title: unit.displayName,
                            detail: unitDetail(unit),
                            active: unit.effectiveEnabled
                        )
                    }
                }
            }
        }
        .task { await load() }
    }

    private func unitDetail(_ unit: ModemDeckTelegramUnitSummary) -> String {
        var parts: [String] = []
        let username = unit.botUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if !username.isEmpty { parts.append(username.hasPrefix("@") ? username : "@\(username)") }
        if let assigned = unit.assignedUsername, !assigned.isEmpty { parts.append(assigned) }
        if unit.allAssignedLines {
            parts.append(controller.text("全部获授权线路", "All assigned lines"))
        } else if !unit.lineScopes.isEmpty {
            let names = unit.lineScopes.map { id in
                controller.bootstrap?.catalogLine(id: id)?.displayName ?? id
            }
            parts.append(names.joined(separator: ", "))
        }
        var events: [String] = []
        if unit.incomingSms { events.append(controller.text("短信", "SMS")) }
        if unit.missedCalls { events.append(controller.text("未接来电", "Missed calls")) }
        if !events.isEmpty { parts.append(events.joined(separator: ", ")) }
        if !unit.tokenConfigured { parts.append(controller.text("未配置密钥", "Token missing")) }
        if !unit.lastErrorClass.isEmpty { parts.append(unit.lastErrorClass) }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        loading = true
        do {
            units = try await controller.api.telegramUnits()
            errorMessage = ""
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
        }
        loading = false
    }
}

private struct ModemDeckAccessSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController

    private var serverURL: String {
        if let credential = try? controller.credentialStore.load() {
            return credential.serverURL
        }
        return controller.serverDisplayName
    }

    private var secureTransport: Bool {
        URL(string: serverURL)?.scheme?.lowercased() == "https"
    }

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: controller.text("访问", "Access"),
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            ModemDeckSettingsModule(title: controller.text("当前连接", "Current Connection")) {
                ModemDeckValueRow(
                    title: controller.text("API 地址", "API Address"),
                    value: serverURL,
                    icon: "network"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("传输安全", "Transport Security"),
                    value: secureTransport ? "HTTPS" : "HTTP",
                    icon: secureTransport ? "lock.fill" : "lock.open",
                    valueColor: secureTransport ? .mdAccent : .mdDanger
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("验证方式", "Authentication"),
                    value: controller.text("配对设备凭据", "Paired device credential"),
                    icon: "key.fill"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("凭据存储", "Credential Storage"),
                    value: "iOS Keychain",
                    icon: "lock.shield.fill",
                    valueColor: .mdAccent
                )
            }

            ModemDeckSettingsModule(
                title: controller.text("Apple 服务", "Apple Services"),
                footer: controller.text(
                    "APNs 用于短信通知；PushKit 与 CallKit 用于系统来电界面。",
                    "APNs delivers SMS alerts; PushKit and CallKit present incoming calls."
                )
            ) {
                ModemDeckValueRow(
                    title: "APNs",
                    value: ModemDeckDeviceInfo.apnsEnvironment,
                    icon: "bell.and.waves.left.and.right"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: "PushKit",
                    value: controller.text("已接入", "Enabled"),
                    icon: "phone.arrow.down.left",
                    valueColor: .mdAccent
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: "CallKit",
                    value: controller.text("已接入", "Enabled"),
                    icon: "phone.connection",
                    valueColor: .mdAccent
                )
            }
        }
    }
}

private struct ModemDeckDeviceDiagnosticsSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @AppStorage(ModemDeckDiagnostics.uploadPreference) private var enabled = false
    @State private var status = ModemDeckDiagnostics.shared.status()

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: controller.text("手机诊断", "Device Diagnostics"),
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            ModemDeckSettingsModule(title: controller.text("诊断回传", "Diagnostic Uploads"), footer: controller.text(
                "默认关闭。开启后，后续的网络请求、连接恢复、推送、CallKit、音频及其他 App 诊断会回传到已配对的服务器。关闭会停止上传并清空待传队列。",
                "Off by default. When enabled, subsequent network, recovery, push, CallKit, audio, and other app diagnostics are sent to your paired server. Turning this off stops uploads and clears the queue."
            )) {
                Toggle(controller.text("回传所有 App 诊断", "Upload All App Diagnostics"), isOn: Binding(
                    get: { enabled },
                    set: { value in
                        ModemDeckDiagnostics.shared.setUploadEnabled(value)
                        enabled = value
                        status = ModemDeckDiagnostics.shared.status()
                    }
                ))
                .accessibilityIdentifier("diagnostics-upload-toggle")
                .font(.subheadline)
                .foregroundColor(.mdText)
                .tint(.mdAccent)
                .padding(.horizontal, 14)
                .frame(minHeight: ModemDeckLayout.compactRowHeight)
                ModemDeckRowDivider()
                ModemDeckValueRow(title: controller.text("待上传", "Queued"),
                    value: String(status.pending), icon: "arrow.up.circle")
                ModemDeckRowDivider()
                ModemDeckValueRow(title: controller.text("最近上传", "Last Upload"),
                    value: status.lastUpload.map { $0.formatted(date: .abbreviated, time: .standard) }
                        ?? controller.text("暂无", "None"), icon: "clock")
                if status.dropped > 0 {
                    ModemDeckRowDivider()
                    ModemDeckValueRow(title: controller.text("队列已满时丢弃", "Dropped When Queue Was Full"),
                        value: String(status.dropped), icon: "exclamationmark.circle")
                }
            }
            ModemDeckSettingsModule(title: controller.text("诊断内容", "What's Included"), footer: controller.text(
                "仅包含 App 版本、系统版本、网络类型、错误码、连接阶段和耗时等诊断信息，不包含令牌、电话号码、消息正文或音频。断网时暂存，恢复后补传；设备最多保留 512 条待传诊断。关闭前已上传的数据仍保留在服务器日志中。",
                "Includes app and OS versions, network type, error codes, connection stages, and timing. Excludes tokens, phone numbers, message bodies, and audio. Up to 512 events wait on this device while offline and upload after recovery. Previously uploaded events remain in server logs."
            )) { EmptyView() }
        }
        .task {
            while !Task.isCancelled {
                status = ModemDeckDiagnostics.shared.status()
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            }
        }
    }
}

private struct ModemDeckDiagnosticsSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @State private var snapshot: ModemDeckDiagnosticSnapshot?
    @State private var loading = true
    @State private var errorMessage = ""

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: controller.text("诊断", "Diagnostics"),
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            if let snapshot {
                ModemDeckSettingsModule(title: controller.text("运行状态", "Runtime Status")) {
                    ModemDeckSettingsStatusRow(
                        icon: "externaldrive.fill",
                        title: controller.text("数据库", "Database"),
                        detail: snapshot.database.error ?? controller.text("可用", "Available"),
                        active: snapshot.database.available
                    )
                    ModemDeckRowDivider()
                    ModemDeckSettingsStatusRow(
                        icon: "antenna.radiowaves.left.and.right",
                        title: controller.text("硬件服务", "Hardware Service"),
                        detail: agentDetail(snapshot.hostAgent),
                        active: snapshot.hostAgent.connected
                    )
                    ModemDeckRowDivider()
                    ModemDeckSettingsStatusRow(
                        icon: "phone.connection",
                        title: controller.text("通话运行时", "Call Runtime"),
                        detail: snapshot.calls.error ?? controller.text("可用", "Available"),
                        active: snapshot.calls.available
                    )
                    ModemDeckRowDivider()
                    ModemDeckValueRow(
                        title: controller.text("采样时间", "Observed"),
                        value: controller.dateText(snapshot.observedAt),
                        icon: "clock"
                    )
                }

                ModemDeckSettingsModule(title: controller.text("线路", "Lines")) {
                    if snapshot.lines.isEmpty {
                        ModemDeckSettingsLoadState(
                            loading: false,
                            error: "",
                            emptyText: controller.text("没有线路状态。", "No line status.")
                        )
                    } else {
                        ForEach(Array(snapshot.lines.enumerated()), id: \.element.id) { index, line in
                            if index > 0 { ModemDeckRowDivider() }
                            ModemDeckSettingsStatusRow(
                                icon: "simcard",
                                title: line.displayName,
                                detail: [line.networkName, line.registrationState]
                                    .filter { !$0.isEmpty }
                                    .joined(separator: " · "),
                                active: line.registered
                            )
                        }
                    }
                }

                if !snapshot.activeCalls.isEmpty {
                    ModemDeckSettingsModule(title: controller.text("活动通话", "Active Calls")) {
                        ForEach(Array(snapshot.activeCalls.enumerated()), id: \.element.id) { index, call in
                            if index > 0 { ModemDeckRowDivider() }
                            ModemDeckSettingsStatusRow(
                                icon: "phone.fill",
                                title: call.id,
                                detail: [call.direction, call.phase, call.bearer]
                                    .filter { !$0.isEmpty }
                                    .joined(separator: " · "),
                                active: call.mediaAvailable
                            )
                        }
                    }
                }
            } else {
                ModemDeckSettingsModule(title: controller.text("运行状态", "Runtime Status")) {
                    ModemDeckSettingsLoadState(
                        loading: loading,
                        error: errorMessage,
                        emptyText: controller.text("没有诊断信息。", "No diagnostics available.")
                    )
                }
            }
        }
        .task { await load() }
    }

    private func agentDetail(_ agent: ModemDeckDiagnosticAgent) -> String {
        var parts = [agent.provider, agent.agentVersion, agent.runtimeVersion]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let error = agent.lastError, !error.isEmpty { parts.append(error) }
        return parts.isEmpty
            ? controller.text("没有运行时信息", "No runtime information")
            : parts.joined(separator: " · ")
    }

    private func load() async {
        loading = true
        do {
            snapshot = try await controller.api.diagnostics()
            errorMessage = ""
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
        }
        loading = false
    }
}

private struct ModemDeckContactImportSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @StateObject private var importer = ModemDeckContactImporter()
    @State private var showingImportConfirmation = false

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: controller.text("联系人", "Contacts"),
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            ModemDeckSettingsModule(
                title: controller.text("通讯录导入", "Contact Import"),
                footer: controller.text(
                    "读取前会请求系统权限，确认数量后才会上传到当前 ModemDeck 账户。重复号码会跳过。",
                    "System permission is requested first. Contacts upload only after count confirmation; duplicate numbers are skipped."
                )
            ) {
                ModemDeckSettingsActionRow(
                    title: importer.importing
                        ? controller.text("正在导入…", "Importing…")
                        : controller.text("从本机通讯录导入", "Import Device Contacts"),
                    icon: "person.crop.circle.badge.plus",
                    busy: importer.importing
                ) {
                    Task { await importer.prepare() }
                }
            }

            if !importer.resultMessage.isEmpty {
                Text(importer.resultMessage)
                    .font(.footnote)
                    .foregroundColor(.mdAccent)
                    .padding(.horizontal, 18)
            }
            if !importer.errorMessage.isEmpty {
                Text(importer.errorMessage)
                    .font(.footnote)
                    .foregroundColor(.mdDanger)
                    .padding(.horizontal, 18)
            }
        }
        .onChange(of: importer.pendingCount) { count in
            showingImportConfirmation = count > 0
        }
        .alert(
            controller.text("导入通讯录", "Import Contacts"),
            isPresented: $showingImportConfirmation
        ) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {
                importer.cancelPreparedImport()
            }
            Button(controller.text("导入", "Import")) {
                Task { await importer.importPrepared(using: controller.api) }
            }
        } message: {
            Text(controller.text(
                "将尝试导入 \(importer.pendingCount) 位含电话号码的联系人。",
                "Import \(importer.pendingCount) \(importer.pendingCount == 1 ? "contact" : "contacts") with phone numbers."
            ))
        }
    }
}

private struct ModemDeckConnectionSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @State private var showingDisconnectConfirmation = false
    @State private var showingLocalRemovalConfirmation = false
    @State private var disconnecting = false
    @State private var disconnectError = ""

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: controller.text("配对", "Pairing"),
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            ModemDeckSettingsModule(title: controller.text("当前连接", "Current Connection")) {
                ModemDeckValueRow(
                    title: controller.text("服务器", "Server"),
                    value: controller.serverDisplayName,
                    icon: "server.rack"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("账户", "Account"),
                    value: controller.session?.username ?? "—",
                    icon: "person.crop.circle"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("角色", "Role"),
                    value: controller.session?.role ?? "—",
                    icon: "person.badge.key"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("用户 ID", "User ID"),
                    value: controller.session?.userId ?? "—",
                    icon: "number"
                )
            }

            ModemDeckSettingsModule(
                title: controller.text("设备配对", "Device Pairing"),
                footer: controller.text(
                    "撤销后会清除本机凭证，需要重新扫描二维码才能连接。",
                    "Disconnecting removes the local credential. Scan a new QR code to reconnect."
                )
            ) {
                ModemDeckSettingsActionRow(
                    title: controller.text("撤销本机配对", "Disconnect This Device"),
                    icon: "trash",
                    destructive: true,
                    busy: disconnecting
                ) {
                    showingDisconnectConfirmation = true
                }
            }

            if !disconnectError.isEmpty {
                Text(disconnectError)
                    .font(.footnote)
                    .foregroundColor(.mdDanger)
                    .padding(.horizontal, 18)
                // The server could not confirm; let the user leave a server they can no longer reach.
                ModemDeckSettingsModule(title: controller.text("无法连接服务器？", "Can't Reach the Server?")) {
                    ModemDeckSettingsActionRow(
                        title: controller.text("仅从本机移除配对", "Remove from This iPhone Only"),
                        icon: "iphone.slash",
                        destructive: true,
                        busy: disconnecting
                    ) {
                        showingLocalRemovalConfirmation = true
                    }
                }
            }
        }
        .alert(
            controller.text("仅从本机移除配对？", "Remove Pairing from This iPhone Only?"),
            isPresented: $showingLocalRemovalConfirmation
        ) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("仅从本机移除", "Remove Locally"), role: .destructive) {
                disconnecting = true
                Task {
                    await controller.removeLocalPairing()
                    disconnecting = false
                }
            }
        } message: {
            Text(controller.text(
                "本机会清除凭证并回到配对页。服务器上的此设备凭证仍然有效，请在网页“设置 → 配对”中撤销。",
                "This iPhone forgets the credential and returns to pairing. The server still trusts this device until you revoke it in Web Settings → Pairing."
            ))
        }
        .alert(
            controller.text("撤销本机配对？", "Disconnect This Device?"),
            isPresented: $showingDisconnectConfirmation
        ) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("撤销配对", "Disconnect"), role: .destructive) {
                disconnecting = true
                disconnectError = ""
                Task {
                    await controller.disconnect()
                    if controller.phase == .paired || controller.phase == .unavailable {
                        disconnectError = controller.errorMessage
                    }
                    disconnecting = false
                }
            }
        } message: {
            Text(controller.text(
                "服务器确认撤销后，本机才会清除凭证；失败时会保持配对并允许重试。",
                "This device clears its credential only after the server confirms revocation; failures stay paired so you can retry."
            ))
        }
    }
}

private struct ModemDeckAboutSettingsView: View {
    @ObservedObject var controller: ModemDeckSessionController

    var body: some View {
        ModemDeckSettingsDetailScaffold(
            title: controller.text("关于与更新", "About & Updates"),
            backTitle: controller.text("返回设置", "Back to Settings")
        ) {
            ModemDeckServerUpdateModule(controller: controller)

            ModemDeckSettingsModule(title: controller.text("应用", "Application")) {
                ModemDeckValueRow(
                    title: controller.text("App 版本", "App Version"),
                    value: ModemDeckDeviceInfo.appVersion,
                    icon: "app.badge"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: "Bundle ID",
                    value: Bundle.main.bundleIdentifier ?? "—",
                    icon: "shippingbox"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: "APNs",
                    value: ModemDeckDeviceInfo.apnsEnvironment,
                    icon: "bell.and.waves.left.and.right"
                )
            }

            ModemDeckSettingsModule(title: controller.text("此设备", "This Device")) {
                ModemDeckValueRow(
                    title: controller.text("名称", "Name"),
                    value: UIDevice.current.name,
                    icon: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("设备类型", "Device Type"),
                    value: UIDevice.current.localizedModel,
                    icon: "rectangle.on.rectangle"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("硬件型号", "Hardware Model"),
                    value: ModemDeckDeviceInfo.hardwareIdentifier,
                    icon: "cpu"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("系统", "System"),
                    value: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
                    icon: "gear"
                )
            }

            ModemDeckSettingsModule(title: controller.text("服务", "Service")) {
                ModemDeckValueRow(
                    title: controller.text("API 服务器", "API Server"),
                    value: controller.serverDisplayName,
                    icon: "network"
                )
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("硬件服务", "Hardware Service"),
                    value: controller.bootstrap?.capabilities.agentConnected == true
                        ? controller.text("在线", "Online")
                        : controller.text("离线", "Offline"),
                    icon: "antenna.radiowaves.left.and.right",
                    valueColor: controller.bootstrap?.capabilities.agentConnected == true ? .mdAccent : .mdDanger
                )
            }
        }
    }
}

/// Checks GitHub for a newer server release and updates the server's containers, as the
/// Web About page does. Only administrators reach it; the server enforces that as well.
private struct ModemDeckServerUpdateModule: View {
    @ObservedObject var controller: ModemDeckSessionController
    @State private var check: ModemDeckUpdateCheck?
    @State private var operation: ModemDeckUpdateOperation?
    @State private var checking = false
    @State private var starting = false
    /// The API restarts during an update; status reads fail until it is back.
    @State private var reconnecting = false
    @State private var completedVersion = ""
    @State private var errorMessage = ""
    @State private var showingConfirmation = false

    /// Polling stops after this long without a finished operation.
    private static let followLimit: TimeInterval = 15 * 60
    private static let componentProgress: [String: Double] = [
        "pending": 0, "pulling": 0.2, "staged": 0.45, "restarting": 0.72,
        "rolling_back": 0.78, "rolled_back": 1, "ready": 1, "failed": 1
    ]

    private var running: Bool { starting || operation?.state == "running" }
    private var followedOperationID: String? { operation?.state == "running" ? operation?.id : nil }
    private var changedComponents: [ModemDeckUpdateComponent] {
        check?.components?.filter(\.changed) ?? []
    }

    /// A release can reuse a component unchanged; naming it shows it was
    /// considered and stays as it is, rather than silently left out.
    private var unchangedComponents: [ModemDeckUpdateComponent] {
        guard !changedComponents.isEmpty else { return [] }
        return check?.components?.filter { !$0.changed } ?? []
    }

    var body: some View {
        ModemDeckSettingsModule(title: controller.text("服务器更新", "Server Update"), footer: footer) {
            if check == nil && checking {
                ModemDeckSettingsLoadState(loading: true, error: "", emptyText: "")
            } else {
                ModemDeckSettingsStatusRow(
                    icon: statusIcon,
                    title: statusTitle,
                    detail: statusDetail,
                    active: check?.status != "unavailable" || running
                )
                .accessibilityIdentifier("server-update-status")
                ModemDeckRowDivider()
                ModemDeckValueRow(
                    title: controller.text("当前版本", "Current Version"),
                    value: check?.currentVersion ?? "—",
                    icon: "server.rack"
                )
                if running {
                    progressRows
                } else if check?.status == "update_available" {
                    availableRows
                }
                if !errorMessage.isEmpty {
                    ModemDeckRowDivider()
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundColor(.mdDanger)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("server-update-error")
                }
                if !running {
                    ModemDeckRowDivider()
                    ModemDeckSettingsActionRow(
                        title: controller.text("重新检查", "Check Again"),
                        icon: "arrow.clockwise",
                        busy: checking
                    ) {
                        Task { await load(refresh: true) }
                    }
                    .accessibilityIdentifier("server-update-check")
                }
            }
        }
        .task { await load(refresh: false) }
        .task(id: followedOperationID) { await follow() }
        .alert(confirmationTitle, isPresented: $showingConfirmation) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("开始更新", "Update")) {
                Task { await apply() }
            }
        } message: {
            Text(confirmationMessage)
        }
    }

    @ViewBuilder
    private var availableRows: some View {
        if let latest = check?.latestVersion {
            ModemDeckRowDivider()
            ModemDeckValueRow(
                title: controller.text("最新版本", "Latest Version"),
                value: latest,
                icon: "sparkles",
                valueColor: .mdAccent
            )
        }
        ForEach(changedComponents) { component in
            ModemDeckRowDivider()
            ModemDeckValueRow(
                title: componentName(component.name),
                value: [component.currentVersion, component.targetVersion]
                    .compactMap { $0 }
                    .joined(separator: " → "),
                icon: "shippingbox"
            )
        }
        ForEach(unchangedComponents) { component in
            ModemDeckRowDivider()
            ModemDeckValueRow(
                title: componentName(component.name),
                value: controller.text("无需更新", "Already Current"),
                icon: "checkmark.circle"
            )
        }
        if let notes = releaseSummary {
            ModemDeckRowDivider()
            Text(notes)
                .font(.footnote)
                .foregroundColor(.mdMuted)
                .lineLimit(8)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        if let link = check?.releaseUrl.flatMap(URL.init(string:)) {
            ModemDeckRowDivider()
            Link(destination: link) {
                HStack(spacing: 11) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: ModemDeckLayout.iconColumnWidth)
                    Text(controller.text("查看 Release", "View Release"))
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 12, weight: .semibold))
                        .opacity(0.45)
                }
                .foregroundColor(.mdAccent)
                .padding(.horizontal, 14)
                .frame(minHeight: ModemDeckLayout.compactRowHeight)
            }
        }
        if check?.applyAvailable == true, let latest = check?.latestVersion {
            ModemDeckRowDivider()
            ModemDeckSettingsActionRow(
                title: controller.text("更新到 \(latest)", "Update to \(latest)"),
                icon: "arrow.down.circle"
            ) {
                showingConfirmation = true
            }
            .accessibilityIdentifier("server-update-apply")
        }
    }

    @ViewBuilder
    private var progressRows: some View {
        ModemDeckRowDivider()
        VStack(alignment: .leading, spacing: 8) {
            ProgressView(value: progress)
                .tint(.mdAccent)
                .accessibilityLabel(controller.text("更新进度", "Update progress"))
            Text(reconnecting
                 ? controller.text("服务正在重启，正在重新连接…", "The server is restarting. Reconnecting…")
                 : controller.text("更新期间服务会短暂中断，可以离开此页面。", "The server may disconnect briefly. You can leave this page."))
                .font(.footnote)
                .foregroundColor(.mdMuted)
        }
        .padding(14)
        ForEach(operation?.components ?? []) { component in
            ModemDeckRowDivider()
            ModemDeckValueRow(
                title: componentName(component.name),
                value: componentState(component.state),
                icon: "shippingbox",
                valueColor: component.state == "failed" ? .mdDanger
                    : component.state == "ready" ? .mdAccent : .mdMuted
            )
        }
    }

    private var progress: Double {
        let components = operation?.components ?? []
        guard !components.isEmpty else { return 0 }
        let total = components.reduce(0) { $0 + (Self.componentProgress[$1.state] ?? 0) }
        return total / Double(components.count)
    }

    private var statusIcon: String {
        if running { return "arrow.triangle.2.circlepath" }
        switch check?.status {
        case "up_to_date": return "checkmark.seal.fill"
        case "update_available": return "arrow.down.circle.fill"
        case "development": return "hammer.fill"
        default: return "exclamationmark.triangle.fill"
        }
    }

    private var statusTitle: String {
        if running { return controller.text("正在更新…", "Updating…") }
        if !completedVersion.isEmpty { return controller.text("更新完成", "Update Complete") }
        switch check?.status {
        case "up_to_date": return controller.text("已是最新版本", "Up to Date")
        case "update_available": return controller.text("有新版本可用", "Update Available")
        case "development": return controller.text("开发构建", "Development Build")
        default: return controller.text("检查更新失败", "Couldn’t Check for Updates")
        }
    }

    private var statusDetail: String {
        if running {
            let target = operation?.targetVersion ?? check?.latestVersion ?? ""
            return controller.text("正在更新到 \(target)", "Updating to \(target)")
        }
        if !completedVersion.isEmpty {
            return controller.text("服务器已更新到 \(completedVersion)。", "The server now runs \(completedVersion).")
        }
        let current = check?.currentVersion ?? "—"
        let latest = check?.latestVersion ?? "—"
        switch check?.status {
        case "up_to_date":
            return controller.text("当前版本 \(current) 与最新正式版本一致。", "\(current) is the latest release.")
        case "update_available":
            return controller.text("GitHub 已发布 \(latest)，当前为 \(current)。", "\(latest) is available. This server runs \(current).")
        case "development":
            return controller.text("当前构建 \(current) 不低于最新正式版本 \(latest)。", "Build \(current) is not older than the latest release, \(latest).")
        default:
            return controller.text("无法获取最新 Release，请稍后再试。", "The latest release couldn’t be read. Try again later.")
        }
    }

    private var footer: String {
        guard !running, check?.status == "update_available", check?.applyAvailable == false else { return "" }
        return controller.text(
            "此部署不支持自动更新，请在服务器上手动升级。",
            "This deployment can’t update itself. Upgrade it on the server."
        )
    }

    private var confirmationTitle: String {
        check?.hardwareConfirmationRequired == true
            ? controller.text("确认更新（含 Hardware）", "Update Including Hardware?")
            : controller.text("更新服务器？", "Update the Server?")
    }

    private var confirmationMessage: String {
        let target = check?.latestVersion ?? ""
        var message = controller.text(
            "服务器将更新到 \(target)。更新期间服务会短暂中断，进行中的通话可能断开。",
            "The server updates to \(target). It disconnects briefly, and calls in progress may drop."
        )
        if check?.hardwareConfirmationRequired == true {
            message += "\n\n" + controller.text(
                "更新 Hardware 会重启 ModemManager 和设备 Agent，可能造成蜂窝硬件下线，极少数情况下需要人工重新插拔设备。",
                "Updating Hardware restarts ModemManager and the device agent. Cellular hardware may go offline, and in rare cases needs to be replugged."
            )
        }
        return message
    }

    /// The opening lines of the release notes, without Markdown markers.
    private var releaseSummary: String? {
        guard let notes = check?.releaseNotes else { return nil }
        let lines = notes.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { line in
                var text = Substring(line)
                while let first = text.first, "#*->".contains(first) { text = text.dropFirst() }
                return text.trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.prefix(8).joined(separator: "\n")
    }

    private func componentName(_ name: String) -> String {
        switch name {
        case "api": return "API"
        case "web": return "Web"
        case "hardware": return "Hardware"
        case "updater": return "Updater"
        case "cloudflared": return "Cloudflared"
        default: return name
        }
    }

    private func componentState(_ state: String) -> String {
        switch state {
        case "pending": return controller.text("等待", "Waiting")
        case "pulling": return controller.text("拉取中", "Downloading")
        case "staged": return controller.text("已拉取", "Downloaded")
        case "restarting": return controller.text("重启中", "Restarting")
        case "rolling_back": return controller.text("回滚中", "Rolling Back")
        case "rolled_back": return controller.text("已回滚", "Rolled Back")
        case "ready": return controller.text("已上线", "Ready")
        case "failed": return controller.text("失败", "Failed")
        default: return state
        }
    }

    private func load(refresh: Bool) async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        do {
            let result = try await controller.api.checkForUpdates(refresh: refresh)
            check = result
            if result.operation?.state == "running" { operation = result.operation }
            errorMessage = ""
        } catch is CancellationError {
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = controller.text("无法检查服务器更新。", "Couldn’t check for server updates.")
        }
    }

    private func apply() async {
        guard let check, let version = check.latestVersion, !running else { return }
        starting = true
        errorMessage = ""
        completedVersion = ""
        defer { starting = false }
        do {
            operation = try await controller.api.applySoftwareUpdate(
                version: version,
                confirmHardware: check.hardwareConfirmationRequired
            )
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = applyErrorText(error)
        }
    }

    private func applyErrorText(_ error: Error) -> String {
        if case ModemDeckAPIError.server(_, let code, _) = error {
            switch code {
            case "update_in_progress":
                return controller.text("已有更新正在进行。", "An update is already running.")
            case "updater_unavailable":
                return controller.text("此服务器暂时无法自动更新。", "This server can’t update itself right now.")
            case "admin_required":
                return controller.text("只有管理员可以更新服务器。", "Only administrators can update the server.")
            case "hardware_confirmation_required":
                return controller.text("此更新包含 Hardware，请重新检查后再确认。", "This update includes Hardware. Check again, then confirm.")
            default:
                break
            }
        }
        return controller.text("无法启动服务器更新。", "Couldn’t start the server update.")
    }

    /// Reads the operation every two seconds until it finishes. The API itself restarts during
    /// the update, so failed reads mean "reconnecting" rather than failure.
    private func follow() async {
        guard let id = followedOperationID else { return }
        let deadline = Date().addingTimeInterval(Self.followLimit)
        while !Task.isCancelled, Date() < deadline {
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch { return }
            do {
                let latest = try await controller.api.softwareUpdateStatus()
                guard latest.id == id else { return }
                reconnecting = false
                operation = latest
                if latest.state == "succeeded" {
                    completedVersion = latest.targetVersion
                    // A finished operation ends this task, so the follow-up reads run on their own.
                    Task {
                        await load(refresh: false)
                        await controller.refresh()
                    }
                    return
                }
                if latest.state == "failed" {
                    errorMessage = controller.text(
                        "服务器更新失败，已停止自动操作。",
                        "The server update failed and stopped. Check the server."
                    )
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                reconnecting = true
            }
        }
        if !Task.isCancelled, operation?.state == "running" {
            errorMessage = controller.text(
                "长时间未收到更新结果，请稍后重新检查。",
                "No result after a long wait. Check again later."
            )
        }
    }
}

enum ModemDeckDeviceInfo {
    static var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(version) (\(build))"
    }

    static var apnsEnvironment: String {
        Bundle.main.object(forInfoDictionaryKey: "ModemDeckAPNSEnvironment") as? String ?? "—"
    }

    static var hardwareIdentifier: String {
        var info = utsname()
        uname(&info)
        let mirror = Mirror(reflecting: info.machine)
        let bytes = mirror.children.compactMap { child -> UInt8? in
            guard let value = child.value as? Int8, value != 0 else { return nil }
            return UInt8(bitPattern: value)
        }
        return String(bytes: bytes, encoding: .utf8) ?? UIDevice.current.localizedModel
    }
}

extension ModemDeckSessionController {
    /// The text for a permission state ("authorized", "provisional", "denied", "not_determined").
    /// Screens word an unset or unrecognised state differently, so they pass those words:
    /// `notDetermined` for "not_determined" (nil words it like any other state) and `other` for
    /// anything else, including "provisional" when `recognizesProvisional` is false.
    func permissionText(
        _ status: String,
        recognizesProvisional: Bool = true,
        notDetermined: String?,
        other: String
    ) -> String {
        switch status {
        case "authorized": return text("已允许", "Allowed")
        case "provisional" where recognizesProvisional: return text("临时允许", "Provisional")
        case "denied": return text("已关闭", "Off")
        case "not_determined": return notDetermined ?? other
        default: return other
        }
    }
}
