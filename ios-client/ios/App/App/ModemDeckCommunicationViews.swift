import Combine
import SwiftUI
import UIKit

struct ModemDeckContactsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @StateObject private var store: ModemDeckContactsStore
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace
    @Environment(\.modemDeckNavigation) private var navigation
    @Environment(\.modemDeckSelection) private var selectedRoute
    @State private var query = ""
    @State private var selecting = false
    @State private var selectedIDs = Set<String>()
    @State private var batchBusy = false
    @State private var confirmBatchDelete = false

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        _store = StateObject(wrappedValue: controller.contactsStore)
    }

    private var filteredContacts: [ModemDeckContact] { store.contacts.modemDeckFound(by: query) }

    private var selectedContact: ModemDeckContact? {
        store.contacts.first { .contact($0.id) == selectedRoute }
    }

    private var selectedContacts: [ModemDeckContact] {
        filteredContacts.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        Group {
            if usesSplitWorkspace {
                ModemDeckSplitColumns(controller: controller) {
                    contactList
                } detail: {
                    contactDetail
                }
            } else {
                contactList
            }
        }
        .background(Color.mdBackground)
        .task { await store.load() }
        .onChange(of: filteredContacts.map(\.id)) { _, visibleIDs in
            guard selecting else { return }
            selectedIDs.formIntersection(Set(visibleIDs))
        }
        .alert(
            controller.text("删除所选联系人？", "Delete Selected Contacts?"),
            isPresented: $confirmBatchDelete
        ) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("删除", "Delete"), role: .destructive) {
                deleteSelectedContacts()
            }
        } message: {
            Text(controller.text(
                "将删除 \(selectedContacts.count) 个联系人。此操作无法撤销。",
                "This permanently deletes \(selectedContacts.count) \(selectedContacts.count == 1 ? "contact" : "contacts")."
            ))
        }
    }

    private var contactList: some View {
        VStack(spacing: 0) {
            ModemDeckCollectionHeader(
                controller: controller, title: controller.text("联系人", "Contacts"), query: $query, selecting: selecting,
                primary: .init(icon: "person.badge.plus", title: controller.text("新建联系人", "New Contact"),
                               disabled: !controller.isOnline) { navigation?.form = .contact(nil) }
            ) {}

            Group {
                if store.loading && store.contacts.isEmpty {
                    ProgressView(controller.text("正在载入联系人…", "Loading contacts…"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !store.errorMessage.isEmpty && store.contacts.isEmpty {
                    ModemDeckLoadErrorState(
                        controller: controller,
                        detail: store.errorMessage
                    ) {
                        Task { await store.load() }
                    }
                } else if filteredContacts.isEmpty {
                    ScrollView {
                        ModemDeckStateView(
                            icon: query.isEmpty ? "person.crop.circle.badge.plus" : "magnifyingglass",
                            title: query.isEmpty
                                ? controller.text("还没有联系人", "No Contacts Yet")
                                : controller.text("没有匹配结果", "No Matches"),
                            detail: query.isEmpty
                                ? controller.text(
                                    "可在设置中从本机通讯录导入。",
                                    "Import contacts from this device in Settings."
                                )
                                : controller.text("请尝试其他姓名或号码。", "Try another name or number.")
                        )
                    }
                    .refreshable { await store.load() }
                } else {
                    List {
                        ForEach(filteredContacts) { contact in
                            contactListRow(contact)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.mdBackground)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .environment(\.defaultMinListRowHeight, 0)
                    .background(Color.mdBackground)
                    .refreshable { await store.load() }
                }
            }
            .background(Color.mdBackground)
        }
        .background(Color.mdBackground)
        .overlay(alignment: .top) {
            if selecting { contactBatchBar() }
        }
        .modemDeckPageNotices(controller, error: store.contacts.isEmpty ? "" : store.errorMessage)
    }

    private func contactListRow(_ contact: ModemDeckContact) -> some View {
        ModemDeckListRow(
            controller: controller, selecting: selecting,
            selected: selecting ? selectedIDs.contains(contact.id) : selectedRoute == .contact(contact.id),
            enabled: !batchBusy, favorite: contact.favorite,
            accessibilityID: "contact-\(contact.id)",
            deleteMessage: controller.text("将永久删除此联系人。", "This permanently deletes this contact."),
            open: {
                if selecting {
                    if !selectedIDs.insert(contact.id).inserted { selectedIDs.remove(contact.id) }
                } else { navigation?.open(.contact(contact.id)) }
            },
            beginSelection: { modemDeckAnimated(ModemDeckMotion.selection) { selecting = true; selectedIDs = [contact.id] } },
            toggleFavorite: {
                let saved = try await controller.api.updateContact(
                    id: contact.id,
                    draft: ModemDeckContactEditor.draft(from: contact, favorite: !contact.favorite)
                )
                store.upsert(saved)
            },
            delete: {
                try await controller.api.deleteContact(contact)
                store.remove(ids: [contact.id])
            }
        ) { actions in
            ModemDeckContactRow(contact: contact, controller: controller, contextActions: actions)
        }
    }

    @ViewBuilder
    private var contactDetail: some View {
        if let contact = selectedContact {
            ModemDeckContactDetailView(
                contact: contact,
                controller: controller,
                showsBackButton: false,
                onChanged: store.upsert,
                onDeleted: { store.remove(ids: [$0]) }
            )
        } else {
            ModemDeckStateView(
                icon: "person.crop.circle",
                title: controller.text("选择联系人", "Select a contact"),
                detail: controller.text("联系人详情会显示在这里。", "Contact details appear here."),
                fillsPane: true
            )
        }
    }

    private func contactBatchBar() -> some View {
        let contacts = selectedContacts
        let allFavorite = !contacts.isEmpty && contacts.allSatisfy(\.favorite)

        return ModemDeckBatchActionBar(
            selectedCount: contacts.count,
            totalCount: filteredContacts.count,
            busy: batchBusy,
            selectedText: controller.text("已选择 %d 项", "%d selected"),
            selectAllText: controller.text("全选", "Select All"),
            clearAllText: controller.text("清除", "Clear"),
            doneText: controller.text("完成", "Done"),
            selectAll: toggleAllContacts,
            done: endContactSelection
        ) {
            // Copy stays in place and only enables for a single item, so the bar never reflows.
            ModemDeckBatchCopyMenu(controller: controller, items: contacts.count == 1 ? contacts.first.map { contact in [
                    .init(label: controller.text("复制联系人", "Copy Contact"), value: contact.displayName),
                    .init(label: controller.text("复制号码", "Copy Number"), value: contact.phones.map(\.displayNumber).joined(separator: "\n"))
            ] } ?? [] : [])
            ModemDeckBatchActionButton(
                title: allFavorite
                    ? controller.text("取消收藏", "Unfavorite")
                    : controller.text("收藏", "Favorite"),
                icon: allFavorite ? "star.slash" : "star",
                disabled: contacts.isEmpty || batchBusy || !controller.isOnline
            ) {
                updateSelectedContactsFavorite(!allFavorite)
            }
            ModemDeckBatchActionButton(
                title: controller.text("删除", "Delete"),
                icon: "trash",
                destructive: true,
                disabled: contacts.isEmpty || batchBusy || !controller.isOnline
            ) {
                confirmBatchDelete = true
            }
        }
    }

    private func updateSelectedContactsFavorite(_ favorite: Bool) {
        let contacts = selectedContacts
        guard controller.isOnline, !contacts.isEmpty, !batchBusy else { return }
        batchBusy = true
        Task {
            do {
                for contact in contacts {
                    guard contact.favorite != favorite else { continue }
                    let saved = try await controller.api.updateContact(
                        id: contact.id,
                        draft: ModemDeckContactEditor.draft(from: contact, favorite: favorite)
                    )
                    store.upsert(saved)
                }
                store.errorMessage = ""
            } catch {
                store.errorMessage = error.localizedDescription
                await store.load()
            }
            batchBusy = false
        }
    }

    private func toggleAllContacts() {
        selectedIDs.modemDeckToggleAll(filteredContacts.map(\.id))
    }

    private func endContactSelection() {
        modemDeckAnimated(ModemDeckMotion.selection) {
            selecting = false
            selectedIDs.removeAll()
        }
    }

    private func deleteSelectedContacts() {
        let contacts = selectedContacts
        let deletedIDs = Set(contacts.map(\.id))
        guard controller.isOnline, !contacts.isEmpty, !batchBusy else { return }
        batchBusy = true
        Task {
            do {
                try await controller.api.deleteContacts(contacts)
                store.remove(ids: deletedIDs)
                endContactSelection()
                store.errorMessage = ""
            } catch {
                store.errorMessage = error.localizedDescription
            }
            batchBusy = false
        }
    }

}

struct ModemDeckContactRow: View {
    let contact: ModemDeckContact
    @ObservedObject var controller: ModemDeckSessionController
    var contextActions: [ModemDeckContextAction] = []

    var body: some View {
        HStack(spacing: ModemDeckLayout.listAvatarTextSpacing) {
            ModemDeckAvatar(
                name: contact.displayName,
                avatarSource: contact.avatar,
                size: ModemDeckLayout.listAvatarSize
            )
            ModemDeckRowText {
                Text(contact.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.mdText)
            } detail: {
                Text(contact.primaryPhone?.displayNumber ?? "")
                    .font(.footnote)
                    .foregroundColor(.mdMuted)
            }
            Spacer()
            if contact.favorite {
                Image(systemName: "star.fill")
                    .font(.subheadline)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundColor(.mdFavorite)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, ModemDeckLayout.listHorizontalPadding)
        .frame(minHeight: ModemDeckLayout.listRowMinHeight)
        .contentShape(Rectangle())
        .modemDeckCopyMenu([
            ModemDeckCopyItem(
                label: controller.text("复制姓名", "Copy Name"),
                value: contact.displayName
            ),
            ModemDeckCopyItem(
                label: controller.text("复制号码", "Copy Number"),
                value: contact.primaryPhone?.displayNumber ?? ""
            )
        ], actions: contextActions)
    }
}

enum ModemDeckAvatarFallback {
    case initials
    case person
    case service
    case unknown
    case call
    case message
    case recording
}

enum ModemDeckLucideAsset {
    static let house = "LucideHouse"
    static let usersRound = "LucideUsersRound"
    static let messageSquareText = "LucideMessageSquareText"
    static let phoneCall = "LucidePhoneCall"
    static let phone = "LucidePhone"
    static let audioLines = "LucideAudioLines"
    static let settings = "LucideSettings"
    static let userRound = "LucideUserRound"
    static let circleHelp = "LucideCircleHelp"
}

struct ModemDeckLucideIcon: View {
    let asset: String
    let size: CGFloat

    var body: some View {
        Image(asset)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

enum ModemDeckCommunicationChannel {
    case call
    case message
    case recording

    var fallback: ModemDeckAvatarFallback {
        switch self {
        case .call: return .call
        case .message: return .message
        case .recording: return .recording
        }
    }

    var iconAsset: String {
        switch self {
        case .call: return ModemDeckLucideAsset.phone
        case .message: return ModemDeckLucideAsset.messageSquareText
        case .recording: return ModemDeckLucideAsset.audioLines
        }
    }

    var paletteSeed: String {
        switch self {
        case .call: return "call"
        case .message: return "message"
        case .recording: return "recording"
        }
    }

    var badgeForeground: Color {
        self == .call ? .mdBlue : .mdAccentStrong
    }

    var badgeBackground: Color {
        self == .call ? .mdBlueSoft : .mdAccentSoft
    }
}

@MainActor
private enum ModemDeckAvatarImageCache {
    static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 128
        cache.totalCostLimit = 16 * 1_024 * 1_024
        return cache
    }()

    static func image(for source: String) -> UIImage? {
        let key = source as NSString
        if let cached = images.object(forKey: key) { return cached }
        guard source.hasPrefix("data:image/"),
              let separator = source.firstIndex(of: ","),
              source[..<separator].contains(";base64"),
              let data = Data(base64Encoded: String(source[source.index(after: separator)...])),
              let image = UIImage(data: data) else {
            return nil
        }
        images.setObject(image, forKey: key, cost: data.count)
        return image
    }
}

struct ModemDeckAvatar: View {
    let name: String
    var avatarSource: String? = nil
    var fallback = ModemDeckAvatarFallback.initials
    var paletteKey: String? = nil
    var size: CGFloat = 44

    private var initials: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(whereSeparator: { $0.isWhitespace })
        if words.count > 1 {
            return "\(words.first?.first.map(String.init) ?? "")\(words.last?.first.map(String.init) ?? "")"
                .uppercased()
        }
        let value = String(trimmed.prefix(2))
        return value.isEmpty ? "#" : value.uppercased()
    }

    private var paletteIndex: Int {
        let source = paletteKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (source.flatMap { $0.isEmpty ? nil : $0 } ?? name).unicodeScalars.reduce(0) {
            ($0 * 31 + Int($1.value)) % 8
        }
    }

    private var background: Color {
        [
            Color.adaptive(0xE6EEFC, 0x263B56),
            Color.adaptive(0xE5F4EC, 0x254436),
            Color.adaptive(0xF8EADF, 0x4D382B),
            Color.adaptive(0xF1E8F7, 0x43314E),
            Color.adaptive(0xE3F2F4, 0x264249),
            Color.adaptive(0xF7E8EB, 0x4B3039),
            Color.adaptive(0xEDF0DF, 0x3B432A),
            Color.adaptive(0xEEE9DF, 0x423C30)
        ][paletteIndex]
    }

    var body: some View {
        ZStack {
            Circle().fill(fallback == .unknown ? Color.mdSurfaceHover : background)
            avatarContent
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(Color.mdAvatarOutline, lineWidth: ModemDeckStroke.regular))
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var avatarContent: some View {
        let source = avatarSource?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let image = ModemDeckAvatarImageCache.image(for: source) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
        } else {
            fallbackContent
        }
    }

    @ViewBuilder
    private var fallbackContent: some View {
        if let iconAsset = fallbackIconAsset {
            ModemDeckLucideIcon(asset: iconAsset, size: fallbackIconSize)
                .foregroundColor(fallback == .unknown ? .mdMuted : .mdText)
        } else {
            Text(initials)
                .font(.system(size: size * 0.30, weight: .bold))
                .foregroundColor(.mdText)
        }
    }

    private var fallbackIconSize: CGFloat {
        if size >= 56 { return 30 }
        if size <= 34 { return 16 }
        return 20
    }

    private var fallbackIconAsset: String? {
        switch fallback {
        case .initials: return nil
        case .person: return ModemDeckLucideAsset.userRound
        case .service, .message: return ModemDeckLucideAsset.messageSquareText
        case .unknown: return ModemDeckLucideAsset.circleHelp
        case .call: return ModemDeckLucideAsset.phone
        case .recording: return ModemDeckLucideAsset.audioLines
        }
    }
}

struct ModemDeckCommunicationAvatar: View {
    let channel: ModemDeckCommunicationChannel
    let name: String
    let address: String
    var avatarSource: String? = nil
    var contactBound = false
    var unread = false
    var muted = false
    var size: CGFloat = 44

    private var fallback: ModemDeckAvatarFallback {
        guard contactBound else { return channel.fallback }
        let nameKey = comparisonKey(name)
        let addressKey = comparisonKey(address)
        return !nameKey.isEmpty && nameKey != addressKey ? .initials : .person
    }

    private var paletteKey: String {
        fallback == .initials ? name.trimmingCharacters(in: .whitespacesAndNewlines) :
            (comparisonKey(address).isEmpty ? channel.paletteSeed : comparisonKey(address))
    }

    private var badgeSize: CGFloat { size >= 56 ? 24 : (size <= 34 ? 18 : 21) }
    private var badgeIconSize: CGFloat { size >= 56 ? 14 : (size <= 34 ? 10 : 12) }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ModemDeckAvatar(
                name: name.isEmpty ? address : name,
                avatarSource: avatarSource,
                fallback: fallback,
                paletteKey: paletteKey,
                size: size
            )
            .saturation(muted ? 0 : 1)
            .opacity(muted ? 0.7 : 1)

            if contactBound {
                ModemDeckLucideIcon(asset: channel.iconAsset, size: badgeIconSize)
                    .foregroundColor(muted ? .mdMuted : channel.badgeForeground)
                    .frame(width: badgeSize, height: badgeSize)
                    .background(muted ? Color.mdSurfaceHover : channel.badgeBackground)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.mdSurface, lineWidth: 2))
                    .shadow(color: Color.black.opacity(0.14), radius: 1.5, y: 1)
                    .offset(x: size >= 56 ? 0 : 4, y: size >= 56 ? 0 : 4)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: size, height: size)
        .overlay(alignment: .topLeading) {
            if unread {
                Circle()
                    .fill(Color.mdAccent)
                    .frame(width: ModemDeckLayout.listUnreadIndicatorSize, height: ModemDeckLayout.listUnreadIndicatorSize)
                    .overlay(Circle().strokeBorder(Color.mdSurface, lineWidth: 2))
                    .overlay(Circle().stroke(Color.mdUnreadDotOutline, lineWidth: ModemDeckStroke.regular))
                    .shadow(color: Color.black.opacity(0.18), radius: 1, y: 1)
                    .offset(x: -2, y: -2)
                    .accessibilityHidden(true)
            }
        }
    }

    private func comparisonKey(_ value: String) -> String {
        ModemDeckPhoneIdentity.avatarKey(value)
    }
}

struct ModemDeckHeaderAction: Identifiable {
    let id: String
    let icon: String
    let title: String
    var color = Color.mdMuted
    var disabled = false
    var busy = false
    /// The page's one primary action stays in the bar; everything else lives in the "…" menu.
    var inline = false
    /// Destructive actions are only ever offered from the menu, in their own section.
    var destructive = false
    let action: () -> Void
}

struct ModemDeckIdentityHeader: View {
    let title: String
    let subtitle: String
    var avatarSource: String? = nil
    var channel: ModemDeckCommunicationChannel? = nil
    var contactBound = false
    var showsBackButton = true
    let backTitle: String
    var moreActionsTitle = "More actions"
    var actions: [ModemDeckHeaderAction] = []
    var copyItems: [ModemDeckCopyItem] = []

    var body: some View {
        // The navigation bar carries the identity in its centre and the actions at its trailing
        // edge, as in Messages and Contacts, whether pushed or in a split detail column.
        Color.clear
            .frame(height: 0)
            .accessibilityHidden(true)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    identity(avatarSize: 32, compact: true)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    ForEach(inlineActions) { item in
                        barButton(item)
                    }
                    if !menuActions.isEmpty || !destructiveActions.isEmpty {
                        moreMenu
                    }
                }
            }
    }

    private func identity(avatarSize: CGFloat, compact: Bool) -> some View {
        HStack(spacing: compact ? 8 : 10) {
            if let channel {
                ModemDeckCommunicationAvatar(
                    channel: channel,
                    name: title,
                    address: subtitle,
                    avatarSource: avatarSource,
                    contactBound: contactBound,
                    size: avatarSize
                )
            } else {
                ModemDeckAvatar(name: title, avatarSource: avatarSource, size: avatarSize)
            }
            VStack(alignment: compact ? .leading : .leading, spacing: compact ? 0 : 2) {
                Text(title)
                    .font(compact ? .subheadline.weight(.semibold) : .headline)
                    .foregroundColor(.mdText)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if showsSubtitle {
                    Text(subtitle)
                        .font((compact ? Font.caption : .subheadline).monospacedDigit())
                        .foregroundColor(.mdMuted)
                        .lineLimit(1)
                }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .contentShape(Rectangle())
        .modemDeckCopyMenu(copyItems)
    }

    private var moreMenu: some View {
        Menu {
            ForEach(menuActions) { item in
                Button(action: item.action) {
                    Label(item.title, systemImage: item.icon)
                }
                .disabled(item.disabled || item.busy)
            }
            if !destructiveActions.isEmpty {
                Section {
                    ForEach(destructiveActions) { item in
                        Button(role: .destructive, action: item.action) {
                            Label(item.title, systemImage: item.icon)
                        }
                        .disabled(item.disabled || item.busy)
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundColor(.mdAccent)
        }
        .accessibilityLabel(moreActionsTitle)
        .accessibilityIdentifier("detail-more-actions")
    }

    private func barButton(_ item: ModemDeckHeaderAction) -> some View {
        Button(action: item.action) {
            if item.busy {
                ProgressView()
            } else {
                Image(systemName: item.icon)
            }
        }
        .disabled(item.disabled || item.busy)
        .accessibilityLabel(item.title)
    }

    private var inlineActions: [ModemDeckHeaderAction] {
        Array(actions.filter { $0.inline && !$0.destructive }.prefix(1))
    }

    private var menuActions: [ModemDeckHeaderAction] {
        let inlineIDs = Set(inlineActions.map(\.id))
        return actions.filter { !$0.destructive && !inlineIDs.contains($0.id) }
    }

    private var destructiveActions: [ModemDeckHeaderAction] {
        actions.filter(\.destructive)
    }

    /// A number shown as both title and subtitle (an unknown caller) is said once.
    private var showsSubtitle: Bool {
        let compact = { (value: String) in value.filter { !" ()-.".contains($0) } }
        return !subtitle.isEmpty && compact(subtitle) != compact(title)
    }
}

struct ModemDeckContactDetailView: View {
    let contact: ModemDeckContact
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var callController: ModemDeckCallController
    var showsBackButton = true
    var onChanged: (ModemDeckContact) -> Void = { _ in }
    var onDeleted: (String) -> Void = { _ in }
    @Environment(\.presentationMode) private var presentationMode
    @Environment(\.modemDeckNavigation) private var navigation
    @State private var displayedContact: ModemDeckContact
    @State private var favoritePending = false
    @State private var deleting = false
    @State private var confirmDelete = false
    @State private var mutationError = ""

    init(
        contact: ModemDeckContact,
        controller: ModemDeckSessionController,
        showsBackButton: Bool = true,
        onChanged: @escaping (ModemDeckContact) -> Void = { _ in },
        onDeleted: @escaping (String) -> Void = { _ in }
    ) {
        self.contact = contact
        self.controller = controller
        _callController = ObservedObject(wrappedValue: controller.callController)
        self.showsBackButton = showsBackButton
        self.onChanged = onChanged
        self.onDeleted = onDeleted
        _displayedContact = State(initialValue: contact)
    }

    var body: some View {
        VStack(spacing: 0) {
            ModemDeckIdentityHeader(
                title: displayedContact.displayName,
                subtitle: displayedContact.primaryPhone?.displayNumber ?? "",
                avatarSource: displayedContact.avatar,
                showsBackButton: showsBackButton,
                backTitle: controller.text("返回联系人", "Back to contacts"),
                moreActionsTitle: controller.text("更多操作", "More actions"),
                actions: contactHeaderActions,
                copyItems: [
                    ModemDeckCopyItem(
                        label: controller.text("复制姓名", "Copy Name"),
                        value: displayedContact.displayName
                    ),
                    ModemDeckCopyItem(
                        label: controller.text("复制号码", "Copy Number"),
                        value: displayedContact.primaryPhone?.displayNumber ?? ""
                    )
                ]
            )

            ScrollView {
                VStack(spacing: 0) {
                    if !mutationError.isEmpty {
                        ModemDeckInlineError(message: mutationError)
                            .padding(ModemDeckSpacing.md)
                        ModemDeckListDivider(leading: 16)
                    }

                    if let notes = displayedContact.notes, !notes.isEmpty {
                        Text(notes)
                            .font(.subheadline)
                            .foregroundColor(.mdMuted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(ModemDeckSpacing.md)
                        ModemDeckListDivider(leading: 16)
                    }

                    ForEach(Array(displayedContact.phones.enumerated()), id: \.offset) { _, phone in
                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(phone.displayNumber)
                                    .font(.body.weight(.semibold))
                                    .foregroundColor(.mdText)
                                Text(controller.phoneLabelText(phone.label))
                                    .font(.caption)
                                    .foregroundColor(.mdMuted)
                            }
                            .contentShape(Rectangle())
                            .modemDeckCopyMenu([
                                ModemDeckCopyItem(
                                    label: controller.text("复制号码", "Copy Number"),
                                    value: phone.displayNumber
                                )
                            ])
                            HStack(spacing: 10) {
                                Button {
                                    startCall(to: phone.destination)
                                } label: {
                                    HStack(spacing: 6) {
                                        if callController.busy {
                                            ProgressView().tint(.mdOnAccent)
                                        }
                                        Label(controller.text("呼叫", "Call"), systemImage: "phone.fill")
                                    }
                                    .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.detailActionHeight)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.mdAccent)
                                .disabled(controller.voiceDialLines.isEmpty || !callController.canStart || !controller.isOnline)

                                NavigationLink(value: ModemDeckRoute.writeTo(
                                    number: phone.destination,
                                    contactID: displayedContact.id,
                                    lineID: displayedContact.preferredLineId
                                )) {
                                    Label(controller.text("短信", "Message"), systemImage: "message.fill")
                                        .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.detailActionHeight)
                                }
                                .buttonStyle(.bordered)
                                .tint(.mdAccent)
                                .disabled(!controller.isOnline)
                            }
                        }
                        .padding(ModemDeckSpacing.md)
                        ModemDeckListDivider(leading: 16)
                    }
                }
                .background(Color.mdSurface)
            }
        }
        .background(Color.mdBackground)
        .modemDeckPageNotices(controller)
        .onChange(of: contact) { displayedContact = $1 }
        .alert(
            controller.text("删除联系人？", "Delete Contact?"),
            isPresented: $confirmDelete
        ) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("删除", "Delete"), role: .destructive) { deleteContact() }
        } message: {
            Text(controller.text(
                "将永久删除 \(displayedContact.displayName)。",
                "This permanently deletes \(displayedContact.displayName)."
            ))
        }
    }

    private var contactHeaderActions: [ModemDeckHeaderAction] {
        [
            ModemDeckHeaderAction(
                id: "edit",
                icon: "pencil",
                title: controller.text("编辑联系人", "Edit Contact"),
                color: .mdAccent,
                disabled: deleting || !controller.isOnline,
                inline: true
            ) { navigation?.form = .contact(displayedContact) },
            ModemDeckHeaderAction(
                id: "favorite",
                icon: displayedContact.favorite ? "star.fill" : "star",
                title: displayedContact.favorite
                    ? controller.text("取消收藏", "Unfavorite")
                    : controller.text("收藏", "Favorite"),
                color: displayedContact.favorite ? .mdFavorite : .mdMuted,
                disabled: favoritePending || deleting || !controller.isOnline
            ) { toggleFavorite() },
            ModemDeckHeaderAction(
                id: "delete",
                icon: "trash",
                title: controller.text("删除联系人", "Delete contact"),
                color: .mdDanger,
                disabled: deleting || !controller.isOnline,
                destructive: true
            ) { confirmDelete = true }
        ]
    }

    private func startCall(to number: String) {
        Task {
            await controller.startCall(
                lineID: displayedContact.preferredLineId, number: number, displayName: displayedContact.displayName
            )
        }
    }

    private func toggleFavorite() {
        guard controller.isOnline, !favoritePending else { return }
        favoritePending = true
        mutationError = ""
        let draft = ModemDeckContactEditor.draft(
            from: displayedContact,
            favorite: !displayedContact.favorite
        )
        Task {
            do {
                let saved = try await controller.api.updateContact(
                    id: displayedContact.id,
                    draft: draft
                )
                displayedContact = saved
                controller.contactsStore.upsert(saved)
                onChanged(saved)
            } catch {
                mutationError = error.localizedDescription
            }
            favoritePending = false
        }
    }

    private func deleteContact() {
        guard controller.isOnline, !deleting else { return }
        deleting = true
        mutationError = ""
        let target = displayedContact
        Task {
            do {
                try await controller.api.deleteContact(target)
                controller.contactsStore.remove(ids: [target.id])
                onDeleted(target.id)
                if showsBackButton { presentationMode.wrappedValue.dismiss() }
            } catch {
                mutationError = error.localizedDescription
            }
            deleting = false
        }
    }
}

