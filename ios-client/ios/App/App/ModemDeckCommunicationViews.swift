import SwiftUI
import UIKit

struct ModemDeckContactsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @StateObject private var store: ModemDeckContactsStore
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace
    @Environment(\.modemDeckNavigate) private var navigate
    @State private var query = ""
    @State private var selecting = false
    @State private var selectedIDs = Set<String>()
    @EnvironmentObject private var sectionSelection: ModemDeckSectionSelection
    private var selectedContactID: String? {
        get {
            if case .contact(let id) = sectionSelection.route { return id }
            return nil
        }
        nonmutating set { sectionSelection.route = newValue.map(ModemDeckRoute.contact) }
    }
    @State private var editorOpen = false
    @State private var editingContact: ModemDeckContact?
    @State private var batchBusy = false
    @State private var confirmBatchDelete = false

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        _store = StateObject(wrappedValue: controller.contactsStore)
    }

    private var filteredContacts: [ModemDeckContact] {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return store.contacts }
        return store.contacts.filter { contact in
            contact.displayName.localizedCaseInsensitiveContains(normalized) ||
                contact.phones.contains { $0.displayNumber.localizedCaseInsensitiveContains(normalized) }
        }
    }

    private var selectedContact: ModemDeckContact? {
        guard let id = selectedContactID else { return nil }
        return store.contacts.first(where: { $0.id == id })
    }

    private var selectedContacts: [ModemDeckContact] {
        filteredContacts.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        Group {
            if usesSplitWorkspace {
                ModemDeckSplitColumns(controller: controller, detailID: selectedContactID) {
                    contactList
                } detail: {
                    contactDetail
                }
            } else {
                contactList
            }
        }
        .background(Color.mdBackground)
        .overlay(alignment: .bottom) {
            ModemDeckInlineError(message: store.errorMessage)
                .padding(.horizontal, ModemDeckSpacing.md)
        }
        .task { await store.load() }
        .onChange(of: filteredContacts.map(\.id)) { visibleIDs in
            guard selecting else { return }
            selectedIDs.formIntersection(Set(visibleIDs))
        }
        .sheet(isPresented: $editorOpen) {
            ModemDeckContactEditor(
                controller: controller,
                contact: editingContact
            ) { saved in
                store.upsert(saved)
                selectedContactID = saved.id
            }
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
                               disabled: !controller.isOnline) {
                    editingContact = nil
                    editorOpen = true
                }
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
    }

    private func contactListRow(_ contact: ModemDeckContact) -> some View {
        ModemDeckListRow(
            controller: controller, selecting: selecting,
            selected: selecting ? selectedIDs.contains(contact.id) : usesSplitWorkspace && selectedContactID == contact.id,
            enabled: !batchBusy, favorite: contact.favorite,
            accessibilityID: "contact-\(contact.id)",
            deleteMessage: controller.text("将永久删除此联系人。", "This permanently deletes this contact."),
            open: {
                if selecting {
                    if !selectedIDs.insert(contact.id).inserted { selectedIDs.remove(contact.id) }
                } else if usesSplitWorkspace {
                    selectedContactID = contact.id
                } else { navigate(.contact(contact.id)) }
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
                onDeleted: { id in
                    store.remove(ids: [id])
                    selectedContactID = nil
                }
            )
            .id(contact.id)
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
                if let selectedContactID, deletedIDs.contains(selectedContactID) {
                    self.selectedContactID = nil
                }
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
            VStack(alignment: .leading, spacing: 4) {
                ModemDeckRowTitleLine {
                    Text(contact.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.mdText)
                } trailing: {
                    EmptyView()
                }
                Text(contact.primaryPhone?.displayNumber ?? "")
                    .font(.footnote)
                    .foregroundColor(.mdMuted)
                    .lineLimit(1)
            }
            Spacer()
            if contact.favorite {
                Image(systemName: "star.fill")
                    .font(.system(size: 15))
                    .foregroundColor(.mdFavorite)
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
    @State private var displayedContact: ModemDeckContact
    @State private var editorOpen = false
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

    private var defaultLine: ModemDeckLine? {
        let id = displayedContact.preferredLineId ?? controller.bootstrap?.lineSettings.defaultLineId
        return controller.voiceDialLine(preferredID: id)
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
                                    startCall(to: phone.displayNumber)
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
                                .disabled(defaultLine == nil || callController.busy || !controller.isOnline)

                                NavigationLink {
                                    ModemDeckDirectMessageView(
                                        number: phone.displayNumber,
                                        displayName: displayedContact.displayName,
                                        avatarSource: displayedContact.avatar,
                                        contactBound: true,
                                        controller: controller,
                                        preferredLineID: displayedContact.preferredLineId
                                    )
                                } label: {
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
        .modemDeckInteractiveBack(showsBackButton)
        .onChange(of: contact) { displayedContact = $0 }
        .sheet(isPresented: $editorOpen) {
            ModemDeckContactEditor(
                controller: controller,
                contact: displayedContact
            ) { saved in
                displayedContact = saved
                controller.contactsStore.upsert(saved)
                onChanged(saved)
            }
        }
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
            ) { editorOpen = true },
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
        guard controller.isOnline, let line = defaultLine else { return }
        Task {
            await controller.callController.start(
                lineID: line.id,
                number: number,
                displayName: displayedContact.displayName,
                recording: nil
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

private struct ModemDeckContactPhoneEditorDraft: Identifiable {
    let id = UUID()
    var serverID: String?
    var label: String
    var number: String
    var region: String
    var primary: Bool
}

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

    init(
        controller: ModemDeckSessionController,
        contact: ModemDeckContact?,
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
        _phones = State(initialValue: contact?.phones.map {
            ModemDeckContactPhoneEditorDraft(
                serverID: $0.id,
                label: $0.label,
                number: $0.displayNumber,
                region: $0.region ?? "",
                primary: $0.primary
            )
        } ?? [
            ModemDeckContactPhoneEditorDraft(
                serverID: nil,
                label: "mobile",
                number: "",
                region: "",
                primary: true
            )
        ])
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
            Form {
                Section {
                    TextField(controller.text("姓名", "Name"), text: $name)
                        .textContentType(.name)
                        .font(.body.weight(.semibold))
                    Toggle(isOn: $favorite) {
                        Label(controller.text("收藏", "Favorite"), systemImage: favorite ? "star.fill" : "star")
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

                Section {
                    TextField(controller.text("头像图片链接（可选）", "Avatar image link (optional)"), text: $avatar)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                } header: {
                    Text(controller.text("头像", "Avatar"))
                }

                if !errorMessage.isEmpty {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.circle.fill")
                            .foregroundColor(.mdDanger)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.mdBackground)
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
        .tint(.mdAccent)
        .interactiveDismissDisabled(saving)
    }

    private func phoneEditor(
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
                .frame(maxWidth: 52)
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
            region: "",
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

    private func save() {
        guard valid, !saving else { return }
        saving = true
        errorMessage = ""
        let input = ModemDeckContactDraft(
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
                errorMessage = error.localizedDescription
            }
            saving = false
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
    let displayName: String
    var avatarSource: String? = nil
    var contactBound = false
    @ObservedObject var controller: ModemDeckSessionController
    var preferredLineID: String? = nil
    @ObservedObject private var messagesStore: ModemDeckMessagesStore
    @ObservedObject private var pendingSends: ModemDeckMessageOutbox
    @Environment(\.presentationMode) private var presentationMode

    @State private var content = ""
    @State private var sending = false
    @State private var thread: ModemDeckMessageThread?
    @State private var sentMessages: [ModemDeckMessage] = []

    init(
        number: String,
        displayName: String,
        avatarSource: String? = nil,
        contactBound: Bool = false,
        controller: ModemDeckSessionController,
        preferredLineID: String? = nil
    ) {
        self.number = number
        self.displayName = displayName
        self.avatarSource = avatarSource
        self.contactBound = contactBound
        self.controller = controller
        self.preferredLineID = preferredLineID
        _messagesStore = ObservedObject(wrappedValue: controller.messagesStore)
        _pendingSends = ObservedObject(wrappedValue: controller.messagesStore.pendingSends)
    }

    private var defaultLine: ModemDeckLine? {
        let id = preferredLineID ?? controller.bootstrap?.lineSettings.defaultLineId
        guard controller.bootstrap?.capabilities.message == true else { return nil }
        let lines = controller.bootstrap?.lines.filter { $0.capabilities?.message == true } ?? []
        return lines.first(where: { $0.id == id }) ?? lines.first
    }

    var body: some View {
        if let thread {
            // An existing or newly created thread replaces the composer so history and delivery are visible.
            ModemDeckConversationView(
                thread: thread,
                controller: controller,
                contact: messagesStore.contacts.modemDeckContact(id: thread.contactId, number: thread.peer),
                onChanged: { Task { await messagesStore.load() } }
            )
        } else {
            composeView
        }
    }

    private var composeView: some View {
        VStack(spacing: 0) {
            ModemDeckIdentityHeader(
                title: displayName,
                subtitle: number,
                avatarSource: avatarSource,
                channel: .message,
                contactBound: contactBound,
                backTitle: controller.text("返回", "Back"),
                moreActionsTitle: controller.text("更多操作", "More actions"),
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
                VStack(spacing: 8) {
                    ForEach(sentMessages) { message in
                        ModemDeckMessageBubble(
                            message: message,
                            controller: controller,
                            timestampReveal: 0,
                            showsDeliveryStatus: true
                        )
                    }
                    // Unconfirmed sends to this number, including ones from before a relaunch.
                    ForEach(unconfirmed) { outgoing in
                        ModemDeckOutgoingBubble(
                            outgoing: outgoing,
                            controller: controller,
                            retry: { deliver(outgoing.content, attempt: outgoing.id, lineID: outgoing.lineID) },
                            edit: {
                                pendingSends.discard(outgoing.id)
                                if content.isEmpty { content = outgoing.content }
                            },
                            discard: { pendingSends.discard(outgoing.id) }
                        )
                    }
                }
                .padding(.horizontal, ModemDeckSpacing.md)
                .padding(.vertical, ModemDeckSpacing.md)
            }
            if let line = defaultLine, !modemDeckOneWaySender(number) {
                HStack(spacing: 6) {
                    Text(controller.text("发送线路", "Sending from"))
                        .font(.caption)
                        .foregroundColor(.mdMuted)
                    ModemDeckLineTag(line: line)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, ModemDeckSpacing.md)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .background(Color.mdSurface)
                .overlay(alignment: .top) { Rectangle().fill(Color.mdBorder).frame(height: 1) }
            }
            // The same rule as a conversation: a name instead of a number cannot be written to.
            if modemDeckOneWaySender(number) {
                ModemDeckOneWaySenderNotice(controller: controller)
            } else {
                composer
            }
        }
        .background(Color.mdBackground)
        .modemDeckInteractiveBack()
        .modemDeckImmersiveScreen()
        .task {
            if messagesStore.threads.isEmpty { await messagesStore.load() }
            resolveExistingThread()
        }
        .onChange(of: messagesStore.threads.map(\.id)) { _ in resolveExistingThread() }
    }

    private func resolveExistingThread() {
        // Never swap screens under an in-progress draft.
        guard thread == nil, !sending,
              content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let line = defaultLine else { return }
        thread = messagesStore.threads.modemDeckThread(lineID: line.id, number: number)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField(
                controller.text("短信内容", "Message"),
                text: $content,
                axis: .vertical
            )
                .lineLimit(1...5)
                .padding(.horizontal, ModemDeckSpacing.sm)
                .frame(minHeight: ModemDeckLayout.detailActionHeight)
                .background(Color.mdSurfaceHover)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            Button { send() } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 32))
                    .foregroundColor(.mdAccent)
            }
            .disabled(
                content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    sending || defaultLine == nil || !controller.isOnline
            )
        }
        .padding(ModemDeckSpacing.sm)
        .background(Color.mdSurface)
        .overlay(alignment: .top) { Rectangle().fill(Color.mdBorder).frame(height: 1) }
    }

    private var unconfirmed: [ModemDeckOutgoingMessage] {
        guard let line = defaultLine else { return [] }
        return pendingSends.messages(lineID: line.id, peer: number)
    }

    private func send() {
        guard controller.isOnline, !sending, let line = defaultLine else { return }
        let message = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        // The text moves into a sending bubble at once, as in a conversation; a failure
        // stays on that bubble with retry.
        content = ""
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
                let target = messagesStore.threads.modemDeckThread(lineID: sent.lineId, number: sent.peer) ??
                    messagesStore.threads.modemDeckThread(lineID: lineID, number: number)
                if let target {
                    // The editor is replaced by the conversation: carry over anything typed
                    // while the list refreshed so it is not lost.
                    let draft = messagesStore.draft(for: target.id)
                    let handedOff = modemDeckHandOffDirectDraft(typed: content, conversationDraft: draft.text)
                    if handedOff != draft.text { draft.text = handedOff }
                    content = ""
                    thread = target
                }
            } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            }
            sending = false
        }
    }
}

struct ModemDeckNewMessageView: View {
    @ObservedObject var controller: ModemDeckSessionController
    let onSent: () -> Void
    @Environment(\.presentationMode) private var presentationMode
    @State private var selectedLineID = ""
    @State private var recipient: String
    @State private var content = ""
    @State private var sendAttempt = ModemDeckOutgoingMessage.newAttempt()

    init(controller: ModemDeckSessionController, recipient: String = "", onSent: @escaping () -> Void) {
        self.controller = controller
        self.onSent = onSent
        _recipient = State(initialValue: recipient)
    }
    @State private var sending = false
    @State private var errorMessage = ""

    private var lines: [ModemDeckLine] {
        guard controller.bootstrap?.capabilities.message == true else { return [] }
        return controller.bootstrap?.lines.filter { $0.capabilities?.message == true } ?? []
    }

    private var selectedLine: ModemDeckLine? { lines.first { $0.id == selectedLineID } }

    private var valid: Bool {
        selectedLine != nil &&
            !recipient.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
                    composeField(controller.text("发送线路", "Send From")) {
                        Picker("", selection: $selectedLineID) {
                            ForEach(lines) { line in
                                Text(line.displayName).tag(line.id)
                            }
                            if selectedLine == nil, let line = controller.bootstrap?.catalogLine(id: selectedLineID) {
                                Text(controller.text("\(line.displayName)（暂不可用）", "\(line.displayName) (unavailable)"))
                                    .tag(line.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(.mdAccent)
                    }

                    composeField(controller.text("收件人", "To")) {
                        TextField(controller.text("电话号码", "Phone number"), text: $recipient)
                            .keyboardType(.phonePad)
                            .textContentType(.telephoneNumber)
                    }

                    VStack(alignment: .leading, spacing: 7) {
                        Text(controller.text("短信内容", "Message"))
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.mdMuted)
                        TextEditor(text: $content)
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

                    if !errorMessage.isEmpty {
                        ModemDeckInlineError(message: errorMessage)
                    }
                }
                .frame(maxWidth: 680)
                .padding(18)
                .frame(maxWidth: .infinity)
            }
            .background(Color.mdBackground)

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
            .frame(maxWidth: .infinity)
            .padding(14)
            .background(Color.mdSurface)
            .overlay(alignment: .top) { Rectangle().fill(Color.mdBorder).frame(height: 1) }
            .disabled(!valid || sending || !controller.isOnline)
        }
        .onAppear { chooseLine() }
        .onChange(of: lines.map(\.id)) { _ in chooseLine() }
        // An edited draft is a new message; an unedited one is a retry.
        // Another line, recipient or text is another SMS; an unchanged form is a retry.
        .onChange(of: [selectedLineID, recipient, content]) { _ in
            sendAttempt = ModemDeckOutgoingMessage.newAttempt()
        }
        .interactiveDismissDisabled(sending)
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

    /// The message keeps its line, also while that cannot be used: it would go out from another SIM.
    private func chooseLine() {
        guard controller.bootstrap?.catalogLine(id: selectedLineID) == nil else { return }
        let defaultID = controller.bootstrap?.lineSettings.defaultLineId ?? ""
        selectedLineID = lines.contains(where: { $0.id == defaultID }) ? defaultID : (lines.first?.id ?? "")
    }

    private func send() {
        guard controller.isOnline, let line = selectedLine, valid, !sending else { return }
        let number = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let attempt = sendAttempt
        sending = true
        errorMessage = ""
        Task {
            do {
                _ = try await controller.messagesStore.pendingSends.deliver(lineID: line.id, to: number, content: message, attempt: attempt)
                Task { await controller.messagesStore.load() }
                onSent()
                presentationMode.wrappedValue.dismiss()
            } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                // This form keeps a refused message for correction. One that may have gone
                // out stays recorded, and shows in its conversation until it is settled.
                if !controller.api.sendOutcomeUnknown(error) {
                    controller.messagesStore.pendingSends.discard(attempt)
                }
                errorMessage = error.localizedDescription
                sending = false
            }
        }
    }
}

struct ModemDeckMessagesView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @StateObject private var store: ModemDeckMessagesStore
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace
    @Environment(\.modemDeckNavigate) private var navigate
    @Environment(\.modemDeckShortScene) private var shortScene
    @State private var query = ""
    @State private var statusFilter = "all"
    @State private var lineFilter = ""
    @State private var favoriteOnly = false
    @State private var selecting = false
    @State private var selectedIDs = Set<String>()
    @EnvironmentObject private var sectionSelection: ModemDeckSectionSelection
    private var selectedThreadID: String? {
        get {
            if case .message(let id) = sectionSelection.route { return id }
            return nil
        }
        nonmutating set { sectionSelection.route = newValue.map(ModemDeckRoute.message) }
    }
    @State private var composeOpen = false
    @State private var composeRecipient = ""
    @State private var batchBusy = false
    @State private var confirmBatchDelete = false

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        _store = StateObject(wrappedValue: controller.messagesStore)
    }

    private var filteredThreads: [ModemDeckMessageThread] {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.threads.filter { thread in
            let unread = thread.unreadCount > 0 || thread.markedUnread
            let matchesQuery = normalized.isEmpty ||
                displayName(for: thread).localizedCaseInsensitiveContains(normalized) ||
                thread.peer.localizedCaseInsensitiveContains(normalized) ||
                (thread.lastContent?.localizedCaseInsensitiveContains(normalized) == true)
            let matchesStatus = statusFilter == "all" ||
                (statusFilter == "unread" && unread) ||
                (statusFilter == "read" && !unread)
            return matchesQuery && matchesStatus &&
                (lineFilter.isEmpty || thread.lineId == lineFilter) &&
                (!favoriteOnly || thread.favorite)
        }
    }

    private var selectedThread: ModemDeckMessageThread? {
        guard let id = selectedThreadID else { return nil }
        return store.threads.first(where: { $0.id == id })
    }

    private var selectedThreads: [ModemDeckMessageThread] {
        filteredThreads.filter { selectedIDs.contains($0.id) }
    }

    private func contact(for thread: ModemDeckMessageThread) -> ModemDeckContact? {
        store.contacts.modemDeckContact(id: thread.contactId, number: thread.peer)
    }

    private func displayName(for thread: ModemDeckMessageThread) -> String {
        contact(for: thread)?.displayName ?? thread.displayName
    }

    var body: some View {
        Group {
            if usesSplitWorkspace {
                ModemDeckSplitColumns(controller: controller, detailID: selectedThreadID) {
                    messageList
                } detail: {
                    conversationDetail
                }
            } else {
                messageList
            }
        }
        .background(Color.mdBackground)
        .overlay(alignment: .bottom) {
            ModemDeckInlineError(message: store.errorMessage)
                .padding(.horizontal, ModemDeckSpacing.md)
        }
        .task {
            // A cold launch from a contact card asks before this view exists.
            applyRequestedCompose()
            await store.load()
            applyRequestedThread()
        }
        .onChange(of: controller.requestedMessageThreadKey) { _ in
            applyRequestedThread()
        }
        .onChange(of: store.threads.map(\.id)) { _ in
            applyRequestedThread()
        }
        .onChange(of: filteredThreads.map(\.id)) { visibleIDs in
            guard selecting else { return }
            selectedIDs.formIntersection(Set(visibleIDs))
        }
        .onChange(of: controller.requestedComposeRecipient) { _ in
            applyRequestedCompose()
        }
        .sheet(isPresented: $composeOpen, onDismiss: { composeRecipient = "" }) {
            ModemDeckNewMessageView(controller: controller, recipient: composeRecipient) {
                Task { await store.load() }
            }
        }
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
    }

    /// Each system request opens New Message once, with the number filled in.
    private func applyRequestedCompose() {
        guard let number = controller.requestedComposeRecipient, !composeOpen else { return }
        composeRecipient = number
        composeOpen = true
        controller.acceptRequestedCompose()
    }

    private func applyRequestedThread() {
        guard let key = controller.requestedMessageThreadKey,
              let thread = store.threads.first(where: { $0.key == key }) else {
            return
        }
        // A pushed route, unlike a one-off destination, survives the layout changing.
        if usesSplitWorkspace {
            selectedThreadID = thread.id
        } else {
            navigate(.message(thread.id))
        }
        controller.acceptRequestedMessage(threadKey: key)
    }

    private var messageList: some View {
        VStack(spacing: 0) {
            ModemDeckCollectionHeader(
                controller: controller, title: controller.text("短信", "Messages"), query: $query, selecting: selecting,
                primary: .init(icon: "square.and.pencil", title: controller.text("新建短信", "New Message"),
                               disabled: !controller.isOnline) { composeOpen = true }
            ) {
                // Short scenes cannot spare a filter row, so the filters join the bar.
                if shortScene { filtersMenu }
                Button(action: markAllMessagesRead) {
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
    }

    @ViewBuilder
    private var conversationDetail: some View {
        if let thread = selectedThread {
            ModemDeckConversationView(
                thread: thread,
                controller: controller,
                contact: contact(for: thread),
                showsBackButton: false,
                onChanged: reloadThreads,
                onDeleted: handleDeletedThread
            )
            .id(thread.id)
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
        if store.loading && store.threads.isEmpty {
            ProgressView(controller.text("正在载入短信…", "Loading messages…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !store.errorMessage.isEmpty && store.threads.isEmpty {
            ModemDeckLoadErrorState(
                controller: controller,
                detail: store.errorMessage
            ) {
                Task { await store.load() }
            }
        } else if filteredThreads.isEmpty {
            ScrollView {
                ModemDeckStateView(
                    icon: query.isEmpty ? "message" : "magnifyingglass",
                    title: store.threads.isEmpty
                        ? controller.text("还没有短信", "No Messages Yet")
                        : controller.text("没有匹配结果", "No Matches"),
                    detail: store.threads.isEmpty
                        ? controller.text("收到或发出短信后会显示在这里。", "Sent and received messages appear here.")
                        : controller.text("请调整搜索或筛选条件。", "Adjust the search or filters.")
                )
            }
            .refreshable { await store.load() }
        } else {
            List {
                ForEach(filteredThreads) { thread in
                    threadListRow(thread)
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

    private func threadListRow(_ thread: ModemDeckMessageThread) -> some View {
        let unread = thread.unreadCount > 0 || thread.markedUnread
        return ModemDeckListRow(
            controller: controller, selecting: selecting,
            selected: selecting ? selectedIDs.contains(thread.id) : usesSplitWorkspace && selectedThreadID == thread.id,
            enabled: !batchBusy, unread: unread, favorite: thread.favorite,
            accessibilityID: "message-\(thread.id)",
            deleteMessage: controller.text("该对话中的全部短信将被永久删除。", "All messages in this conversation will be permanently deleted."),
            open: {
                if selecting {
                    if !selectedIDs.insert(thread.id).inserted { selectedIDs.remove(thread.id) }
                } else if usesSplitWorkspace {
                    selectedThreadID = thread.id
                } else { navigate(.message(thread.id)) }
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
            totalCount: filteredThreads.count,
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
        selectedIDs.modemDeckToggleAll(filteredThreads.map(\.id))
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
                if action == .delete {
                    if let id = selectedThreadID, selectedIDs.contains(id) {
                        selectedThreadID = nil
                    }
                    endMessageSelection()
                }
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
        if selectedThreadID == id { selectedThreadID = nil }
        selectedIDs.remove(id)
        reloadThreads()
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

    private var line: ModemDeckLine? {
        controller.bootstrap?.catalogLine(id: thread.lineId)
    }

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
            VStack(alignment: .leading, spacing: 4) {
                ModemDeckRowTitleLine {
                    Text(displayName)
                        .font(.subheadline.weight(unread ? .semibold : .regular))
                        .foregroundColor(.mdText)
                } trailing: {
                    Text(rowsShowTimeOnly
                        ? controller.timeOfDayText(thread.lastTimestamp)
                        : controller.compactDateText(thread.lastTimestamp))
                        .font(.caption)
                        .foregroundColor(.mdFaint)
                        .monospacedDigit()
                }
                HStack(spacing: 7) {
                    if let line, (controller.bootstrap?.lineCatalog.count ?? 0) > 1 {
                        ModemDeckLineTag(line: line, compact: true)
                            .font(.caption.weight(.medium))
                            .foregroundColor(.mdMuted)
                    }
                    Text(controller.messageText(thread.lastContent))
                        .font(.footnote.weight(unread ? .medium : .regular))
                        .foregroundColor(.mdMuted)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if thread.favorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: 12))
                            .foregroundColor(.mdFavorite)
                    }
                }
            }
        }
        .padding(.horizontal, ModemDeckLayout.listHorizontalPadding)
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
    @ViewBuilder func modemDeckConversationAnchor(_ anchor: UnitPoint) -> some View {
        if #available(iOS 18.0, *) {
            defaultScrollAnchor(anchor, for: .initialOffset)
        } else if #available(iOS 17.0, *) {
            defaultScrollAnchor(anchor)
        } else {
            self
        }
    }

    /// Focusing the composer means replying, so once the keyboard is up the newest message sits
    /// just above it, as in Messages. iOS 18 also anchors composer growth to the bottom natively.
    func modemDeckKeepsBottomOnResize(composerFocused: Bool, scrollToBottom: @escaping () -> Void) -> some View {
        modemDeckBottomSizeAnchor()
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                if composerFocused { scrollToBottom() }
            }
    }

    @ViewBuilder func modemDeckBottomSizeAnchor() -> some View {
        if #available(iOS 18.0, *) {
            defaultScrollAnchor(.bottom, for: .sizeChanges)
        } else {
            self
        }
    }

    @ViewBuilder func modemDeckTimestampReveal<Legacy: Gesture>(
        offset: Binding<CGFloat>,
        fallback: Legacy
    ) -> some View {
        if #available(iOS 18.0, *) {
            gesture(ModemDeckTimestampPan(offset: offset))
        } else {
            simultaneousGesture(fallback)
        }
    }
}

@available(iOS 18.0, *)
private struct ModemDeckTimestampPan: UIGestureRecognizerRepresentable {
    @Binding var offset: CGFloat

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let movement = ModemDeckPanDirection.movement(of: pan, in: pan.view)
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
            offset = max(-72, min(0, recognizer.translation(in: recognizer.view).x))
        default:
            offset = 0
        }
    }
}

struct ModemDeckConversationView: View {
    let thread: ModemDeckMessageThread
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var callController: ModemDeckCallController
    let contact: ModemDeckContact?
    let showsBackButton: Bool
    let onChanged: () -> Void
    let onDeleted: (String) -> Void
    @StateObject private var store: ModemDeckConversationStore
    @Environment(\.presentationMode) private var presentationMode
    @GestureState private var timestampDrag: CGFloat = 0
    @State private var timestampPan: CGFloat = 0
    @StateObject private var draft: ModemDeckMessageDraft
    @State private var favorite: Bool
    @State private var unread: Bool
    @State private var mutationBusy = false
    @State private var mutationError = ""
    @State private var confirmDelete = false
    @State private var initialPositionStarted = false
    @State private var initialViewportReady = false
    @State private var initialReadAcknowledgementScheduled = false
    @State private var initialLoadFinished = false
    @State private var bottomVisible = false
    @State private var readAcknowledgementBusy = false
    @State private var scrollToBottomRequest = 0
    @FocusState private var composerFocused: Bool
    @State private var hasNewMessagesBelow = false
    @State private var acknowledgedThroughID: Int64 = 0
    @State private var unreadDividerMessageID: Int64?

    init(
        thread: ModemDeckMessageThread,
        controller: ModemDeckSessionController,
        contact: ModemDeckContact? = nil,
        showsBackButton: Bool = true,
        onChanged: @escaping () -> Void = {},
        onDeleted: @escaping (String) -> Void = { _ in }
    ) {
        self.thread = thread
        self.controller = controller
        _callController = ObservedObject(wrappedValue: controller.callController)
        self.contact = contact
        self.showsBackButton = showsBackButton
        self.onChanged = onChanged
        self.onDeleted = onDeleted
        _draft = StateObject(wrappedValue: controller.messagesStore.draft(for: thread.id))
        _store = StateObject(
            wrappedValue: ModemDeckConversationStore(api: controller.api, thread: thread, messagesStore: controller.messagesStore)
        )
        _favorite = State(initialValue: thread.favorite)
        _unread = State(initialValue: thread.unreadCount > 0 || thread.markedUnread)
        _unreadDividerMessageID = State(initialValue: thread.firstUnreadMessageId)
    }

    private var dialLine: ModemDeckLine? {
        controller.voiceDialLine(preferredID: thread.lineId)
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
        guard !store.messages.isEmpty else { return false }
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

            if !canPresentMessages {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            if store.hasMore {
                                Button {
                                    loadOlder(using: proxy)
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
                            if store.messages.isEmpty {
                                ModemDeckStateView(
                                    icon: "message",
                                    title: controller.text("没有短信", "No Messages"),
                                    detail: controller.text("发送第一条短信。", "Send the first message.")
                                )
                            }
                            ForEach(Array(store.messages.enumerated()), id: \.element.id) { index, message in
                                let joinsPrevious = joinsPreviousMessage(at: index)
                                VStack(spacing: 8) {
                                    if showsDateDivider(at: index) {
                                        dateDivider(for: message)
                                    }
                                    if message.id == initialUnreadMessageID {
                                        unreadDivider
                                    }
                                    ModemDeckMessageBubble(
                                        message: message,
                                        controller: controller,
                                        timestampReveal: timestampReveal,
                                        showsDeliveryStatus: message.id == lastOutgoingMessageID ||
                                            message.deliveryStatus?.lowercased() == "failed",
                                        joinsPrevious: joinsPrevious,
                                        joinsNext: joinsPreviousMessage(at: index + 1)
                                    )
                                }
                                // Grouped bubbles sit close; a new speaker or day opens a gap.
                                .padding(.top, index == 0 ? 0 : (joinsPrevious ? 2 : 10))
                                .id(message.id)
                            }
                            ForEach(store.outbox) { outgoing in
                                ModemDeckOutgoingBubble(
                                    outgoing: outgoing,
                                    controller: controller,
                                    retry: { Task { _ = await store.retry(outgoing) } },
                                    edit: {
                                        store.discard(outgoing)
                                        if draft.text.isEmpty { draft.text = outgoing.content }
                                    },
                                    discard: { store.discard(outgoing) }
                                )
                                .padding(.top, 10)
                                .id("outgoing-\(outgoing.id)")
                            }
                            Color.clear
                                .frame(height: 1)
                                .id(conversationBottomID)
                                .onAppear {
                                    bottomVisible = true
                                    if initialViewportReady, store.authoritativeLoadCompleted {
                                        acknowledgeReadIfNeeded()
                                    }
                                }
                                .onDisappear { bottomVisible = false }
                        }
                        .padding(14)
                        // Long lines stay readable on wide screens instead of spanning them.
                        .frame(maxWidth: ModemDeckLayout.readableContentWidth)
                        .frame(maxWidth: .infinity)
                    }
                    .modemDeckConversationAnchor(initialUnreadMessageID == nil ? .bottom : .top)
                    // A lazy stack needs a layout pass to resolve message heights.
                    // Keep its initial offset correction out of the visible UI.
                    .opacity(initialViewportReady || store.messages.isEmpty ? 1 : 0)
                    .accessibilityHidden(!initialViewportReady && !store.messages.isEmpty)
                    .overlay {
                        if !initialViewportReady && !store.messages.isEmpty { ProgressView() }
                    }
                    .background(Color.mdBackground)
                    .modemDeckTimestampReveal(offset: $timestampPan, fallback: timestampRevealGesture)
                    .onAppear {
                        applyInitialPosition(using: proxy)
                    }
                    .onChange(of: store.authoritativeLoadCompleted) { completed in
                        guard completed else { return }
                        applyInitialPosition(using: proxy)
                        acknowledgeInitialSnapshotIfNeeded()
                    }
                    .onChange(of: store.messages.isEmpty) { empty in
                        if !empty { applyInitialPosition(using: proxy) }
                    }
                    .onChange(of: scrollToBottomRequest) { _ in
                        scrollToBottom(using: proxy, animated: true)
                    }
                    // The keyboard and a growing composer shrink the viewport; keep the newest
                    // message pinned above them when the reader was already at the bottom.
                    .modemDeckKeepsBottomOnResize(composerFocused: composerFocused) {
                        scrollToBottomRequest += 1
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if hasNewMessagesBelow {
                            Button {
                                hasNewMessagesBelow = false
                                scrollToBottomRequest += 1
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

            ModemDeckInlineError(message: store.errorMessage)
                .padding(.horizontal, ModemDeckSpacing.md)

            if oneWaySender {
                ModemDeckOneWaySenderNotice(controller: controller)
            } else {
                let canSend = !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                    !store.sending && controller.isOnline
                // Chat-style composer: the send button lives inside the rounded field.
                HStack(alignment: .bottom, spacing: 6) {
                    TextField(
                        controller.text("短信内容", "Message"),
                        text: $draft.text,
                        axis: .vertical
                    )
                        .focused($composerFocused)
                        .lineLimit(1...5)
                        .padding(.leading, 14)
                        .padding(.vertical, 9)
                    Button {
                        let value = draft.text
                        let revision = draft.revision
                        let attempt = draft.sendAttempt
                        // The text moves into a sending bubble at once, as in Messages; a failure
                        // stays on that bubble with retry instead of returning to the composer.
                        draft.clear(ifRevision: revision)
                        scrollToBottomRequest += 1
                        Task {
                            _ = await store.send(value, attempt: attempt)
                            scrollToBottomRequest += 1
                        }
                    } label: {
                        Group {
                            if store.sending {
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
                .background(.bar)
                .overlay(alignment: .top) { ModemDeckHairline() }
            }
        }
        .background(Color.mdBackground)
        .modemDeckInteractiveBack(showsBackButton)
        .modemDeckImmersiveScreen(showsBackButton)
        .task {
            await store.load()
            initialLoadFinished = true
        }
        .onChange(of: thread) { value in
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
                    scrollToBottomRequest += 1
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

    private var conversationBottomID: String {
        "conversation-bottom-\(thread.id)"
    }

    private var initialUnreadMessageID: Int64? {
        guard let id = unreadDividerMessageID, id > 0,
              store.messages.contains(where: { $0.id == id }) else { return nil }
        return id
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

    private var timestampReveal: CGFloat {
        min(max(-min(timestampDrag, timestampPan), 0), 72)
    }

    private var timestampRevealGesture: some Gesture {
        DragGesture(minimumDistance: 14)
            .updating($timestampDrag) { value, state, _ in
                let horizontal = value.translation.width
                let vertical = value.translation.height
                guard horizontal < 0, abs(horizontal) > abs(vertical) * 1.2 else { return }
                state = max(horizontal, -72)
            }
    }

    /// True when the message at `index` continues the previous one: same side, same day, no unread break.
    private func joinsPreviousMessage(at index: Int) -> Bool {
        guard index > 0, index < store.messages.count else { return false }
        let message = store.messages[index]
        let previous = store.messages[index - 1]
        return message.incoming == previous.incoming &&
            !showsDateDivider(at: index) &&
            message.id != initialUnreadMessageID
    }

    private func showsDateDivider(at index: Int) -> Bool {
        guard store.messages.indices.contains(index) else { return false }
        guard index > 0 else { return true }
        return !ModemDeckDateText.sameDay(
            store.messages[index - 1].timestamp,
            store.messages[index].timestamp
        )
    }

    private func dateDivider(for message: ModemDeckMessage) -> some View {
        Text(controller.messageDayText(message.timestamp))
            .font(.caption.weight(.semibold))
            .foregroundColor(.mdMuted)
            .padding(.horizontal, 10)
            .frame(minHeight: ModemDeckLayout.dateChipMinHeight)
            .background(Color.mdDateChip)
            .clipShape(Capsule())
            .padding(.vertical, 7)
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

    private func applyInitialPosition(using proxy: ScrollViewProxy) {
        guard !initialPositionStarted, !store.messages.isEmpty else { return }
        initialPositionStarted = true
        let unreadID = initialUnreadMessageID
        Task { @MainActor in
            await Task.yield()
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if let unreadID {
                    proxy.scrollTo(unreadID, anchor: .top)
                } else {
                    proxy.scrollTo(conversationBottomID, anchor: .bottom)
                }
            }
            await Task.yield()
            withTransaction(transaction) {
                initialViewportReady = true
            }
            acknowledgeInitialSnapshotIfNeeded()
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
            acknowledgeReadIfNeeded(through: snapshotID, force: true)
        }
    }

    private func scrollToBottom(using proxy: ScrollViewProxy, animated: Bool) {
        Task { @MainActor in
            await Task.yield()
            if animated {
                modemDeckAnimated(.easeOut(duration: 0.22)) {
                    proxy.scrollTo(conversationBottomID, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(conversationBottomID, anchor: .bottom)
            }
        }
    }

    private func loadOlder(using proxy: ScrollViewProxy) {
        Task {
            guard let anchor = await store.loadOlder() else { return }
            await Task.yield()
            proxy.scrollTo(anchor, anchor: .top)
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
        [
            ModemDeckHeaderAction(
                id: "call",
                icon: "phone.fill",
                title: controller.text("呼叫", "Call"),
                color: .mdAccent,
                disabled: dialLine == nil || callController.busy || !controller.isOnline,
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
        guard controller.isOnline, let line = dialLine else { return }
        Task {
            await controller.callController.start(
                lineID: line.id,
                number: thread.peer,
                displayName: displayName,
                recording: nil
            )
        }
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

/// An unconfirmed outgoing SMS: faded while sending; when it fails it says so on the bubble and
/// a tap retries, with edit and discard in its menu.
private struct ModemDeckOutgoingBubble: View {
    let outgoing: ModemDeckOutgoingMessage
    @ObservedObject var controller: ModemDeckSessionController
    let retry: () -> Void
    let edit: () -> Void
    let discard: () -> Void

    /// Not in flight: the user decides whether to retry, edit or delete it.
    private var failed: Bool { outgoing.state != .sending }

    private var status: String {
        switch outgoing.state {
        case .sending: return controller.text("发送中…", "Sending…")
        case .failed: return controller.text("未送达 · 轻点重试", "Not Delivered · Tap to Retry")
        case .unconfirmed: return controller.text("未确认送达 · 轻点重试", "Not Confirmed · Tap to Retry")
        case .possiblySent: return controller.text("可能已发出 · 轻点再发一条", "May Have Been Sent · Tap to Send Again")
        }
    }

    var body: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 4) {
                Text(outgoing.content)
                    .font(.body)
                    .foregroundColor(.mdOnAccent)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 9)
                    .background(failed ? Color.mdOutgoingBubbleFailed : Color.mdOutgoingBubble)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .contextMenu {
                        if failed {
                            Button(action: retry) {
                                Label(controller.text("重新发送", "Try Again"), systemImage: "arrow.clockwise")
                            }
                            Button(action: edit) {
                                Label(controller.text("编辑", "Edit"), systemImage: "pencil")
                            }
                        }
                        Button {
                            UIPasteboard.general.string = outgoing.content
                        } label: {
                            Label(controller.text("复制短信", "Copy Message"), systemImage: "doc.on.doc")
                        }
                        if failed {
                            Divider()
                            Button(role: .destructive, action: discard) {
                                Label(controller.text("删除", "Delete"), systemImage: "trash")
                            }
                        }
                    }
                if failed {
                    Button(action: retry) {
                        Label(status, systemImage: "exclamationmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.mdDanger)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("message-retry")
                } else {
                    Text(status)
                        .font(.caption2)
                        .foregroundColor(.mdFaint)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel([
            controller.text("发出", "Sent"),
            outgoing.content,
            status
        ].joined(separator: ", "))
        .accessibilityHint(failed ? failureReason : "")
        .accessibilityAction(named: Text(controller.text("重新发送", "Try Again"))) { if failed { retry() } }
    }

    private var failureReason: String {
        if case .failed(let reason) = outgoing.state { return reason }
        return ""
    }
}

private struct ModemDeckMessageBubble: View {
    let message: ModemDeckMessage
    @ObservedObject var controller: ModemDeckSessionController
    let timestampReveal: CGFloat
    let showsDeliveryStatus: Bool
    /// Neighbouring bubbles from the same side and day; their facing corners tighten.
    var joinsPrevious = false
    var joinsNext = false

    private var bubbleShape: ModemDeckBubbleShape {
        let tight: CGFloat = 6
        let round: CGFloat = 18
        return message.incoming
            ? ModemDeckBubbleShape(
                topLeading: joinsPrevious ? tight : round, topTrailing: round,
                bottomLeading: joinsNext ? tight : round, bottomTrailing: round
            )
            : ModemDeckBubbleShape(
                topLeading: round, topTrailing: joinsPrevious ? tight : round,
                bottomLeading: round, bottomTrailing: joinsNext ? tight : round
            )
    }

    private var deliveryText: String? {
        guard !message.incoming, showsDeliveryStatus else { return nil }
        switch message.deliveryStatus?.lowercased() {
        case "delivered":
            return controller.text("已送达", "Delivered")
        case "submitted":
            return controller.text("已发送", "Sent")
        case "failed":
            return controller.text("发送失败", "Not Delivered")
        default:
            return message.failureCode?.isEmpty == false
                ? controller.text("发送失败", "Not Delivered")
                : nil
        }
    }

    private var deliveryFailed: Bool {
        message.deliveryStatus?.lowercased() == "failed" || message.failureCode?.isEmpty == false
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            Text(controller.messageTimeText(message.timestamp))
                .font(.caption2.monospacedDigit())
                .foregroundColor(.mdFaint)
                .frame(width: ModemDeckLayout.messageTimestampWidth, alignment: .trailing)
                .opacity(min(timestampReveal / 24, 1))
                .accessibilityHidden(true)

            HStack {
                if !message.incoming { Spacer(minLength: 48) }
                VStack(alignment: message.incoming ? .leading : .trailing, spacing: 4) {
                    Text(controller.messageText(message.content))
                        .font(.body)
                        .italic(message.content.isEmpty)
                        .foregroundColor(message.incoming ? (message.content.isEmpty ? .mdMuted : .mdText) : .mdOnAccent)
                        .textSelection(.enabled)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .background(message.incoming ? Color.mdSurface : Color.mdAccent)
                        .clipShape(bubbleShape)
                        .contentShape(.contextMenuPreview, bubbleShape)
                        // Only the bubble opens the menu: a full-width long-press target
                        // claimed any back swipe that started with a brief pause.
                        .modemDeckCopyMenu([
                            ModemDeckCopyItem(
                                label: controller.text("复制短信", "Copy Message"),
                                value: message.content
                            )
                        ])
                    if let deliveryText {
                        Label(deliveryText, systemImage: deliveryFailed ? "exclamationmark.circle" : "checkmark")
                            .font(.caption2)
                            .foregroundColor(deliveryFailed ? .mdDanger : .mdFaint)
                    }
                }
                if message.incoming { Spacer(minLength: 48) }
            }
            .frame(maxWidth: .infinity)
            .background(Color.mdBackground)
            .offset(x: -timestampReveal)
        }
        .frame(maxWidth: .infinity)
        .clipped()
        .accessibilityElement(children: .combine)
        .accessibilityLabel([
            message.incoming
                ? controller.text("收到", "Received")
                : controller.text("发出", "Sent"),
            controller.messageText(message.content),
            controller.dateText(message.timestamp),
            deliveryText
        ].compactMap { $0 }.joined(separator: ", "))
    }
}

/// A rounded rectangle with independent corner radii (iOS 16 has no UnevenRoundedRectangle).
struct ModemDeckBubbleShape: Shape {
    var topLeading: CGFloat
    var topTrailing: CGFloat
    var bottomLeading: CGFloat
    var bottomTrailing: CGFloat

    func path(in rect: CGRect) -> Path {
        let limit = min(rect.width, rect.height) / 2
        let tl = min(topLeading, limit), tr = min(topTrailing, limit)
        let bl = min(bottomLeading, limit), br = min(bottomTrailing, limit)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - tr, y: rect.minY + tr), radius: tr,
                    startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
        path.addArc(center: CGPoint(x: rect.maxX - br, y: rect.maxY - br), radius: br,
                    startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + bl, y: rect.maxY - bl), radius: bl,
                    startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl))
        path.addArc(center: CGPoint(x: rect.minX + tl, y: rect.minY + tl), radius: tl,
                    startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }
}
