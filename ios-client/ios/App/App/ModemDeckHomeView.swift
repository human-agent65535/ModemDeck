import SwiftUI

private enum ModemDeckActivityItem: Identifiable {
    case message(ModemDeckMessageThread)
    case call(ModemDeckCallGroup)

    var id: String {
        switch self {
        case .message(let thread): return "message-\(thread.id)"
        case .call(let group): return "call-\(group.id)"
        }
    }
    var route: ModemDeckRoute {
        switch self {
        case .message(let thread): return thread.route
        case .call(let group): return .call(group.latest.id)
        }
    }
    func isOpen(_ route: ModemDeckRoute?) -> Bool {
        switch self {
        case .message(let thread): return thread.route == route
        case .call(let group): return group.isOpen(route)
        }
    }
    var listed: Bool {
        if case .message(let thread) = self { return thread.listed }
        return true
    }
    var timestamp: String {
        switch self {
        case .message(let thread): return thread.lastTimestamp
        case .call(let group): return group.latest.startedAt
        }
    }
    var unread: Bool? {
        switch self {
        case .message(let thread): return thread.unreadCount > 0 || thread.markedUnread
        case .call(let group): return group.latest.missed ? group.unseen : nil
        }
    }
    var favorite: Bool {
        switch self {
        case .message(let thread): return thread.favorite
        case .call(let group): return group.favorite
        }
    }
}

private struct ModemDeckActivitySource: Equatable {
    let threads: [ModemDeckMessageThread]
    let calls: [ModemDeckCallRecord]
}

private struct ModemDeckActivityDay: Identifiable {
    let id: Date
    var items: [ModemDeckActivityItem]
}

private struct ModemDeckActivitySnapshot {
    var days: [ModemDeckActivityDay] = []

    static func build(_ source: ModemDeckActivitySource) -> Self {
        let calendar = Calendar.current
        // Parse each timestamp once; sorting and grouping must never run inside
        // a List row builder.
        let items = source.threads.map(ModemDeckActivityItem.message) + ModemDeckCallGroup.groups(of: source.calls).map(ModemDeckActivityItem.call)
        var dated: [(item: ModemDeckActivityItem, date: Date)] = items.map { item in
            let date = ModemDeckDateText.date(item.timestamp) ?? Date.distantPast
            return (item: item, date: date)
        }
        dated.sort { $0.date == $1.date ? $0.item.id < $1.item.id : $0.date > $1.date }
        var snapshot = Self()
        for entry in dated {
            let day = calendar.startOfDay(for: entry.date)
            if snapshot.days.last?.id != day { snapshot.days.append(.init(id: day, items: [])) }
            snapshot.days[snapshot.days.count - 1].items.append(entry.item)
        }
        return snapshot
    }
}

/// The account-wide incoming-call mode, one tap from the home page: a handset, or a coloured moon
/// while do-not-disturb is on.
struct ModemDeckIncomingCallModeMenu: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var store: ModemDeckIncomingCallModeStore
    @State private var failure = ""

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        store = controller.incomingCallMode
    }

    private var doNotDisturb: Bool { store.doNotDisturb ?? false }

    var body: some View {
        Menu {
            Picker(
                controller.text("来电模式", "Incoming Calls"),
                selection: Binding(get: { doNotDisturb }, set: { choose($0) })
            ) {
                Label(controller.text("接听来电", "Receive Calls"), systemImage: "phone").tag(false)
                Label(controller.text("免打扰", "Do Not Disturb"), systemImage: "moon").tag(true)
            }
        } label: {
            Image(systemName: doNotDisturb ? "moon.fill" : "phone")
                .foregroundColor(doNotDisturb ? .mdWarning : nil)
        }
        .disabled(store.settings == nil || store.saving || !controller.isOnline)
        .accessibilityLabel(controller.text("来电模式", "Incoming Calls"))
        .accessibilityValue(doNotDisturb
            ? controller.text("免打扰", "Do Not Disturb")
            : controller.text("接听来电", "Receive Calls"))
        .accessibilityIdentifier("incoming-call-mode")
        .modemDeckCallModeFailure($failure, controller: controller)
    }

    private func choose(_ enabled: Bool) {
        Task { failure = await store.choose(doNotDisturb: enabled) }
    }
}

/// The first line of Home while the account-wide do-not-disturb is on.
private struct ModemDeckDoNotDisturbNotice: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var store: ModemDeckIncomingCallModeStore
    @State private var failure = ""

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        store = controller.incomingCallMode
    }

    var body: some View {
        VStack(spacing: 0) {
            if store.doNotDisturb == true {
                ModemDeckNoticeBar(
                    icon: "moon.fill",
                    text: controller.text("免打扰已开，来电会自动拒接", "Do Not Disturb is on. Calls are declined automatically."),
                    action: controller.session?.role == "admin" ? ModemDeckContextAction(
                        title: controller.text("关闭", "Turn Off"), icon: "phone",
                        disabled: store.settings == nil || store.saving || !controller.isOnline
                    ) {
                        Task { failure = await store.choose(doNotDisturb: false) }
                    } : nil
                )
                .accessibilityIdentifier("do-not-disturb-notice")
            }
        }
        .modemDeckCallModeFailure($failure, controller: controller)
    }
}