private struct ModemDeckContactPhoneEditorDraft: Identifiable, Equatable {
    let id = UUID()
    var serverID: String?
    var label: String
    var number: String
    var region: String
    var primary: Bool
}

/// A contact to be changed, or a new one. `number` is one that it does not have yet.
struct ModemDeckContactEditor: View {
    @ObservedObject var controller: ModemDeckSessionController
    let contact: ModemDeckContact?
    let onSaved: (ModemDeckContact) -> Void
    @Environment(\.presentationMode) private var presentationMode

    @State private var name: String
    @State private var avatar: String
    @State private var favorite: Bool
    @State private var phones: [ModemDeckContactPhoneEditorDraft]
    @State private var preferredLineID: String
    @State private var notes: String
    @State private var saving = false
    @State private var errorMessage = ""
    /// The number the error is about, if it is about one.
    @State private var refusedPhone: UUID?
    @State private var original: ModemDeckContactDraft?
    @ScaledMetric private var regionWidth: CGFloat = 36

    init(
        controller: ModemDeckSessionController,
        contact: ModemDeckContact?,
        number: String = "",
        onSaved: @escaping (ModemDeckContact) -> Void
    ) {
        self.controller = controller
        self.contact = contact
        self.onSaved = onSaved
        _name = State(initialValue: contact?.displayName ?? "")
        _avatar = State(initialValue: contact?.avatar ?? "")
        _favorite = State(initialValue: contact?.favorite ?? false)
        _preferredLineID = State(initialValue: contact?.preferredLineId ?? "")
        _notes = State(initialValue: contact?.notes ?? "")
        var phones = contact?.phones.map {
            ModemDeckContactPhoneEditorDraft(
                serverID: $0.id,
                label: $0.label,
                number: $0.displayNumber,
                region: $0.region ?? "",
                primary: $0.primary
            )
        } ?? []
        if contact == nil || !number.isEmpty {
            phones.append(ModemDeckContactPhoneEditorDraft(
                serverID: nil,
                label: "mobile",
                number: number,
                region: controller.bootstrap?.homeCountry ?? "",
                primary: phones.isEmpty
            ))
        }
        _phones = State(initialValue: phones)
    }

    private var valid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !phones.isEmpty &&
            phones.allSatisfy { !$0.number.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } &&
            phones.filter(\.primary).count == 1
    }

    /// Standard labels are stored as their English keys and shown localized, like Contacts.
    private static let standardLabels = ["mobile", "home", "work", "main", "other"]

    var body: some View {
        NavigationStack {
            ScrollViewReader { form in
                Form {
                    Section {
                        TextField(controller.text("姓名", "Name"), text: $name)
                            .textContentType(.name)
                            .font(.body.weight(.semibold))
                        Toggle(isOn: $favorite) {
                            // iOS 27.3 cuts a Label in a switch to its first stroke at accessibility text sizes.
                            HStack(spacing: ModemDeckSpacing.md) {
                                Image(systemName: favorite ? "star.fill" : "star").accessibilityHidden(true)
                                Text(controller.text("收藏", "Favorite"))
                            }
                            .foregroundColor(favorite ? .mdFavorite : .mdText)
                        }
                        .tint(.mdAccent)
                    }

                    Section {
                        ForEach($phones) { $phone in
                            phoneEditor(phone: $phone)
                        }
                        .onDelete { offsets in
                            for index in offsets.sorted(by: >) { removePhone(phones[index].id) }
                        }
                        Button { addPhone() } label: {
                            Label(controller.text("添加号码", "Add Number"), systemImage: "plus.circle.fill")
                        }
                    } header: {
                        Text(controller.text("电话号码", "Phone Numbers"))
                    } footer: {
                        if phones.count > 1 {
                            Text(controller.text("轻点圆圈设为主号码，左滑删除。", "Tap the circle to make a number primary; swipe to delete."))
                        }
                    }

                    if !(controller.bootstrap?.lineCatalog ?? []).isEmpty {
                        Section {
                            Picker(controller.text("首选线路", "Preferred Line"), selection: $preferredLineID) {
                                Text(controller.text("跟随默认线路", "Follow Default Line")).tag("")
                                ForEach(controller.bootstrap?.lineCatalog ?? []) { line in
                                    Text(line.displayName).tag(line.id)
                                }
                            }
                            .tint(.mdAccent)
                        }
                    }

                    Section(controller.text("备注", "Notes")) {
                        TextField(controller.text("添加备注", "Add notes"), text: $notes, axis: .vertical)
                            .lineLimit(3...8)
                    }

                    // Pictures are chosen on the Web; the server takes image data, not links.
                    if !avatar.isEmpty {
                        Section(controller.text("头像", "Avatar")) {
                            HStack {
                                ModemDeckAvatar(name: name, avatarSource: avatar)
                                Spacer()
                                Button(controller.text("删除头像", "Delete Avatar"), role: .destructive) { avatar = "" }
                                    .buttonStyle(.borderless)
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .background(Color.mdBackground)
                .safeAreaBar(edge: .bottom) {
                    ModemDeckInlineError(message: refusedPhone == nil ? errorMessage : "")
                        .padding(ModemDeckSpacing.xs)
                }
                .onChange(of: refusedPhone) { _, id in
                    if let id { withAnimation { form.scrollTo(id, anchor: .center) } }
                }
                .onChange(of: phones) {
                    guard refusedPhone != nil else { return }
                    errorMessage = ""
                    refusedPhone = nil
                }
                .navigationTitle(contact == nil
                                 ? controller.text("新建联系人", "New Contact")
                                 : controller.text("编辑联系人", "Edit Contact"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(controller.text("取消", "Cancel")) {
                            presentationMode.wrappedValue.dismiss()
                        }
                        .disabled(saving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if saving {
                            ProgressView()
                        } else {
                            Button(controller.text("保存", "Save")) { save() }
                                .fontWeight(.semibold)
                                .disabled(!valid)
                        }
                    }
                }
            }
        }
        .tint(.mdAccent)
        // What was written goes only with Cancel, not with a swipe or a tap beside the sheet.
        .interactiveDismissDisabled(saving || (original != nil && original != input))
        .onAppear { if original == nil { original = input } }
    }

    private func phoneEditor(
        phone: Binding<ModemDeckContactPhoneEditorDraft>
    ) -> some View {
        VStack(alignment: .leading, spacing: ModemDeckSpacing.xs) {
            phoneFields(phone: phone)
            if refusedPhone == phone.wrappedValue.id {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundColor(.mdDanger)
            }
        }
    }

    private func phoneFields(
        phone: Binding<ModemDeckContactPhoneEditorDraft>
    ) -> some View {
        HStack(spacing: 10) {
            if phones.count > 1 {
                Button {
                    setPrimary(phone.wrappedValue.id)
                } label: {
                    Image(systemName: phone.wrappedValue.primary ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundColor(phone.wrappedValue.primary ? .mdAccent : .mdFaint)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(controller.text("主号码", "Primary"))
                .accessibilityAddTraits(phone.wrappedValue.primary ? .isSelected : [])
            }
            Menu {
                Picker(selection: phone.label) {
                    ForEach(labelOptions(current: phone.wrappedValue.label), id: \.self) { key in
                        Text(controller.phoneLabelText(key)).tag(key)
                    }
                } label: { EmptyView() }
            } label: {
                HStack(spacing: 3) {
                    Text(controller.phoneLabelText(phone.wrappedValue.label))
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
                .foregroundColor(.mdAccent)
                .frame(minWidth: ModemDeckLayout.linePickerMinWidth, alignment: .leading)
            }
            .accessibilityLabel(controller.text("号码类型", "Number label"))
            .accessibilityValue(controller.phoneLabelText(phone.wrappedValue.label))
            TextField(controller.text("电话号码", "Phone number"), text: phone.number)
                .keyboardType(.phonePad)
                .textContentType(.telephoneNumber)
            TextField(controller.text("地区", "Region"), text: phone.region)
                .textInputAutocapitalization(.characters)
                .disableAutocorrection(true)
                .multilineTextAlignment(.trailing)
                .foregroundColor(.mdMuted)
                .frame(maxWidth: max(52, regionWidth))
                .accessibilityLabel(controller.text("地区代码", "Region code"))
        }
    }

    private func labelOptions(current: String) -> [String] {
        let key = current.trimmingCharacters(in: .whitespacesAndNewlines)
        let isStandard = Self.standardLabels.contains(key.lowercased())
        return isStandard || key.isEmpty ? Self.standardLabels : Self.standardLabels + [key]
    }

    private func addPhone() {
        phones.append(ModemDeckContactPhoneEditorDraft(
            serverID: nil,
            label: "other",
            number: "",
            region: controller.bootstrap?.homeCountry ?? "",
            primary: phones.isEmpty
        ))
    }

    private func removePhone(_ id: UUID) {
        guard phones.count > 1, let index = phones.firstIndex(where: { $0.id == id }) else { return }
        let wasPrimary = phones[index].primary
        phones.remove(at: index)
        if wasPrimary, !phones.isEmpty { phones[0].primary = true }
    }

    private func setPrimary(_ id: UUID) {
        for index in phones.indices {
            phones[index].primary = phones[index].id == id
        }
    }

    private var input: ModemDeckContactDraft {
        ModemDeckContactDraft(
            displayName: name.trimmingCharacters(in: .whitespacesAndNewlines),
            avatar: nilIfEmpty(avatar),
            favorite: favorite,
            phones: phones.map {
                ModemDeckContactDraft.Phone(
                    id: $0.serverID,
                    label: nilIfEmpty($0.label) ?? "mobile",
                    number: $0.number.trimmingCharacters(in: .whitespacesAndNewlines),
                    region: nilIfEmpty($0.region)?.uppercased(),
                    primary: $0.primary
                )
            },
            notes: nilIfEmpty(notes),
            preferredLineId: nilIfEmpty(preferredLineID),
            revision: contact?.revision
        )
    }

    private func save() {
        guard valid, !saving else { return }
        saving = true
        errorMessage = ""
        refusedPhone = nil
        let input = self.input
        Task {
            do {
                let saved: ModemDeckContact
                if let contact {
                    saved = try await controller.api.updateContact(id: contact.id, draft: input)
                } else {
                    saved = try await controller.api.createContact(input)
                }
                controller.contactsStore.upsert(saved)
                onSaved(saved)
                presentationMode.wrappedValue.dismiss()
            } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                show(error)
            }
            saving = false
        }
    }

    private func show(_ error: Error) {
        let refusal = error as? ModemDeckAPIError
        errorMessage = error.localizedDescription
        if let index = refusal?.refusedPhoneIndex, phones.indices.contains(index) {
            // The server does not say what is wrong with it. Without a region it only takes a country code.
            let phone = phones[index]
            let complete = phone.number.trimmingCharacters(in: .whitespaces).hasPrefix("+") || nilIfEmpty(phone.region) != nil
            errorMessage = complete
                ? controller.text("这个号码不对，请检查位数和地区。", "This number isn't right. Check the digits and the region.")
                : controller.text("请在右边填上地区（如 CN），或让号码以 + 和国家代码开头。",
                                  "Enter the region on the right (such as CN), or start the number with + and the country code.")
            refusedPhone = phone.id
        } else if refusal?.code == "phone_conflict" {
            // Which number belongs to someone else is not said either: the one just typed, if there is only one.
            let typed = phones.filter { phone in contact?.phones.contains { $0.id == phone.serverID && $0.displayNumber == phone.number } != true }
            if typed.count == 1 { refusedPhone = typed[0].id }
        }
    }

    static func draft(
        from contact: ModemDeckContact,
        favorite: Bool? = nil
    ) -> ModemDeckContactDraft {
        ModemDeckContactDraft(
            displayName: contact.displayName,
            avatar: contact.avatar,
            favorite: favorite ?? contact.favorite,
            phones: contact.phones.map {
                ModemDeckContactDraft.Phone(
                    id: $0.id,
                    label: $0.label,
                    number: $0.displayNumber,
                    region: $0.region,
                    primary: $0.primary
                )
            },
            notes: contact.notes,
            preferredLineId: contact.preferredLineId,
            revision: contact.revision
        )
    }

    private func nilIfEmpty(_ value: String) -> String? {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }
}

/// A sender shown as a short name (a bank, a carrier service) has no number to reply to.
func modemDeckOneWaySender(_ address: String) -> Bool {
    let source = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !source.isEmpty, source.count <= 32 else { return false }
    let allowed = CharacterSet.letters
        .union(.decimalDigits)
        .union(CharacterSet(charactersIn: " ._-"))
    return source.unicodeScalars.contains { CharacterSet.letters.contains($0) } &&
        source.unicodeScalars.allSatisfy { allowed.contains($0) }
}

struct ModemDeckOneWaySenderNotice: View {
    @ObservedObject var controller: ModemDeckSessionController

    var body: some View {
        Label(
            controller.text("此发送方不接受回复", "This sender does not accept replies"),
            systemImage: "lock"
        )
        .font(.subheadline.weight(.medium))
        .foregroundColor(.mdMuted)
        .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.compactRowHeight)
        .background(Color.mdSurface)
        .overlay(alignment: .top) { Rectangle().fill(Color.mdBorder).frame(height: 1) }
    }
}

struct ModemDeckDirectMessageView: View {
    let number: String
    /// The number as the contacts have it, if it is there: it leads to the conversation that is there already.
    var phone: ModemDeckContactPhone? = nil
    let displayName: String
    var avatarSource: String? = nil
    var contactBound = false
    @ObservedObject var controller: ModemDeckSessionController
    var preferredLineID: String? = nil
    @ObservedObject private var messagesStore: ModemDeckMessagesStore
    @ObservedObject private var pendingSends: ModemDeckMessageOutbox
    /// What is typed here before the number has a conversation. It is kept like a conversation's own draft.
    @ObservedObject private var draft: ModemDeckMessageDraft
    @Environment(\.modemDeckNavigation) private var navigation
    @Environment(\.modemDeckInSplitDetail) private var inSplitDetail
    @State private var usedLineID = ""
    @State private var sending = false
    @FocusState private var composerFocused: Bool
    @State private var thread: ModemDeckMessageThread?
    @State private var sentMessages: [ModemDeckMessage] = []

    init(
        number: String,
        phone: ModemDeckContactPhone? = nil,
        displayName: String,
        avatarSource: String? = nil,
        contactBound: Bool = false,
        controller: ModemDeckSessionController,
        preferredLineID: String? = nil
    ) {
        self.number = number
        self.phone = phone
        self.displayName = displayName
        self.avatarSource = avatarSource
        self.contactBound = contactBound
        self.controller = controller
        self.preferredLineID = preferredLineID
        _messagesStore = ObservedObject(wrappedValue: controller.messagesStore)
        _pendingSends = ObservedObject(wrappedValue: controller.messagesStore.pendingSends)
        _draft = ObservedObject(wrappedValue: controller.messagesStore.draft(for: "to:\(number)"))
    }

    /// The lines that can send now.
    private var lines: [ModemDeckLine] {
        guard let bootstrap = controller.bootstrap, bootstrap.capabilities.message else { return [] }
        return bootstrap.lines.filter { $0.capabilities?.message == true }
    }

    /// The line this page was opened for, or has sent from, also while that cannot send: the message would go out
    /// from another SIM.
    private var line: ModemDeckLine? {
        controller.bootstrap?.catalogLine(id: preferredLineID ?? "") ?? controller.bootstrap?.catalogLine(id: usedLineID) ??
            lines.preferring(controller.bootstrap?.lineSettings.defaultLineId)
    }

    private var lineReady: Bool { lines.contains { $0.id == line?.id } }

    var body: some View {
        ZStack {
            // An existing or newly created thread replaces this page so history and delivery are visible. The
            // keyboard stays up when the field that has it goes only after the conversation's field took it.
            if thread == nil || composerFocused { composeView }
            if let thread {
                ModemDeckConversationView(
                    thread: thread,
                    controller: controller,
                    contact: messagesStore.contacts.modemDeckContact(id: thread.contactId, number: thread.peer),
                    continuesTyping: composerFocused,
                    onChanged: { Task { await messagesStore.load() } }
                )
            }
        }
    }

    private var composeView: some View {
        let entries = ModemDeckConversationEntry.conversation(sentMessages, outbox: unconfirmed)
        return VStack(spacing: 0) {
            ModemDeckIdentityHeader(
                title: displayName,
                subtitle: number,
                avatarSource: avatarSource,
                channel: .message,
                contactBound: contactBound,
                backTitle: controller.text("返回", "Back"),
                moreActionsTitle: controller.text("更多操作", "More actions"),
                actions: controller.savingActions(for: number, saved: contactBound, navigation: navigation),
                copyItems: [
                    ModemDeckCopyItem(
                        label: controller.text("复制联系人", "Copy Contact"),
                        value: displayName
                    ),
                    ModemDeckCopyItem(
                        label: controller.text("复制号码", "Copy Number"),
                        value: number
                    )
                ]
            )
            ScrollView {
                VStack(spacing: ModemDeckMessageBubble.gap) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        let outgoing = entry.outgoing(in: unconfirmed)
                        if let heading = entries.heading(at: index) {
                            ModemDeckMessageHeading(text: controller.messageHeadingText(heading, entry.timestamp))
                        }
                        ModemDeckMessageBubble(
                            entry: entry,
                            controller: controller,
                            showsDelivery: true,
                            onRetry: outgoing.map { outgoing in
                                { deliver(outgoing.content, attempt: outgoing.id, lineID: outgoing.lineID) }
                            },
                            onEdit: outgoing.map { outgoing in
                                {
                                    draft.takeBack(outgoing.content)
                                    pendingSends.discard(outgoing.id)
                                    composerFocused = true
                                }
                            },
                            onDiscard: outgoing.map { outgoing in { pendingSends.discard(outgoing.id) } }
                        )
                    }
                }
                .padding(.horizontal, ModemDeckSpacing.md)
                .padding(.vertical, ModemDeckSpacing.md)
            }
            .modemDeckPageNotices(controller)
            if let line, !modemDeckOneWaySender(number) {
                HStack(spacing: 6) {
                    Text(controller.text("发送线路", "Sending from"))
                        .font(.caption)
                        .foregroundColor(.mdMuted)
                    ModemDeckLineTag(line: line)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, ModemDeckSpacing.md)
                .padding(.vertical, 6)
                .frame(maxWidth: ModemDeckLayout.readableContentWidth)
                .frame(maxWidth: .infinity)
                .background(Color.mdSurface)
                .overlay(alignment: .top) { Rectangle().fill(Color.mdBorder).frame(height: 1) }
            }
            // The same rule as a conversation: a name instead of a number cannot be written to.
            if modemDeckOneWaySender(number) {
                ModemDeckOneWaySenderNotice(controller: controller)
            } else {
                ModemDeckMessageComposer(
                    controller: controller, draft: draft, focused: $composerFocused,
                    sending: sending, lineReady: lineReady, send: send
                )
            }
        }
        .background(Color.mdBackground)
        .modemDeckImmersiveScreen()
        .onAppear { showConversation(existingThread) }
        .onChange(of: messagesStore.threads.map(\.id)) {
            // Never swap screens under an in-progress draft.
            guard !sending, draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            showConversation(existingThread)
        }
        .task {
            if messagesStore.threads.isEmpty { await messagesStore.load() }
        }
    }

    private var existingThread: ModemDeckMessageThread? {
        guard let line else { return nil }
        let threads = messagesStore.threads
        return threads.modemDeckThread(lineID: line.id, number: number) ?? phone.flatMap { threads.modemDeckThread(lineID: line.id, phone: $0) }
    }

    /// The conversation takes the editor's place, and what was typed in the editor along.
    private func showConversation(_ target: ModemDeckMessageThread?) {
        guard thread == nil, let target else { return }
        let reply = messagesStore.draft(for: target.id)
        let handedOff = modemDeckHandOffDirectDraft(typed: draft.text, conversationDraft: reply.text)
        if handedOff != reply.text { reply.write(handedOff) }
        draft.write("")
        // Opened from the list beside it, the page gives way to the conversation, which the list has now.
        if inSplitDetail, let navigation, case .writeTo = navigation.selection {
            navigation.open(.message(target.id))
        } else {
            thread = target
        }
    }

    private var unconfirmed: [ModemDeckOutgoingMessage] {
        guard let line else { return [] }
        return pendingSends.messages(lineID: line.id, peer: number)
    }

    private func send() {
        guard controller.isOnline, !sending, lineReady, let line else { return }
        usedLineID = line.id
        let message = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        // The text moves into a sending bubble at once, as in a conversation; a failure
        // stays on that bubble with retry.
        draft.write("")
        deliver(message, attempt: ModemDeckOutgoingMessage.newAttempt(), lineID: line.id)
    }

    private func deliver(_ message: String, attempt: String, lineID: String) {
        guard controller.isOnline, !sending else { return }
        sending = true
        Task {
            do {
                let sent = try await pendingSends.deliver(lineID: lineID, to: number, content: message, attempt: attempt)
                sentMessages.append(sent)
                await messagesStore.load()
                showConversation(messagesStore.threads.modemDeckThread(lineID: sent.lineId, number: sent.peer) ??
                    messagesStore.threads.modemDeckThread(lineID: lineID, number: number))
            } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            }
            sending = false
        }
    }
}

struct ModemDeckNewMessageView: View {
    private enum Field { case recipient, content }

    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var contactsStore: ModemDeckContactsStore
    @Environment(\.presentationMode) private var presentationMode
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @StateObject private var draft: ModemDeckNewMessageDraft
    @ObservedObject private var pendingSends: ModemDeckMessageOutbox
    @FocusState private var focus: Field?
    @State private var sending = false
    /// Why the server refused the message.
    @State private var refusal = ""

    init(controller: ModemDeckSessionController, recipient: String) {
        self.controller = controller
        contactsStore = controller.contactsStore
        _draft = StateObject(wrappedValue: controller.messagesStore.newMessages.draft(for: recipient))
        pendingSends = controller.messagesStore.pendingSends
    }

    /// What is wrong with the last try to send this. If it may have gone out, the form says so whenever it is open.
    private var problem: String {
        switch pendingSends.messages.first(where: { $0.id == draft.attempt })?.delivery {
        case .unconfirmed:
            return controller.text("还不能确认这条短信有没有发出。再点一次发送，对方不会收到两条。",
                                   "It isn’t clear yet whether this message went out. Sending it again won’t deliver it twice.")
        case .possiblySent:
            return controller.text("这条短信可能已经发出，再发一次对方可能会收到两条。",
                                   "This message may already have been sent. Sending it again could deliver it twice.")
        default: return refusal
        }
    }

    private var lines: [ModemDeckLine] {
        guard controller.bootstrap?.capabilities.message == true else { return [] }
        return controller.bootstrap?.lines.filter { $0.capabilities?.message == true } ?? []
    }

    private var selectedLine: ModemDeckLine? { lines.first { $0.id == draft.lineID } }

    private var chosen: ModemDeckDialSuggestion? { draft.chosen(in: contactsStore.contacts) }
    private var recipient: String? {
        draft.recipient(in: contactsStore.contacts, threads: controller.messagesStore.threads)
    }

    private var valid: Bool {
        selectedLine != nil && recipient != nil &&
            !draft.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A name is typed, which still stands for nobody.
    private var choosing: Bool { chosen == nil && ModemDeckPeopleSearch(draft.typed).isName }

    /// Whom what is typed finds. A number is good without, so whoever goes on to the message is done with it.
    private var suggestions: [ModemDeckDialSuggestion] {
        guard chosen == nil, choosing || focus != .content else { return [] }
        return contactsStore.contacts.modemDeckDialSuggestions(for: draft.typed, onKeypad: false, limit: 6)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(controller.text("新建短信", "New Message"))
                    .font(.title3.weight(.bold))
                    .foregroundColor(.mdText)
                Spacer()
                Button {
                    presentationMode.wrappedValue.dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.mdMuted)
                        .frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.controlHitSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(controller.text("关闭", "Close"))
            }
            .padding(.horizontal, 18)
            .frame(height: 58)
            .background(Color.mdSurface)
            .overlay(alignment: .bottom) { Rectangle().fill(Color.mdBorder).frame(height: 1) }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: ModemDeckSpacing.xs) {
                        composeField(controller.text("收件人", "To")) { recipientField }
                        suggestionList
                        if chosen == nil, let recipient {
                            ModemDeckNumberCountry(number: recipient, lineID: draft.lineID, controller: controller) {
                                draft.typed = $0
                            }
                            .font(.footnote)
                            .padding(.horizontal, ModemDeckSpacing.sm)
                        }
                    }

                    composeField(controller.text("发送线路", "Send From")) {
                        Picker("", selection: Binding { draft.lineID } set: {
                            draft.lineID = $0
                            draft.linePicked = true
                        }) {
                            ForEach(lines) { line in
                                Text(line.displayName).tag(line.id)
                            }
                            if selectedLine == nil, let line = controller.bootstrap?.catalogLine(id: draft.lineID) {
                                Text(controller.text("\(line.displayName)（暂不可用）", "\(line.displayName) (unavailable)"))
                                    .tag(line.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(.mdAccent)
                    }

                    VStack(alignment: .leading, spacing: 7) {
                        Text(controller.text("短信内容", "Message"))
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.mdMuted)
                        TextEditor(text: $draft.content)
                            .focused($focus, equals: .content)
                            .scrollContentBackground(.hidden)
                            .font(.callout)
                            .foregroundColor(.mdText)
                            .frame(minHeight: 150)
                            .padding(ModemDeckSpacing.xs)
                            .background(Color.mdSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Color.mdBorder, lineWidth: ModemDeckStroke.regular)
                            )
                    }

                }
                .frame(maxWidth: 680)
                .padding(18)
                .frame(maxWidth: .infinity)
            }
            .background(Color.mdBackground)

            // Until somebody is chosen there is nobody to send to, and beside a keyboard little room to choose in.
            if !choosing {
                VStack(spacing: ModemDeckSpacing.xs) {
                    ModemDeckInlineError(message: problem)
                    Button {
                        send()
                    } label: {
                        Group {
                            if sending {
                                ProgressView().tint(.mdOnAccent)
                            } else {
                                Label(controller.text("发送短信", "Send Message"), systemImage: "paperplane.fill")
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.detailActionHeight)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.mdAccent)
                    .disabled(!valid || sending || !controller.isOnline)
                }
                .frame(maxWidth: .infinity)
                .padding(14)
                .background(Color.mdSurface)
                .overlay(alignment: .top) { Rectangle().fill(Color.mdBorder).frame(height: 1) }
            }
        }
        .onAppear { chooseLine(anew: true) }
        .onChange(of: lines.map(\.id)) { chooseLine() }
        .interactiveDismissDisabled(sending)
    }

    /// A number or a name is typed here. Whoever was chosen takes the place of what was typed.
    @ViewBuilder private var recipientField: some View {
        if let chosen {
            HStack(spacing: 0) {
                recipientRow(chosen)
                Button { setRecipient(nil) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundColor(.mdMuted)
                        .frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.controlHitSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(controller.text("换收件人", "Change Recipient"))
            }
            .padding(.trailing, -ModemDeckSpacing.sm)
        } else {
            TextField(controller.text("姓名或号码", "Name or number"), text: $draft.typed)
                .focused($focus, equals: .recipient)
                .keyboardType(.namePhonePad)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.next)
                .onSubmit {
                    if !choosing { focus = .content } else if let first = suggestions.first { setRecipient(first) }
                }
        }
    }

    @ViewBuilder private var suggestionList: some View {
        let found = suggestions
        if !found.isEmpty {
            VStack(spacing: 0) {
                ForEach(found) { suggestion in
                    Button { setRecipient(suggestion) } label: {
                        recipientRow(suggestion)
                            .padding(.horizontal, ModemDeckSpacing.sm)
                            .frame(minHeight: 52)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("recipient-suggestion")
                    if suggestion.id != found.last?.id { ModemDeckListDivider(leading: ModemDeckSpacing.sm) }
                }
            }
            .background(Color.mdSurface)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else if choosing {
            Text(controller.text("没有匹配的联系人", "No matching contacts"))
                .font(.footnote).foregroundColor(.mdMuted)
                .padding(.horizontal, ModemDeckSpacing.sm)
        }
    }

    private func recipientRow(_ recipient: ModemDeckDialSuggestion) -> some View {
        HStack(spacing: ModemDeckSpacing.sm) {
            ModemDeckAvatar(name: recipient.contact.displayName, avatarSource: recipient.contact.avatar,
                            paletteKey: recipient.contact.id, size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text(recipient.contact.displayName).font(.subheadline.weight(.semibold)).foregroundColor(.mdText)
                Text("\(controller.phoneLabelText(recipient.phone.label)) · \(recipient.phone.displayNumber)")
                    .font(.footnote).foregroundColor(.mdMuted)
            }
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
            Spacer(minLength: 0)
        }
        .padding(.vertical, ModemDeckSpacing.xxs)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func composeField<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundColor(.mdMuted)
            content()
                .font(.subheadline)
                .foregroundColor(.mdText)
                .padding(.horizontal, ModemDeckSpacing.sm)
                .frame(minHeight: ModemDeckLayout.composeFieldMinHeight)
                .background(Color.mdSurface)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.mdBorder, lineWidth: ModemDeckStroke.regular)
                )
        }
    }

    /// Somebody from the contacts, or nobody, to type another one.
    private func setRecipient(_ recipient: ModemDeckDialSuggestion?) {
        draft.contact = recipient.map { .init(id: $0.contact.id, phoneID: $0.phone.id) }
        draft.typed = ""
        chooseLine(anew: true)
        focus = recipient == nil ? .recipient : .content
    }

    /// Unless one was picked, the line is chosen anew when the form opens and for whoever is chosen. In between, the
    /// message keeps it, also while it cannot be used: it would go out from another SIM.
    private func chooseLine(anew: Bool = false) {
        guard let bootstrap = controller.bootstrap,
              bootstrap.catalogLine(id: draft.lineID) == nil || anew && !draft.linePicked else { return }
        draft.lineID = (bootstrap.catalogLine(id: chosen?.contact.preferredLineId ?? "") ??
            lines.preferring(bootstrap.lineSettings.defaultLineId))?.id ?? ""
    }

    private func send() {
        guard controller.isOnline, let line = selectedLine, let number = recipient, valid, !sending else { return }
        let message = draft.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let attempt = draft.attempt
        sending = true
        refusal = ""
        Task {
            do {
                _ = try await pendingSends.deliver(lineID: line.id, to: number, content: message, attempt: attempt)
                Task { await controller.messagesStore.load() }
                presentationMode.wrappedValue.dismiss()
            } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                // This form keeps a refused message for correction. One that may have gone
                // out stays recorded, and shows in its conversation until it is settled.
                if pendingSends.messages.first(where: { $0.id == attempt })?.delivery == .failed {
                    pendingSends.remove(attempt)
                    refusal = error.localizedDescription
                }
                sending = false
            }
        }
    }
}