private extension View {
    func modemDeckCallModeFailure(_ failure: Binding<String>, controller: ModemDeckSessionController) -> some View {
        alert(
            controller.text("无法更改来电模式", "Couldn’t Change Incoming Calls"),
            isPresented: Binding(get: { !failure.wrappedValue.isEmpty }, set: { if !$0 { failure.wrappedValue = "" } })
        ) {
            Button(controller.text("好", "OK"), role: .cancel) {}
        } message: {
            Text(failure.wrappedValue)
        }
    }
}

/// Home is a quick view of the shared communication stores. Search, filters
/// and bulk management belong to the dedicated pages; row actions stay shared.
struct ModemDeckHomeView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var messages: ModemDeckMessagesStore
    @ObservedObject private var calls: ModemDeckCallsStore
    @ObservedObject private var contacts: ModemDeckContactsStore
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace
    @Environment(\.modemDeckNavigation) private var navigation
    @Environment(\.modemDeckSelection) private var selectedRoute
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var activity = ModemDeckActivitySnapshot()
    @State private var preparingActivity = true

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        messages = controller.messagesStore
        calls = controller.callsStore
        contacts = controller.contactsStore
    }

    private var activitySource: ModemDeckActivitySource {
        ModemDeckActivitySource(threads: messages.conversations, calls: calls.calls)
    }

    private func dayTitle(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return controller.text("今天", "Today") }
        if Calendar.current.isDateInYesterday(day) { return controller.text("昨天", "Yesterday") }
        if day == Calendar.current.startOfDay(for: .distantPast) { return controller.text("更早", "Earlier") }
        return day.formatted(Date.FormatStyle().month().day().locale(controller.dateLocale))
    }

    private var loadError: String {
        [messages.errorMessage, calls.errorMessage].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var body: some View {
        Group {
            if usesSplitWorkspace {
                ModemDeckSplitColumns(controller: controller) {
                    activityColumn
                } detail: {
                    detail
                }
            } else { activityColumn }
        }
        .background(Color.mdBackground)
        .task(id: activitySource) {
            let source = activitySource
            preparingActivity = true
            let snapshot = await Task.detached(priority: .userInitiated) {
                ModemDeckActivitySnapshot.build(source)
            }.value
            guard !Task.isCancelled else { return }
            activity = snapshot
            preparingActivity = false
        }
    }

    private var activityColumn: some View {
        VStack(spacing: 0) {
            ModemDeckPageHeader(title: controller.text("最近", "Recents"), controller: controller)
            ModemDeckDoNotDisturbNotice(controller: controller).zIndex(1)
            activityList
        }
        .modemDeckPageNotices(controller)
        .toolbar {
            if controller.session?.role == "admin" {
                ToolbarItem(placement: .topBarTrailing) {
                    ModemDeckIncomingCallModeMenu(controller: controller)
                }
            }
        }
    }

    /// Accessibility sizes stack the counters as full-width rows so labels and counts stay whole.
    private var shortcutsStacked: Bool { dynamicTypeSize.isAccessibilitySize }

    private var shortcuts: some View {
        let layout = shortcutsStacked ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            shortcut(controller.text("通话记录", "Calls"), icon: "phone", count: calls.calls.count, filter: "all")
            shortcut(controller.text("新未接来电", "New Missed"), icon: "phone.arrow.down.left", count: calls.unseenCount,
                     filter: "missed", attention: calls.unseenCount > 0)
            shortcut(controller.text("通话录音", "Recordings"), icon: "waveform", count: Set(calls.recordings.map { $0.call.id }).count, filter: "recorded")
        }
        .padding(.horizontal, ModemDeckSpacing.lg)
        .padding(.bottom, ModemDeckSpacing.xxs)
    }

    /// Counter card: the number leads; it only turns red while unread missed calls are waiting.
    private func shortcut(_ title: String, icon: String, count: Int, filter: String, attention: Bool = false) -> some View {
        Button { controller.openCalls(filter: filter) } label: {
            Group {
                if shortcutsStacked {
                    HStack(spacing: 12) {
                        Image(systemName: icon)
                            .symbolVariant(.fill)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(attention ? .mdDanger : .mdAccent)
                        Text(title).font(.body).foregroundColor(.mdText)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Text(count.formatted())
                            .font(.body.weight(.semibold).monospacedDigit())
                            .foregroundColor(attention ? .mdDanger : .mdText)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: icon)
                                .symbolVariant(.fill)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(attention ? .mdDanger : .mdAccent)
                            Spacer(minLength: 0)
                        }
                        Text(count.formatted())
                            .font(.title2.weight(.semibold).monospacedDigit())
                            .foregroundColor(attention ? .mdDanger : .mdText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        // Beside a detail on an iPad a card has 64 pt for its title.
                        Text(title).font(.footnote).foregroundColor(.mdMuted).lineLimit(1).minimumScaleFactor(0.6)
                    }
                }
            }
            .padding(ModemDeckSpacing.sm)
            .frame(maxWidth: .infinity, minHeight: shortcutsStacked ? 56 : 92, alignment: .leading)
            .background(attention ? Color.mdDangerSoft : Color.mdSurface)
            .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.large))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("recent-calls-" + filter)
    }

    private var activityList: some View {
        List {
            VStack(alignment: .leading, spacing: 12) {
                Text(controller.text("我的线路", "My Lines"))
                    .font(.footnote.weight(.semibold)).foregroundColor(.mdMuted)
                    .accessibilityAddTraits(.isHeader)
                ModemDeckHomeLineGrid(controller: controller, lines: controller.bootstrap?.lines ?? [])
            }
            .padding(.horizontal, ModemDeckSpacing.lg).padding(.top, 6).padding(.bottom, ModemDeckSpacing.md)
            .listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.mdBackground)
            shortcuts.listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.mdBackground)
            if activity.days.isEmpty && (preparingActivity || messages.loading || calls.loading) {
                ProgressView(controller.text("正在载入…", "Loading…"))
                    .frame(maxWidth: .infinity, minHeight: 140)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.mdBackground)
            } else if activity.days.isEmpty && !loadError.isEmpty {
                ModemDeckLoadErrorState(controller: controller, detail: loadError) {
                    Task { await controller.refresh() }
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.mdBackground)
            } else if activity.days.isEmpty {
                ModemDeckStateView(
                    icon: "tray", title: controller.text("暂无活动", "No Activity Yet"),
                    detail: controller.text("短信与通话活动会显示在这里。", "Messages and calls appear here.")
                )
                .listRowSeparator(.hidden)
                .listRowBackground(Color.mdBackground)
            } else {
                ForEach(activity.days) { day in
                    // Day labels scroll with their rows; a pinned header would keep a second
                    // band under the bar, which short scenes such as an unfolded Duo cannot spare.
                    Text(dayTitle(day.id)).font(.caption.weight(.semibold)).foregroundColor(.mdMuted)
                        .padding(.horizontal, ModemDeckSpacing.lg).padding(.top, ModemDeckSpacing.sm).padding(.bottom, ModemDeckSpacing.xxs)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.mdBackground)
                    ForEach(day.items) { item in
                        activityRow(item)
                            .environment(\.modemDeckRowsShowTimeOnly, true)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.mdBackground)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
        .background(Color.mdBackground)
        .refreshable { await controller.refresh() }
    }

    @ViewBuilder private var detail: some View {
        if let selectedRoute {
            ModemDeckRouteContent(route: selectedRoute, controller: controller, showsBackButton: false)
        } else {
            ModemDeckStateView(
                icon: "tray", title: controller.text("选择短信或通话", "Select a message or call"),
                detail: controller.text("详情会显示在这里。", "Details appear here."),
                fillsPane: true
            )
        }
    }

    private func contact(for item: ModemDeckActivityItem) -> ModemDeckContact? {
        switch item {
        case .message(let thread): return contacts.contacts.modemDeckContact(id: thread.contactId, number: thread.peer)
        case .call(let group): return contacts.contacts.modemDeckContact(id: group.latest.contactId, number: group.latest.remoteNumber)
        }
    }

    private func recorded(_ group: ModemDeckCallGroup) -> Bool {
        calls.recordings.contains { recording in recording.playable && group.calls.contains { $0.id == recording.call.id } }
    }

    private func activityRow(_ item: ModemDeckActivityItem) -> some View {
        ModemDeckListRow(
            controller: controller,
            selected: item.isOpen(selectedRoute), listed: item.listed,
            unread: item.unread, favorite: item.favorite,
            accessibilityID: "activity-\(item.id)",
            deleteMessage: {
                switch item {
                case .message: return controller.text("该对话中的全部短信将被永久删除。", "All messages in this conversation will be permanently deleted.")
                case .call(let group):
                    return modemDeckCallDeletionMessage(
                        controller: controller, group: group, name: contact(for: item)?.displayName ?? group.latest.displayName, recorded: recorded(group)
                    )
                }
            }(),
            open: { navigation?.open(item.route) },
            toggleRead: item.unread != nil ? { try await mutate(item, action: item.unread == true ? .read : .unread) } : nil,
            toggleFavorite: { try await mutate(item, action: item.favorite ? .unfavorite : .favorite) },
            delete: { try await mutate(item, action: .delete) }
        ) { actions in
            switch item {
            case .message(let thread):
                ModemDeckMessageThreadRow(thread: thread, contact: contact(for: item), controller: controller, contextActions: actions)
            case .call(let group):
                ModemDeckCallRecordRow(
                    group: group, contact: contact(for: item), controller: controller, callController: controller.callController,
                    recorded: recorded(group), contextActions: actions
                )
            }
        }
    }

    private func mutate(_ item: ModemDeckActivityItem, action: ModemDeckMessageThreadAction) async throws {
        switch item {
        case .message(let thread): try await messages.mutate(action, threads: [thread])
        case .call(let group):
            if let action = ModemDeckCallBatchAction(rawValue: action.rawValue) {
                try await calls.mutate(action, calls: group.calls)
            }
        }
    }

}