struct ModemDeckMessagesView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @StateObject private var store: ModemDeckMessagesStore
    @StateObject private var search: ModemDeckMessageSearch
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace
    @Environment(\.modemDeckNavigation) private var navigation
    @Environment(\.modemDeckSelection) private var selectedRoute
    @Environment(\.modemDeckShortScene) private var shortScene
    @State private var query = ""
    @State private var statusFilter = "all"
    @State private var lineFilter = ""
    @State private var favoriteOnly = false
    @State private var selecting = false
    @State private var selectedIDs = Set<String>()
    @State private var batchBusy = false
    @State private var confirmBatchDelete = false
    @State private var confirmMarkRead = false

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        _store = StateObject(wrappedValue: controller.messagesStore)
        _search = StateObject(wrappedValue: ModemDeckMessageSearch(api: controller.api))
    }

    private var filteredThreads: [ModemDeckMessageThread] {
        let people = ModemDeckPeopleSearch(query)
        return store.conversations.filter { thread in
            let unread = thread.unreadCount > 0 || thread.markedUnread
            let matchesQuery = people.isEmpty || people.finds(name: displayName(for: thread), number: thread.peer)
            let matchesStatus = statusFilter == "all" ||
                (statusFilter == "unread" && unread) ||
                (statusFilter == "read" && !unread)
            return matchesQuery && matchesStatus &&
                (lineFilter.isEmpty || thread.lineId == lineFilter) &&
                (!favoriteOnly || thread.favorite)
        }
    }

    /// What to look for in the messages themselves. Unread and favorite are what a conversation is, not a message.
    private var messageRequest: ModemDeckMessageSearch.Request? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || statusFilter != "all" || favoriteOnly ? nil : .init(text: text, lineID: lineFilter)
    }

    /// Without those of a conversation that was deleted since.
    private var foundMessages: [ModemDeckFoundMessage] {
        let threads = Set(store.threads.map(\.key))
        return search.found.filter { threads.contains($0.threadKey) }
    }

    private var selectedThread: ModemDeckMessageThread? {
        store.threads.first { $0.isShown(by: selectedRoute) }
    }

    private var selectedThreads: [ModemDeckMessageThread] {
        filteredThreads.filter { selectedIDs.contains($0.id) }
    }

    /// What the server has: a conversation that only this app has can only be opened.
    private var selectableIDs: [String] { filteredThreads.filter(\.listed).map(\.id) }

    private func contact(for thread: ModemDeckMessageThread) -> ModemDeckContact? {
        store.contacts.modemDeckContact(id: thread.contactId, number: thread.peer)
    }

    private func displayName(for thread: ModemDeckMessageThread) -> String {
        contact(for: thread)?.displayName ?? thread.displayName
    }

    var body: some View {
        Group {
            if usesSplitWorkspace {
                ModemDeckSplitColumns(controller: controller) {
                    messageList
                } detail: {
                    conversationDetail
                }
            } else {
                messageList
            }
        }
        .background(Color.mdBackground)
        .task {
            await store.load()
            applyRequestedThread()
        }
        .onChange(of: controller.requestedMessageThreadKey) {
            applyRequestedThread()
        }
        .onChange(of: store.threads.map(\.id)) {
            applyRequestedThread()
        }
        .onChange(of: filteredThreads.map(\.id)) { _, visibleIDs in
            guard selecting else { return }
            selectedIDs.formIntersection(Set(visibleIDs))
        }
        .task(id: messageRequest) { await search.find(messageRequest) }
        .alert(
            controller.text("删除所选对话？", "Delete Selected Conversations?"),
            isPresented: $confirmBatchDelete
        ) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("删除", "Delete"), role: .destructive) {
                mutateSelectedThreads(.delete)
            }
        } message: {
            Text(controller.text(
                "将永久删除 \(selectedThreads.count) 个短信对话。",
                "This permanently deletes \(selectedThreads.count) \(selectedThreads.count == 1 ? "conversation" : "conversations")."
            ))
        }
        .alert(
            controller.text(
                "把 \(shownUnreadThreads.count) 段对话标为已读？",
                "Mark \(shownUnreadThreads.count) \(shownUnreadThreads.count == 1 ? "Conversation" : "Conversations") as Read?"
            ),
            isPresented: $confirmMarkRead
        ) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("标为已读", "Mark as Read"), action: markAllMessagesRead)
        }
    }

    private func applyRequestedThread() {
        guard let key = controller.requestedMessageThreadKey,
              let thread = store.threads.first(where: { $0.key == key }) else {
            return
        }
        navigation?.open(.message(thread.id))
        controller.acceptRequestedMessage(threadKey: key)
    }

    private var messageList: some View {
        VStack(spacing: 0) {
            ModemDeckCollectionHeader(
                controller: controller, title: controller.text("短信", "Messages"), query: $query, selecting: selecting,
                primary: .init(icon: "square.and.pencil", title: controller.text("新建短信", "New Message"),
                               disabled: !controller.isOnline) { navigation?.form = .newMessage(recipient: "") }
            ) {
                // Short scenes cannot spare a filter row, so the filters join the bar.
                if shortScene { filtersMenu }
                Button { confirmMarkRead = true } label: {
                    Image(systemName: "envelope.open")
                }
                .disabled(!controller.isOnline || shownUnreadThreads.isEmpty || batchBusy)
                .accessibilityLabel(markReadNarrowedToShownThreads
                    ? controller.text("将显示的对话标为已读", "Mark Shown as Read")
                    : controller.text("全部标为已读", "Mark All Read"))
            }
            if !shortScene { filterBar }
            threadList
        }
        .background(Color.mdBackground)
        .overlay(alignment: .top) {
            if selecting { messageBatchBar() }
        }
        .modemDeckPageNotices(controller, error: store.conversations.isEmpty ? "" : store.errorMessage)
    }

    @ViewBuilder
    private var conversationDetail: some View {
        if let thread = selectedThread {
            ModemDeckConversationView(
                thread: thread,
                controller: controller,
                contact: contact(for: thread),
                openedAt: selectedRoute?.messageID,
                showsBackButton: false,
                onChanged: reloadThreads,
                onDeleted: handleDeletedThread
            )
        } else if let selectedRoute {
            ModemDeckRouteContent(route: selectedRoute, controller: controller, showsBackButton: false)
        } else {
            ModemDeckStateView(
                icon: "tray",
                title: controller.text("选择对话", "Select a conversation"),
                detail: controller.text("短信会显示在这里。", "Messages appear here."),
                fillsPane: true
            )
        }
    }

    private var statusOptions: [ModemDeckSegmentOption] {
        [
            .init(id: "all", title: controller.text("全部", "All")),
            .init(id: "unread", title: controller.text("未读", "Unread")),
            .init(id: "read", title: controller.text("已读", "Read"))
        ]
    }

    private var filterBar: some View {
        HStack(spacing: ModemDeckLayout.toolbarGap) {
            ModemDeckSegmentPicker(options: statusOptions, selection: $statusFilter, compact: true)
            filtersMenu
        }
        .modemDeckListFilterBar()
    }

    /// In a short scene the read-state choice moves into this menu with the other filters.
    private var filtersMenu: some View {
        ModemDeckCollectionFilters(
            controller: controller, line: $lineFilter, favoriteOnly: $favoriteOnly,
            extraCount: shortScene && statusFilter != "all" ? 1 : 0,
            clearExtra: { statusFilter = "all" },
            inToolbar: shortScene
        ) {
            if shortScene {
                Picker(controller.text("状态", "Status"), selection: $statusFilter) {
                    ForEach(statusOptions) { Text($0.title).tag($0.id) }
                }
            }
        }
    }

    @ViewBuilder
    private var threadList: some View {
        if store.loading && store.conversations.isEmpty {
            ProgressView(controller.text("正在载入短信…", "Loading messages…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !store.errorMessage.isEmpty && store.conversations.isEmpty {
            ModemDeckLoadErrorState(
                controller: controller,
                detail: store.errorMessage
            ) {
                Task { await store.load() }
            }
        } else if filteredThreads.isEmpty, messageRequest == nil || store.conversations.isEmpty {
            ScrollView {
                ModemDeckStateView(
                    icon: query.isEmpty ? "message" : "magnifyingglass",
                    title: store.conversations.isEmpty
                        ? controller.text("还没有短信", "No Messages Yet")
                        : controller.text("没有匹配结果", "No Matches"),
                    detail: store.conversations.isEmpty
                        ? controller.text("收到或发出短信后会显示在这里。", "Sent and received messages appear here.")
                        : controller.text("请调整搜索或筛选条件。", "Adjust the search or filters.")
                )
            }
            .refreshable { await store.load() }
        } else {
            List {
                Group {
                    if messageRequest != nil, !filteredThreads.isEmpty { groupTitle(controller.text("对话", "Conversations")) }
                    ForEach(filteredThreads) { threadListRow($0) }
                    if messageRequest != nil { messageGroup }
                }
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.mdBackground)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
            .background(Color.mdBackground)
            .scrollDismissesKeyboard(.immediately)
            .refreshable {
                async let conversations: () = store.load()
                async let messages: () = search.again()
                _ = await (conversations, messages)
            }
        }
    }

    private func groupTitle(_ title: String, busy: Bool = false) -> some View {
        HStack(spacing: ModemDeckSpacing.xs) {
            Text(title).font(.footnote.weight(.semibold)).foregroundColor(.mdMuted).accessibilityAddTraits(.isHeader)
            if busy { ProgressView().controlSize(.mini) }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, ModemDeckLayout.listHorizontalPadding)
        .padding(.top, ModemDeckSpacing.sm)
        .padding(.bottom, ModemDeckSpacing.xxs)
    }

    /// The messages with the searched text in them, below the conversations with the people it finds.
    @ViewBuilder private var messageGroup: some View {
        let found = foundMessages
        if !found.isEmpty {
            groupTitle(controller.text("短信", "Messages"), busy: search.searching)
            ForEach(found) { foundRow($0) }
            if search.moreFailed {
                searchFailed(controller.text("没能载入更多短信", "Couldn’t load more messages")) { await search.more() }
            } else if search.hasMore {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.listRowMinHeight)
                    .onAppear { Task { await search.more() } }
                    .id(search.found.count)
            }
        } else if search.failed {
            groupTitle(controller.text("短信", "Messages"))
            searchFailed(controller.text("没能查找短信", "Couldn’t search the messages")) { await search.again() }
        } else if search.searching {
            groupTitle(controller.text("短信", "Messages"))
            ProgressView(controller.text("正在查找短信…", "Searching messages…"))
                .font(.footnote)
                .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.listRowMinHeight)
        } else if filteredThreads.isEmpty {
            ModemDeckStateView(
                icon: "magnifyingglass", title: controller.text("没有匹配结果", "No Matches"),
                detail: controller.text("名字、号码和短信里都没有这几个字。", "No name, number or message has this in it.")
            )
        } else {
            groupTitle(controller.text("短信", "Messages"))
            Text(controller.text("短信里没有这几个字", "No message has this in it"))
                .font(.footnote).foregroundColor(.mdMuted)
                .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.controlHitSize, alignment: .leading)
                .padding(.horizontal, ModemDeckLayout.listHorizontalPadding)
        }
    }

    private func searchFailed(_ title: String, retry: @escaping () async -> Void) -> some View {
        HStack(spacing: ModemDeckSpacing.sm) {
            Label(title, systemImage: "wifi.exclamationmark")
                .font(.footnote).foregroundColor(.mdMuted)
            Spacer(minLength: 0)
            Button(controller.text("重试", "Try Again")) { Task { await retry() } }
                .buttonStyle(.bordered).tint(.mdAccent)
        }
        .padding(.horizontal, ModemDeckLayout.listHorizontalPadding)
        .frame(minHeight: ModemDeckLayout.listRowMinHeight)
    }

    private func foundRow(_ found: ModemDeckFoundMessage) -> some View {
        VStack(spacing: 0) {
            Button {
                // Beside the list the keyboard would stay, over what was looked for.
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                navigation?.open(found.route)
            } label: {
                ModemDeckFoundMessageRow(
                    found: found, contact: store.contacts.modemDeckContact(id: found.contactId, number: found.peer), controller: controller
                )
            }
            .buttonStyle(.plain)
            .disabled(selecting)
            .accessibilityIdentifier("found-\(found.id)")
            .accessibilityAddTraits(selectedRoute == found.route ? .isSelected : [])
            ModemDeckListDivider()
        }
        .background(selectedRoute == found.route ? Color.mdSelected : Color.mdBackground)
    }

    private func threadListRow(_ thread: ModemDeckMessageThread) -> some View {
        let unread = thread.unreadCount > 0 || thread.markedUnread
        return ModemDeckListRow(
            controller: controller, selecting: selecting,
            // Beside the messages that were found, the one that was chosen is marked.
            selected: selecting ? selectedIDs.contains(thread.id)
                : messageRequest == nil ? thread.isShown(by: selectedRoute) : selectedRoute == thread.route,
            enabled: !batchBusy, listed: thread.listed, unread: unread, favorite: thread.favorite,
            accessibilityID: "message-\(thread.id)",
            deleteMessage: controller.text("该对话中的全部短信将被永久删除。", "All messages in this conversation will be permanently deleted."),
            open: {
                if selecting {
                    if !selectedIDs.insert(thread.id).inserted { selectedIDs.remove(thread.id) }
                } else { navigation?.open(thread.route) }
            },
            beginSelection: { modemDeckAnimated(ModemDeckMotion.selection) { selecting = true; selectedIDs = [thread.id] } },
            toggleRead: { try await store.mutate(unread ? .read : .unread, threads: [thread]) },
            toggleFavorite: { try await store.mutate(thread.favorite ? .unfavorite : .favorite, threads: [thread]) },
            delete: { try await store.mutate(.delete, threads: [thread]) }
        ) { actions in
            ModemDeckMessageThreadRow(
                thread: thread, contact: contact(for: thread), controller: controller,
                contextActions: actions
            )
        }
    }

    private func messageBatchBar() -> some View {
        let selected = selectedThreads
        let hasUnread = selected.contains {
            $0.unreadCount > 0 || $0.markedUnread
        }
        let allFavorite = !selected.isEmpty && selected.allSatisfy(\.favorite)

        return ModemDeckBatchActionBar(
            selectedCount: selected.count,
            totalCount: selectableIDs.count,
            busy: batchBusy,
            selectedText: controller.text("已选择 %d 项", "%d selected"),
            selectAllText: controller.text("全选", "Select All"),
            clearAllText: controller.text("清除", "Clear"),
            doneText: controller.text("完成", "Done"),
            selectAll: toggleAllThreads,
            done: endMessageSelection
        ) {
            // Copy stays in place and only enables for a single item, so the bar never reflows.
            ModemDeckBatchCopyMenu(controller: controller, items: selected.count == 1 ? selected.first.map { thread in [
                    .init(label: controller.text("复制联系人", "Copy Contact"), value: displayName(for: thread)),
                    .init(label: controller.text("复制号码", "Copy Number"), value: thread.peer)
            ] } ?? [] : [])
            ModemDeckBatchActionButton(
                title: hasUnread
                    ? controller.text("标为已读", "Mark Read")
                    : controller.text("标为未读", "Mark Unread"),
                icon: hasUnread ? "envelope.open" : "envelope.badge",
                disabled: selected.isEmpty || batchBusy || !controller.isOnline
            ) { mutateSelectedThreads(hasUnread ? .read : .unread) }
            ModemDeckBatchActionButton(
                title: allFavorite
                    ? controller.text("取消收藏", "Unfavorite")
                    : controller.text("收藏", "Favorite"),
                icon: allFavorite ? "star.slash" : "star",
                disabled: selected.isEmpty || batchBusy || !controller.isOnline
            ) { mutateSelectedThreads(allFavorite ? .unfavorite : .favorite) }
            ModemDeckBatchActionButton(
                title: controller.text("删除", "Delete"),
                icon: "trash",
                destructive: true,
                disabled: selected.isEmpty || batchBusy || !controller.isOnline
            ) { confirmBatchDelete = true }
        }
    }

    private func toggleAllThreads() {
        selectedIDs.modemDeckToggleAll(selectableIDs)
    }

    private func endMessageSelection() {
        modemDeckAnimated(ModemDeckMotion.selection) {
            selecting = false
            selectedIDs.removeAll()
        }
    }

    private func mutateSelectedThreads(_ action: ModemDeckMessageThreadAction) {
        let threads = selectedThreads
        guard controller.isOnline, !threads.isEmpty, !batchBusy else { return }
        batchBusy = true
        Task {
            do {
                try await store.mutate(action, threads: threads)
                if action == .delete { endMessageSelection() }
                await store.load()
                store.errorMessage = ""
            } catch {
                store.errorMessage = error.localizedDescription
            }
            batchBusy = false
        }
    }

    /// Search and favorite filters hide unread threads that read-all would
    /// still clear, so only the line and status filters may use read-all.
    private var markReadNarrowedToShownThreads: Bool {
        favoriteOnly || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var shownUnreadThreads: [ModemDeckMessageThread] {
        filteredThreads.filter { $0.unreadCount > 0 || $0.markedUnread }
    }

    private func markAllMessagesRead() {
        let threads = shownUnreadThreads
        let narrowed = markReadNarrowedToShownThreads
        guard controller.isOnline, !batchBusy, !threads.isEmpty else { return }
        batchBusy = true
        Task {
            do {
                if narrowed {
                    try await store.mutate(.read, threads: threads)
                } else {
                    try await store.markAllRead(lineID: lineFilter)
                }
                await store.load()
                store.errorMessage = ""
            } catch {
                store.errorMessage = error.localizedDescription
            }
            batchBusy = false
        }
    }

    private func reloadThreads() {
        Task { await store.load() }
    }

    private func handleDeletedThread(_ id: String) {
        selectedIDs.remove(id)
        reloadThreads()
    }
}

/// One message that was found, with the searched text marked in it.
private struct ModemDeckFoundMessageRow: View {
    let found: ModemDeckFoundMessage
    let contact: ModemDeckContact?
    @ObservedObject var controller: ModemDeckSessionController
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var name: String { contact?.displayName ?? found.contactName ?? found.peer }

    private var excerpt: AttributedString {
        var text = AttributedString(found.match.text)
        text.foregroundColor = .mdAccentStrong
        text.backgroundColor = .mdAccentSoft
        text.inlinePresentationIntent = .stronglyEmphasized
        return AttributedString(found.match.before) + text + AttributedString(found.match.after)
    }

    var body: some View {
        HStack(alignment: .center, spacing: ModemDeckLayout.listAvatarTextSpacing) {
            ModemDeckCommunicationAvatar(
                channel: .message, name: name, address: found.peer, avatarSource: contact?.avatar,
                contactBound: contact != nil || found.contactId != nil, size: ModemDeckLayout.listAvatarSize
            )
            ModemDeckRowText(
                time: Text(controller.compactDateText(found.timestamp)).monospacedDigit(),
                line: controller.bootstrap?.listedLine(id: found.lineId), detailLines: 2
            ) {
                Text(name).font(.subheadline).foregroundColor(.mdText)
            } detail: {
                Text(excerpt).font(.footnote).foregroundColor(.mdMuted)
            }
        }
        .padding(.horizontal, ModemDeckLayout.listHorizontalPadding)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? ModemDeckSpacing.sm : ModemDeckSpacing.xs)
        .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.listRowMinHeight, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .modemDeckCopyMenu([
            ModemDeckCopyItem(label: found.code.map(controller.copyCodeText) ?? "", value: found.code ?? ""),
            ModemDeckCopyItem(label: controller.text("复制短信", "Copy Message"), value: found.content),
            ModemDeckCopyItem(label: controller.text("复制号码", "Copy Number"), value: found.peer)
        ])
    }
}

struct ModemDeckLineFilterMenu: View {
    @ObservedObject var controller: ModemDeckSessionController
    @Binding var selection: String
    let accessibilityText: String

    var body: some View {
        Menu {
            Button(controller.text("全部线路", "All lines")) { selection = "" }
            ForEach(controller.bootstrap?.lineCatalog ?? []) { line in
                Button(line.displayName) { selection = line.id }
            }
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(selection.isEmpty ? Color.mdSurface : Color.mdAccentSoft)
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(
                                selection.isEmpty ? Color.mdBorder : Color.mdBorderSelected,
                                lineWidth: ModemDeckStroke.regular
                            )
                    )
                Image(systemName: selection.isEmpty
                      ? "line.3.horizontal.decrease"
                      : "line.3.horizontal.decrease.circle.fill")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(selection.isEmpty ? .mdMuted : .mdAccent)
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
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(selection.isEmpty ? [] : .isSelected)
    }
}

struct ModemDeckMessageThreadRow: View {
    let thread: ModemDeckMessageThread
    var contact: ModemDeckContact? = nil
    @ObservedObject var controller: ModemDeckSessionController
    var contextActions: [ModemDeckContextAction] = []
    @Environment(\.modemDeckRowsShowTimeOnly) private var rowsShowTimeOnly
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var line: ModemDeckLine? { controller.bootstrap?.listedLine(id: thread.lineId) }

    private var displayName: String {
        contact?.displayName ?? thread.displayName
    }

    private var contactBound: Bool {
        contact != nil || !(thread.contactId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private var unread: Bool {
        thread.unreadCount > 0 || thread.markedUnread
    }

    var body: some View {
        HStack(alignment: .center, spacing: ModemDeckLayout.listAvatarTextSpacing) {
            ModemDeckCommunicationAvatar(
                channel: .message,
                name: displayName,
                address: thread.peer,
                avatarSource: contact?.avatar,
                contactBound: contactBound,
                size: ModemDeckLayout.listAvatarSize
            )
            ModemDeckRowText(
                time: Text(rowsShowTimeOnly
                    ? controller.timeOfDayText(thread.lastTimestamp)
                    : controller.compactDateText(thread.lastTimestamp)).monospacedDigit(),
                // Beside a conversation the list is narrow, and a line ends in the middle of a code.
                line: line, detailLines: usesSplitWorkspace ? 2 : 1, favorite: thread.favorite
            ) {
                Text(displayName)
                    .font(.subheadline.weight(unread ? .semibold : .regular))
                    .foregroundColor(.mdText)
            } detail: {
                if let delivery = thread.lastDelivery, delivery.unsettled || delivery == .sending {
                    Text(controller.deliveryText(delivery))
                        .font(.footnote.weight(delivery.unsettled ? .medium : .regular))
                        .foregroundColor(delivery.unsettled ? .mdDanger : .mdFaint)
                        // Shown whole in front of the text; in very large text it has lines of its own.
                        .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
                }
                Text(controller.messageText(thread.lastContent))
                    .font(.footnote.weight(unread ? .medium : .regular))
                    .foregroundColor(.mdMuted)
            }
        }
        .padding(.horizontal, ModemDeckLayout.listHorizontalPadding)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 0 : ModemDeckSpacing.xs)
        .frame(minHeight: ModemDeckLayout.listRowMinHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(unread
            ? controller.text("未读", "Unread")
            : controller.text("已读", "Read"))
        .modemDeckCopyMenu([
            ModemDeckCopyItem(
                label: controller.text("复制联系人", "Copy Contact"),
                value: displayName
            ),
            ModemDeckCopyItem(
                label: controller.text("复制号码", "Copy Number"),
                value: thread.peer
            ),
            ModemDeckCopyItem(
                label: controller.text("复制短信", "Copy Message"),
                value: thread.lastContent ?? ""
            )
        ], actions: contextActions)
    }
}

private extension View {
    /// Focusing the composer means replying, so once the keyboard is up the newest message sits
    /// just above it, as in Messages. The system anchors composer growth to the bottom.
    func modemDeckKeepsBottomOnResize(composerFocused: Bool, scrollToBottom: @escaping () -> Void) -> some View {
        defaultScrollAnchor(.bottom, for: .sizeChanges)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                if composerFocused { scrollToBottom() }
            }
    }
}

private struct ModemDeckTimestampPan: UIGestureRecognizerRepresentable {
    @Binding var offset: CGFloat

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let translation = pan.translation(in: pan.view)
            let movement = translation == .zero ? pan.velocity(in: pan.view) : translation
            // Reject a rightward drag before recognition, so it remains
            // available to the navigation controller's native back gesture.
            return movement.x < 0 && abs(movement.x) > abs(movement.y) * 1.2
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let gesture = UIPanGestureRecognizer()
        gesture.maximumNumberOfTouches = 1
        gesture.delegate = context.coordinator
        return gesture
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed:
            offset = max(-ModemDeckLayout.messageTimeRoom, min(0, recognizer.translation(in: recognizer.view).x))
        default:
            offset = 0
        }
    }
}

/// Knows which conversation somebody has before their eyes.
struct ModemDeckConversationInFront: UIViewRepresentable {
    final class Marker: UIView {
        weak var store: ModemDeckConversationStore?

        /// Whether a touch in the middle of its page would reach the page. It does not if that is in another tab, or lies
        /// below another page, a sheet or the call screen.
        var inFront: Bool {
            let responders = sequence(first: self as UIResponder, next: \.next)
            guard let window, let page = responders.lazy.compactMap({ $0 as? UIViewController }).first else { return false }
            let middle = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: window)
            return window.hitTest(middle, with: nil)?.isDescendant(of: page.view) == true
        }
    }

    private static let markers = NSHashTable<Marker>.weakObjects()
    let store: ModemDeckConversationStore

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        Self.markers.add(marker)
        return marker
    }

    func updateUIView(_ marker: Marker, context: Context) { marker.store = store }

    /// Whether somebody sees the message that a notification came for.
    static func receives(_ route: ModemDeckNotificationRoute) async -> Bool {
        func front() -> Marker? { markers.allObjects.first { $0.store?.thread.key == route.threadKey && $0.inFront } }
        return await front()?.store?.receives(route.messageID) { front() != nil } ?? false
    }
}

struct ModemDeckConversationView: View {
    let thread: ModemDeckMessageThread
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var callController: ModemDeckCallController
    let contact: ModemDeckContact?
    /// The message that somebody looked for: the page opens there and marks it for a moment.
    let openedAt: Int64?
    let showsBackButton: Bool
    let continuesTyping: Bool
    let onChanged: () -> Void
    let onDeleted: (String) -> Void
    @StateObject private var store: ModemDeckConversationStore
    @Environment(\.presentationMode) private var presentationMode
    @Environment(\.modemDeckNavigation) private var navigation
    @State private var timestampPan: CGFloat = 0
    @StateObject private var draft: ModemDeckMessageDraft
    @State private var favorite: Bool
    @State private var unread: Bool
    @State private var mutationBusy = false
    @State private var mutationError = ""
    @State private var confirmDelete = false
    @State private var position = ScrollPosition()
    @State private var initialPositionStarted = false
    @State private var initialViewportReady = false
    @State private var initialReadAcknowledgementScheduled = false
    @State private var initialLoadFinished = false
    @State private var bottomVisible = false
    @State private var readAcknowledgementBusy = false
    @FocusState private var composerFocused: Bool
    @State private var hasNewMessagesBelow = false
    @State private var marked: ModemDeckConversationEntry.ID?
    @State private var acknowledgedThroughID: Int64 = 0
    @State private var unreadDividerMessageID: Int64?

    init(
        thread: ModemDeckMessageThread,
        controller: ModemDeckSessionController,
        contact: ModemDeckContact? = nil,
        openedAt: Int64? = nil,
        showsBackButton: Bool = true,
        continuesTyping: Bool = false,
        onChanged: @escaping () -> Void = {},
        onDeleted: @escaping (String) -> Void = { _ in }
    ) {
        self.thread = thread
        self.controller = controller
        _callController = ObservedObject(wrappedValue: controller.callController)
        self.contact = contact
        self.openedAt = openedAt
        self.showsBackButton = showsBackButton
        self.continuesTyping = continuesTyping
        self.onChanged = onChanged
        self.onDeleted = onDeleted
        _draft = StateObject(wrappedValue: controller.messagesStore.draft(for: thread.id))
        _store = StateObject(
            wrappedValue: ModemDeckConversationStore(
                api: controller.api, thread: thread, messagesStore: controller.messagesStore, openedAt: openedAt
            )
        )
        _favorite = State(initialValue: thread.favorite)
        _unread = State(initialValue: thread.unreadCount > 0 || thread.markedUnread)
        _unreadDividerMessageID = State(initialValue: thread.firstUnreadMessageId)
    }

    private var displayName: String {
        contact?.displayName ?? thread.displayName
    }

    private var contactBound: Bool {
        contact != nil || !(thread.contactId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private var oneWaySender: Bool { modemDeckOneWaySender(thread.peer) }

    private var canPresentMessages: Bool {
        if initialLoadFinished || store.authoritativeLoadCompleted { return true }
        // What is cached begins elsewhere, so the page would move once the answer is there.
        guard !store.messages.isEmpty, openedAt == nil else { return false }
        if let unreadID = unreadDividerMessageID {
            return store.messages.contains { $0.id == unreadID }
        }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            ModemDeckIdentityHeader(
                title: displayName,
                subtitle: thread.peer,
                avatarSource: contact?.avatar,
                channel: .message,
                contactBound: contactBound,
                showsBackButton: showsBackButton,
                backTitle: controller.text("返回短信", "Back to messages"),
                moreActionsTitle: controller.text("更多操作", "More actions"),
                actions: threadHeaderActions,
                copyItems: [
                    ModemDeckCopyItem(
                        label: controller.text("复制联系人", "Copy Contact"),
                        value: displayName
                    ),
                    ModemDeckCopyItem(
                        label: controller.text("复制号码", "Copy Number"),
                        value: thread.peer
                    )
                ]
            )

            if !mutationError.isEmpty {
                ModemDeckInlineError(message: mutationError)
                    .padding(.horizontal, ModemDeckSpacing.md)
                    .padding(.top, ModemDeckSpacing.xs)
            }

            messageList
                .modemDeckPageNotices(controller, error: loadFailed ? "" : store.errorMessage)

            if oneWaySender {
                ModemDeckOneWaySenderNotice(controller: controller)
            } else {
                ModemDeckMessageComposer(
                    controller: controller, draft: draft, focused: $composerFocused, sending: store.sending
                ) {
                    let value = draft.text
                    let attempt = draft.sendAttempt
                    // The text moves into a sending bubble at once, as in Messages; a failure
                    // stays on that bubble with retry instead of returning to the composer.
                    draft.write("")
                    scrollToBottom()
                    Task {
                        _ = await store.send(value, attempt: attempt)
                        scrollToBottom()
                    }
                }
            }
        }
        .background { ModemDeckConversationInFront(store: store) }
        .background(Color.mdBackground)
        .modemDeckImmersiveScreen(showsBackButton)
        .onAppear { if continuesTyping { composerFocused = true } }
        .task {
            await store.load()
            initialLoadFinished = true
        }
        .onChange(of: thread) { _, value in
            favorite = value.favorite
            unread = value.unreadCount > 0 || value.markedUnread
        }
        .onReceive(NotificationCenter.default.publisher(for: .modemDeckRemoteNotification)) { _ in
            Task {
                let shouldFollowLatest = bottomVisible
                let previousIDs = Set(store.messages.map(\.id))
                await store.load()
                let receivedIncoming = store.messages.contains {
                    $0.incoming && !previousIDs.contains($0.id)
                }
                guard receivedIncoming else { return }
                unread = true
                if shouldFollowLatest {
                    scrollToBottom()
                    acknowledgeReadIfNeeded(through: readThroughMessageID, force: true)
                } else {
                    hasNewMessagesBelow = true
                }
            }
        }
        .alert(
            controller.text("删除短信对话？", "Delete Conversation?"),
            isPresented: $confirmDelete
        ) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("删除", "Delete"), role: .destructive) { deleteThread() }
        } message: {
            Text(controller.text("该对话中的短信将被永久删除。", "Messages in this conversation will be permanently deleted."))
        }
    }

    /// Nothing to show because it could not be read, which is not the same as having no messages. If somebody looked for a
    /// message, the end of the conversation is not what they asked for either.
    private var loadFailed: Bool {
        !store.errorMessage.isEmpty && (store.lacksFound || store.messages.isEmpty && store.outbox.isEmpty)
    }

    @ViewBuilder private var messageList: some View {
        if !canPresentMessages {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if loadFailed {
            ModemDeckLoadErrorState(controller: controller, detail: store.errorMessage) {
                Task { await store.load() }
            }
        } else {
            let entries = store.entries
            let lastListedOutgoing = lastOutgoingMessageID.map(ModemDeckConversationEntry.ID.listed)
            ScrollView {
                LazyVStack(spacing: 0) {
                    if store.hasMore {
                        Button {
                            loadOlder()
                        } label: {
                            if store.loadingOlder {
                                ProgressView()
                            } else {
                                Text(controller.text("载入更早短信", "Load Earlier Messages"))
                            }
                        }
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.mdAccent)
                        .frame(minHeight: ModemDeckLayout.loadEarlierMinHeight)
                        .disabled(store.loadingOlder)
                        .padding(.bottom, ModemDeckSpacing.xs)
                    }
                    if entries.isEmpty {
                        ModemDeckStateView(
                            icon: "message",
                            title: controller.text("没有短信", "No Messages"),
                            detail: controller.text("发送第一条短信。", "Send the first message.")
                        )
                    }
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        let joined = joinsPrevious(at: index, in: entries, lastListedOutgoing)
                        VStack(spacing: 8) {
                            if let heading = entries.heading(at: index) {
                                ModemDeckMessageHeading(text: controller.messageHeadingText(heading, entry.timestamp))
                            }
                            if entry.id == initialUnread {
                                unreadDivider
                            }
                            bubble(entry, joinsPrevious: joined, joinsNext: joinsPrevious(at: index + 1, in: entries, lastListedOutgoing),
                                   showsDelivery: entry.id == lastListedOutgoing)
                                .background {
                                    if entry.id == marked {
                                        RoundedRectangle.modemDeck(ModemDeckRadius.medium).fill(Color.mdAccentSoft)
                                            .padding(.horizontal, -ModemDeckSpacing.xs).padding(.vertical, -ModemDeckSpacing.xxs)
                                    }
                                }
                        }
                        // Grouped bubbles sit close; a new speaker or day opens a gap.
                        .padding(.top, index == 0 ? 0 : (joined ? 2 : ModemDeckMessageBubble.gap))
                        // The line below a bubble can be tapped down into this gap, which the next row would cover.
                        .zIndex(-Double(index))
                        .id(entry.id)
                    }
                }
                .padding(14)
                // Long lines stay readable on wide screens instead of spanning them.
                .frame(maxWidth: ModemDeckLayout.readableContentWidth)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(openedAt == nil && initialUnread == nil ? .bottom : .top, for: .initialOffset)
            .scrollPosition($position)
            // A lazy stack lays out its end, and tells it to appear, a page before it comes into view (iOS 27.3).
            .onScrollGeometryChange(for: Bool.self) { page in
                page.visibleRect.maxY > page.contentSize.height - ModemDeckLayout.controlHitSize
            } action: { _, visible in
                bottomVisible = visible
                if visible, initialViewportReady, store.authoritativeLoadCompleted { acknowledgeReadIfNeeded() }
            }
            // A lazy stack needs a layout pass to resolve message heights.
            // Keep its initial offset correction out of the visible UI.
            .opacity(initialViewportReady || store.messages.isEmpty ? 1 : 0)
            .accessibilityHidden(!initialViewportReady && !store.messages.isEmpty)
            .overlay {
                if !initialViewportReady && !store.messages.isEmpty { ProgressView() }
            }
            .background(Color.mdBackground)
            .gesture(ModemDeckTimestampPan(offset: $timestampPan))
            .onAppear {
                applyInitialPosition()
            }
            .onChange(of: store.authoritativeLoadCompleted) { _, completed in
                guard completed else { return }
                applyInitialPosition()
                acknowledgeInitialSnapshotIfNeeded()
            }
            .onChange(of: store.messages.isEmpty) { _, empty in
                if !empty { applyInitialPosition() }
            }
            // The keyboard and a growing composer shrink the viewport; keep the newest
            // message pinned above them when the reader was already at the bottom.
            .modemDeckKeepsBottomOnResize(composerFocused: composerFocused, scrollToBottom: scrollToBottom)
            .overlay(alignment: .bottomTrailing) {
                if hasNewMessagesBelow {
                    Button {
                        hasNewMessagesBelow = false
                        scrollToBottom()
                        acknowledgeReadIfNeeded(through: readThroughMessageID, force: true)
                    } label: {
                        Label(
                            controller.text("新短信", "New Messages"),
                            systemImage: "arrow.down"
                        )
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.mdOnAccent)
                        .padding(.horizontal, ModemDeckSpacing.sm)
                        .frame(minHeight: 36)
                        .background(Color.mdAccent)
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                    }
                    .buttonStyle(.plain)
                    .padding(14)
                }
            }
        }
    }

    private var initialUnread: ModemDeckConversationEntry.ID? {
        guard let id = unreadDividerMessageID, id > 0,
              store.messages.contains(where: { $0.id == id }) else { return nil }
        return .listed(id)
    }

    // Read receipts use ingestion order. Historical modem imports can have
    // larger IDs even when their timestamps place them earlier in the thread.
    private var readThroughMessageID: Int64? {
        store.messages.map(\.id).max()
    }

    private var newestIncomingMessageID: Int64? {
        store.messages.filter(\.incoming).map(\.id).max()
    }

    private var lastOutgoingMessageID: Int64? {
        store.messages.last(where: { !$0.incoming })?.id
    }

    @ViewBuilder private func bubble(
        _ entry: ModemDeckConversationEntry, joinsPrevious: Bool, joinsNext: Bool, showsDelivery: Bool
    ) -> some View {
        let outgoing = entry.outgoing(in: store.outbox)
        ModemDeckMessageBubble(
            entry: entry,
            controller: controller,
            timestampReveal: -timestampPan,
            showsDelivery: showsDelivery,
            joinsPrevious: joinsPrevious,
            joinsNext: joinsNext,
            onRetry: {
                scrollToBottom()
                Task {
                    if let outgoing { _ = await store.retry(outgoing) } else {
                        // What the server remembers as failed goes out as a new message.
                        _ = await store.send(entry.content, attempt: ModemDeckOutgoingMessage.newAttempt())
                    }
                    scrollToBottom()
                }
            },
            onEdit: {
                draft.takeBack(entry.content)
                if let outgoing { store.discard(outgoing) }
                composerFocused = true
            },
            onDiscard: outgoing.map { outgoing in { store.discard(outgoing) } }
        )
    }

    /// True when the message at `index` continues the previous one: same side, nothing written between them,
    /// and nothing to say below the previous one.
    private func joinsPrevious(
        at index: Int, in entries: [ModemDeckConversationEntry], _ lastListedOutgoing: ModemDeckConversationEntry.ID?
    ) -> Bool {
        guard index > 0, index < entries.count else { return false }
        return entries[index].incoming == entries[index - 1].incoming &&
            entries[index - 1].delivery?.unsettled != true && entries[index - 1].id != lastListedOutgoing &&
            entries[index - 1].code == nil &&
            entries.heading(at: index) == nil &&
            entries[index].id != initialUnread
    }

    private var unreadDivider: some View {
        HStack(spacing: 10) {
            Rectangle().fill(Color.mdUnreadDivider).frame(height: 1)
            Text(controller.text("未读短信", "Unread Messages"))
                .font(.caption2.weight(.semibold))
                .foregroundColor(.mdAccentStrong)
                .fixedSize()
            Rectangle().fill(Color.mdUnreadDivider).frame(height: 1)
        }
        .padding(.vertical, 2)
    }

    private func applyInitialPosition() {
        guard !initialPositionStarted, !store.messages.isEmpty else { return }
        initialPositionStarted = true
        let unread = initialUnread
        let found = store.messages.contains { $0.id == openedAt } ? openedAt.map(ModemDeckConversationEntry.ID.listed) : nil
        Task { @MainActor in
            await Task.yield()
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if let found {
                    position.scrollTo(id: found, anchor: .center)
                } else if let unread {
                    position.scrollTo(id: unread, anchor: .top)
                } else {
                    position.scrollTo(edge: .bottom)
                }
            }
            await Task.yield()
            withTransaction(transaction) {
                marked = found
                initialViewportReady = true
            }
            acknowledgeInitialSnapshotIfNeeded()
            guard found != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            modemDeckAnimated(.easeOut(duration: 0.4)) { marked = nil }
        }
    }

    private func acknowledgeInitialSnapshotIfNeeded() {
        guard initialViewportReady, store.authoritativeLoadCompleted,
              !initialReadAcknowledgementScheduled else { return }
        initialReadAcknowledgementScheduled = true
        guard unread else { return }
        let snapshotID = readThroughMessageID
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 180_000_000)
            // Opened at an older message, the page has not shown the new ones yet.
            if openedAt == nil || bottomVisible {
                acknowledgeReadIfNeeded(through: snapshotID, force: true)
            } else {
                hasNewMessagesBelow = true
            }
        }
    }

    private func scrollToBottom() {
        Task { @MainActor in
            await Task.yield()
            // To the edge, not to a view there: scrolling to a view pushed a conversation shorter
            // than the screen down by the height of the navigation bar.
            modemDeckAnimated(.easeOut(duration: 0.22)) { position.scrollTo(edge: .bottom) }
        }
    }

    private func loadOlder() {
        Task {
            guard let anchor = await store.loadOlder() else { return }
            await Task.yield()
            position.scrollTo(id: ModemDeckConversationEntry.ID.listed(anchor), anchor: .top)
        }
    }

    private func acknowledgeReadIfNeeded(through messageID: Int64? = nil, force: Bool = false) {
        guard let target = messageID ?? readThroughMessageID, target > acknowledgedThroughID,
              controller.isOnline, (force || unread || hasNewMessagesBelow),
              !readAcknowledgementBusy else { return }
        readAcknowledgementBusy = true
        Task {
            let succeeded = await store.markRead(throughMessageID: target)
            if succeeded {
                acknowledgedThroughID = max(acknowledgedThroughID, target)
                let newerIncoming = (newestIncomingMessageID ?? 0) > target
                unread = newerIncoming
                if !newerIncoming { hasNewMessagesBelow = false }
                onChanged()
            }
            readAcknowledgementBusy = false
            if succeeded, bottomVisible, let latest = newestIncomingMessageID, latest > target {
                acknowledgeReadIfNeeded(through: readThroughMessageID, force: true)
            }
        }
    }

    private var threadHeaderActions: [ModemDeckHeaderAction] {
        controller.savingActions(for: thread.peer, saved: contactBound, navigation: navigation) + [
            ModemDeckHeaderAction(
                id: "call",
                icon: "phone.fill",
                title: controller.text("呼叫", "Call"),
                color: .mdAccent,
                disabled: controller.voiceDialLines.isEmpty || !callController.canStart || !controller.isOnline,
                busy: callController.busy,
                inline: true
            ) { startCall() },
            ModemDeckHeaderAction(
                id: "favorite",
                icon: favorite ? "star.fill" : "star",
                title: favorite
                    ? controller.text("取消收藏", "Unfavorite")
                    : controller.text("收藏", "Favorite"),
                color: favorite ? .mdFavorite : .mdMuted,
                disabled: mutationBusy || !controller.isOnline
            ) { mutateThread(favorite ? .unfavorite : .favorite) },
            ModemDeckHeaderAction(
                id: "delete",
                icon: "trash",
                title: controller.text("删除对话", "Delete conversation"),
                color: .mdDanger,
                disabled: mutationBusy || !controller.isOnline,
                destructive: true
            ) { confirmDelete = true }
        ]
    }

    private func startCall() {
        Task { await controller.startCall(lineID: thread.lineId, number: thread.peer, displayName: displayName) }
    }

    private func mutateThread(_ action: ModemDeckMessageThreadAction) {
        guard controller.isOnline, !mutationBusy else { return }
        mutationBusy = true
        mutationError = ""
        Task {
            do {
                try await controller.messagesStore.mutate(action, threads: [thread])
                switch action {
                case .read: unread = false
                case .unread: unread = true
                case .favorite: favorite = true
                case .unfavorite: favorite = false
                case .delete: break
                }
                onChanged()
            } catch {
                mutationError = error.localizedDescription
            }
            mutationBusy = false
        }
    }

    private func deleteThread() {
        guard controller.isOnline, !mutationBusy else { return }
        mutationBusy = true
        mutationError = ""
        Task {
            do {
                try await controller.messagesStore.mutate(.delete, threads: [thread])
                onDeleted(thread.id)
                if showsBackButton { presentationMode.wrappedValue.dismiss() }
            } catch {
                mutationError = error.localizedDescription
                mutationBusy = false
            }
        }
    }
}

/// Up to five lines of text, then it scrolls. In SwiftUI's own field, Return on a hardware keyboard ends the editing and
/// drops what a Chinese keyboard is composing, and once such a keyboard has confirmed letters as they were typed, the
/// field ignores what its text is set to, so what was sent stays in it (iOS 27.3).
private struct ModemDeckMessageBox: UIViewRepresentable {
    let label: String
    @ObservedObject var draft: ModemDeckMessageDraft

    final class Coordinator: NSObject, UITextViewDelegate {
        let draft: ModemDeckMessageDraft
        var written: AnyCancellable?
        /// Five empty lines. How high a line is depends on the language as well as on the font.
        let ruler = ModemDeckMessageBox.box()

        init(draft: ModemDeckMessageDraft) {
            self.draft = draft
            ruler.text = "\n\n\n\n"
        }

        func textViewDidChange(_ box: UITextView) { draft.text = box.text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(draft: draft) }

    private static func box() -> UITextView {
        let box = UITextView()
        box.font = .preferredFont(forTextStyle: .body)
        box.adjustsFontForContentSizeCategory = true
        box.tintColor = UIColor(Color.mdAccent)
        box.backgroundColor = .clear
        box.textContainerInset = .zero
        box.textContainer.lineFragmentPadding = 0
        return box
    }

    func makeUIView(context: Context) -> UITextView {
        let box = Self.box()
        box.text = draft.text
        box.delegate = context.coordinator
        // Only what the app writes itself goes into the box. What was typed must not: the next letter is there already.
        context.coordinator.written = draft.written.sink { [weak box] in box?.text = $0 }
        return box
    }

    func updateUIView(_ box: UITextView, context: Context) { box.accessibilityLabel = label }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView box: UITextView, context: Context) -> CGSize? {
        let space = CGSize(width: proposal.replacingUnspecifiedDimensions().width, height: .greatestFiniteMagnitude)
        let ruler = context.coordinator.ruler
        if ruler.font != box.font { ruler.font = box.font }
        return CGSize(width: space.width, height: min(box.sizeThatFits(space).height, ruler.sizeThatFits(space).height))
    }
}

/// Where a message is written, the same in a conversation and to a number without one: the send button
/// lives inside the rounded field.
private struct ModemDeckMessageComposer: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject var draft: ModemDeckMessageDraft
    let focused: FocusState<Bool>.Binding
    let sending: Bool
    var lineReady = true
    let send: () -> Void

    private var placeholder: String { controller.text("短信内容", "Message") }

    private var canSend: Bool {
        !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !sending && lineReady && controller.isOnline
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            ModemDeckMessageBox(label: placeholder, draft: draft)
                .focused(focused)
                .overlay(alignment: .topLeading) {
                    if draft.text.isEmpty {
                        Text(placeholder).foregroundStyle(Color(uiColor: .placeholderText)).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .padding(.leading, 14)
                .padding(.vertical, 9)
            Button(action: send) {
                Group {
                    if sending {
                        ProgressView().frame(width: ModemDeckLayout.smallIconTileSize, height: ModemDeckLayout.smallIconTileSize)
                    } else {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 30))
                            .foregroundColor(canSend ? .mdAccent : .mdFaint)
                    }
                }
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
            }
            .disabled(!canSend)
            .accessibilityLabel(controller.text("发送", "Send"))
        }
        .frame(minHeight: 40)
        .background(Color.mdSurface)
        .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.large))
        .overlay(
            RoundedRectangle.modemDeck(ModemDeckRadius.large)
                .stroke(Color.mdBorder, lineWidth: ModemDeckStroke.regular)
        )
        .padding(.horizontal, ModemDeckSpacing.sm)
        .padding(.vertical, ModemDeckSpacing.xs)
        .frame(maxWidth: ModemDeckLayout.readableContentWidth)
        .frame(maxWidth: .infinity)
        .background { Rectangle().fill(.bar).ignoresSafeArea(edges: .bottom) }
        .overlay(alignment: .top) { ModemDeckHairline() }
    }
}

private extension [ModemDeckConversationEntry] {
    func heading(at index: Int) -> ModemDeckDateText.Heading? {
        ModemDeckDateText.heading(above: self[index].timestamp, after: index > 0 ? self[index - 1].timestamp : nil)
    }
}

/// When the messages below it came.
private struct ModemDeckMessageHeading: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundColor(.mdMuted)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 10)
            .padding(.vertical, ModemDeckSpacing.xxs)
            .frame(minHeight: ModemDeckLayout.dateChipMinHeight)
            .background(Color.mdDateChip)
            .clipShape(RoundedRectangle.modemDeck(ModemDeckLayout.dateChipMinHeight / 2))
            .padding(.vertical, 7)
            .accessibilityIdentifier("message-heading")
    }
}

/// A message, the same whether the server lists it or only this app has it. One that is not known to
/// have gone out says so in red below its bubble; a tap tries again, a long press offers the rest.
private struct ModemDeckMessageBubble: View {
    private static let spacing: CGFloat = 4
    /// The space kept free below a message with a status line, before the next one.
    static let gap: CGFloat = 10
    let entry: ModemDeckConversationEntry
    @ObservedObject var controller: ModemDeckSessionController
    var timestampReveal: CGFloat = 0
    let showsDelivery: Bool
    /// Neighbouring bubbles from the same side and day; their facing corners tighten.
    var joinsPrevious = false
    var joinsNext = false
    /// How the page does what can be done about a message. Whether it can be done depends on the message.
    var onRetry: (() -> Void)?
    var onEdit: (() -> Void)?
    var onDiscard: (() -> Void)?
    @State private var bubbleSize = CGSize.zero
    @State private var statusHeight: CGFloat = 0
    /// The web address that was tapped.
    @State private var askedLink: ModemDeckMessageLink?

    private var retry: (() -> Void)? { entry.canBeSentAgain && controller.isOnline ? onRetry : nil }
    private var edit: (() -> Void)? { entry.canBeTakenBack ? onEdit : nil }
    private var discard: (() -> Void)? { entry.canBeTakenBack ? onDiscard : nil }

    private var bubbleShape: UnevenRoundedRectangle {
        let tight: CGFloat = 6
        let round: CGFloat = 18
        return entry.incoming
            ? UnevenRoundedRectangle(
                topLeadingRadius: joinsPrevious ? tight : round, bottomLeadingRadius: joinsNext ? tight : round,
                bottomTrailingRadius: round, topTrailingRadius: round, style: .circular
            )
            : UnevenRoundedRectangle(
                topLeadingRadius: round, bottomLeadingRadius: round,
                bottomTrailingRadius: joinsNext ? tight : round, topTrailingRadius: joinsPrevious ? tight : round,
                style: .circular
            )
    }

    private var unsettled: Bool { entry.canBeTakenBack }

    private var status: String? {
        guard let delivery = entry.delivery, showsDelivery || unsettled || delivery == .sending else { return nil }
        let state = controller.deliveryText(delivery)
        guard unsettled, retry != nil else { return state }
        return state + " · " + (delivery == .possiblySent
            ? controller.text("轻点再发一条", "Tap to Send Again")
            : controller.text("轻点重试", "Tap to Retry"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            message
            if let code = entry.code { ModemDeckCopyCodeButton(code: code, controller: controller) }
        }
    }

    private var message: some View {
        ZStack(alignment: .trailing) {
            Text(controller.timeOfDayText(entry.timestamp))
                .font(.caption2.monospacedDigit())
                .foregroundColor(.mdFaint)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(width: ModemDeckLayout.messageTimeRoom, alignment: .leading)
                .padding(.trailing, -ModemDeckSpacing.xs)
                .opacity(min(timestampReveal / 24, 1))
                .accessibilityHidden(true)

            HStack(spacing: 0) {
                if !entry.incoming { Spacer(minLength: ModemDeckLayout.messageTimeRoom) }
                VStack(alignment: entry.incoming ? .leading : .trailing, spacing: Self.spacing) {
                    text
                        .font(.body)
                        .italic(entry.content.isEmpty)
                        .foregroundColor(entry.incoming ? (entry.content.isEmpty ? .mdMuted : .mdText) : .mdOnAccent)
                        .textSelection(.enabled)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .background(entry.incoming ? Color.mdSurface : Color.mdAccent)
                        .clipShape(bubbleShape)
                        .contentShape(.contextMenuPreview, bubbleShape)
                        // The line below is too small to hit, so the lower edge of the bubble counts as well.
                        // Inside the menu, this leaves a long press there to the menu. A web address there is opened instead.
                        .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                            let below = Self.spacing + statusHeight + Self.gap
                            if tap.location.y > bubbleSize.height + below - ModemDeckLayout.controlHitSize { retry?() }
                        }, isEnabled: retry != nil && entry.links.isEmpty)
                        // Only the bubble opens the menu: a full-width long-press target
                        // claimed any back swipe that started with a brief pause.
                        .modemDeckCopyMenu([
                            ModemDeckCopyItem(label: entry.code.map(controller.copyCodeText) ?? "", value: entry.code ?? ""),
                            ModemDeckCopyItem(
                                label: controller.text("复制短信", "Copy Message"),
                                value: entry.content
                            )
                        ], actions: actions)
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { bubbleSize = $0 }
                    if let status { statusLine(status) }
                }
                if entry.incoming { Spacer(minLength: ModemDeckLayout.messageTimeRoom) }
            }
            .frame(maxWidth: .infinity)
            .offset(x: entry.incoming ? 0 : -timestampReveal)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([
            entry.incoming
                ? controller.text("收到", "Received")
                : controller.text("发出", "Sent"),
            controller.messageText(entry.content),
            controller.dateText(entry.timestamp),
            status
        ].compactMap { $0 }.joined(separator: ", "))
        .accessibilityActions {
            ForEach(entry.destinations, id: \.url) { link in
                Button(controller.text("打开 \(link.host)", "Open \(link.host)")) { askedLink = link }
            }
            ForEach(actions) { action in Button(action.title, action: action.perform) }
        }
    }

    @ViewBuilder private var text: some View {
        if entry.links.isEmpty {
            Text(controller.messageText(entry.content))
        } else {
            Text(entry.linkedContent.modemDeckUnderlinedLinks())
                .tint(entry.incoming ? .mdAccent : .mdOnAccent)
                .environment(\.openURL, OpenURLAction { url in
                    askedLink = entry.links.first { URL(string: $0.url) == url }
                    return .handled
                })
                .modifier(ModemDeckLinkPrompt(link: $askedLink, controller: controller))
        }
    }

    @ViewBuilder private func statusLine(_ status: String) -> some View {
        let label = Label(status, systemImage: unsettled ? "exclamationmark.circle.fill" : "checkmark")
            .font(unsettled ? .caption2.weight(.semibold) : .caption2)
            .foregroundColor(unsettled ? .mdDanger : .mdFaint)
        if entry.delivery == .sending {
            label.labelStyle(.titleOnly)
        } else if let retry {
            Button(action: retry) {
                label
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { statusHeight = $0 }
                    // As wide as the bubble, and down to the next message.
                    .frame(minWidth: bubbleSize.width, alignment: .trailing)
                    .padding(.top, Self.spacing).padding(.bottom, Self.gap)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, -Self.spacing).padding(.bottom, -Self.gap)
            .accessibilityIdentifier("message-retry")
        } else {
            label
        }
    }

    private var actions: [ModemDeckContextAction] {
        [
            retry.map { ModemDeckContextAction(title: controller.text("重新发送", "Try Again"), icon: "arrow.clockwise", perform: $0) },
            edit.map { ModemDeckContextAction(title: controller.text("编辑", "Edit"), icon: "pencil", perform: $0) },
            discard.map { ModemDeckContextAction(title: controller.text("删除", "Delete"), icon: "trash", destructive: true, perform: $0) }
        ].compactMap { $0 }
    }
}

private extension AttributedString {
    /// On a bubble of a message that was sent, a link has the color of the text around it.
    func modemDeckUnderlinedLinks() -> AttributedString {
        var text = self
        for (link, range) in runs[\.link] where link != nil { text[range].underlineStyle = .single }
        return text
    }
}

/// Before a web address is opened, this says to which domain it really leads. What is written in the message may look
/// like another one.
private struct ModemDeckLinkPrompt: ViewModifier {
    @Binding var link: ModemDeckMessageLink?
    @ObservedObject var controller: ModemDeckSessionController

    func body(content: Content) -> some View {
        content.alert(
            link?.host ?? "", isPresented: Binding(get: { link != nil }, set: { if !$0 { link = nil } }), presenting: link
        ) { link in
            Button(controller.text("打开", "Open")) {
                if let url = URL(string: link.url) { UIApplication.shared.open(url) }
            }
            Button(controller.text("复制链接", "Copy Link")) { UIPasteboard.general.string = link.url }
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
        } message: { link in
            Text(link.url)
        }
    }
}

/// Copies the one-time code of the message above it, and nothing else of it.
private struct ModemDeckCopyCodeButton: View {
    let code: String
    @ObservedObject var controller: ModemDeckSessionController
    /// Counts the taps. Each one says for two seconds that the code was copied.
    @State private var taps = 0
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = code
            taps += 1
        } label: {
            // Both are laid out, so that the button stays as wide as it is.
            ZStack {
                label(controller.text("复制 \(code)", "Copy \(code)"), icon: "doc.on.doc").opacity(copied ? 0 : 1)
                label(done, icon: "checkmark").opacity(copied ? 1 : 0)
            }
            .font(.footnote.weight(.semibold))
            .foregroundColor(.mdAccentStrong)
            .padding(.horizontal, ModemDeckSpacing.sm)
            .padding(.vertical, 6)
            .background(Color.mdAccentSoft)
            .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.medium))
            // Drawn smaller than a finger needs, it is also touched above and below.
            .padding(.vertical, ModemDeckSpacing.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? done : controller.copyCodeText(code))
        .task(id: taps) {
            guard taps > 0 else { return }
            copied = true
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = false }
        }
    }

    private var done: String { controller.text("已复制", "Copied") }

    private func label(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon).multilineTextAlignment(.leading)
    }
}

private extension ModemDeckSessionController {
    func copyCodeText(_ code: String) -> String { text("复制验证码 \(code)", "Copy Code \(code)") }
}
