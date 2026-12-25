import SwiftUI
import UIKit

private struct ModemDeckAllowsContextMenuKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var modemDeckAllowsContextMenu: Bool {
        get { self[ModemDeckAllowsContextMenuKey.self] }
        set { self[ModemDeckAllowsContextMenuKey.self] = newValue }
    }
}

extension Set where Element == String {
    /// Select All in a list's selection bar: when every visible item is already selected it
    /// clears them, otherwise it selects them all. Selected items the filters hide stay selected.
    mutating func modemDeckToggleAll<Visible: Sequence>(_ visible: Visible) where Visible.Element == String {
        let visible = Set(visible)
        if !visible.isEmpty && visible.isSubset(of: self) {
            subtract(visible)
        } else {
            formUnion(visible)
        }
    }
}

private struct ModemDeckSelectionGesture: ViewModifier {
    let action: (() -> Void)?
    let enabled: Bool
    let title: String

    @ViewBuilder func body(content: Content) -> some View {
        if let action {
            content
                .highPriorityGesture(
                    LongPressGesture(minimumDuration: 0.45, maximumDistance: 10).onEnded { _ in
                        guard enabled else { return }
                        UISelectionFeedbackGenerator().selectionChanged()
                        action()
                    }, including: enabled ? .all : .none
                )
                .accessibilityAction(named: Text(title)) { if enabled { action() } }
        } else { content }
    }
}

/// Every page a section can open. Pages are only opened by adding one of these to the section's path.
enum ModemDeckRoute: Hashable {
    case contact(String)
    /// A conversation, at its latest messages or at one that was looked for.
    case message(String, at: Int64? = nil)
    /// The row of the section's list of calls that this call is in.
    case call(String)
    case recording(String)
    case recordings
    /// Writing to a number, which may have no conversation yet. The line is the one to propose.
    case writeTo(number: String, contactID: String?, lineID: String?)

    /// The message at which a conversation was opened.
    var messageID: Int64? {
        if case .message(_, let id) = self { return id }
        return nil
    }
}

/// Value navigation is registered once outside lazy lists. Rows remain native
/// buttons without an extra disclosure accessory or hidden NavigationLink.
struct ModemDeckRouteContent: View {
    let route: ModemDeckRoute
    @ObservedObject var controller: ModemDeckSessionController
    var showsBackButton = true
    @Environment(\.modemDeckNavigation) private var navigation
    @ObservedObject private var contacts: ModemDeckContactsStore
    @ObservedObject private var messages: ModemDeckMessagesStore
    @ObservedObject private var calls: ModemDeckCallsStore

    init(route: ModemDeckRoute, controller: ModemDeckSessionController, showsBackButton: Bool = true) {
        self.route = route
        self.controller = controller
        self.showsBackButton = showsBackButton
        contacts = controller.contactsStore
        messages = controller.messagesStore
        calls = controller.callsStore
    }

    @ViewBuilder var body: some View {
        switch route {
        case .contact(let id):
            if let contact = contacts.contacts.first(where: { $0.id == id }) {
                ModemDeckContactDetailView(
                    contact: contact, controller: controller, showsBackButton: showsBackButton,
                    onChanged: contacts.upsert, onDeleted: { contacts.remove(ids: [$0]) }
                )
            } else { missingDetail }
        case .message(let id, let messageID):
            if let thread = messages.threads.first(where: { $0.id == id }) {
                ModemDeckConversationView(
                    thread: thread, controller: controller,
                    contact: contacts.contacts.modemDeckContact(id: thread.contactId, number: thread.peer),
                    openedAt: messageID,
                    showsBackButton: showsBackButton
                )
            } else { missingDetail }
        case .call(let id):
            if let group = navigation?.callsFilter.group(of: id, in: calls) {
                ModemDeckCallDetailView(
                    route: route, group: group, controller: controller,
                    contact: contacts.contacts.modemDeckContact(id: group.latest.contactId, number: group.latest.remoteNumber),
                    showsBackButton: showsBackButton
                )
            } else { missingDetail }
        case .recordings:
            ModemDeckRecordingsView(controller: controller)
        case .recording(let id):
            if let recording = calls.recordings.first(where: { $0.id == id }), let navigation {
                ModemDeckRecordingDetailView(
                    recording: recording, player: navigation.player(for: recording, api: controller.api), controller: controller,
                    contact: contacts.contacts.modemDeckContact(id: recording.call.contactId, number: recording.call.remoteNumber),
                    showsBackButton: showsBackButton
                )
            } else { missingDetail.onAppear { navigation?.pausePlayback() } }
        case .writeTo(let number, let contactID, let lineID):
            let contact = contacts.contacts.modemDeckContact(id: contactID, number: number)
            ModemDeckDirectMessageView(
                number: number,
                phone: contact?.phone(for: number),
                displayName: contact?.displayName ?? number,
                avatarSource: contact?.avatar,
                contactBound: contact != nil,
                controller: controller,
                preferredLineID: lineID
            )
        }
    }

    private var missingDetail: some View {
        VStack(spacing: 0) {
            ModemDeckStateView(
                icon: "doc", title: controller.text("条目已不可用", "Item Unavailable"),
                detail: controller.text("该条目可能已在另一台设备上删除。", "This item may have been deleted on another device.")
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.mdBackground)
        .modemDeckPageNotices(controller)
    }
}

extension ModemDeckMessageThread {
    var route: ModemDeckRoute { listed ? .message(id) : .writeTo(number: peer, contactID: nil, lineID: lineId) }

    /// Whether a page shows this conversation, at whichever message it was opened.
    func isShown(by page: ModemDeckRoute?) -> Bool {
        if case .message(id, _) = page { return true }
        return page == route
    }
}

extension ModemDeckFoundMessage {
    var route: ModemDeckRoute { .message(threadKey, at: id) }
}

struct ModemDeckContextAction: Identifiable {
    let title: String
    let icon: String
    var destructive = false
    var disabled = false
    let perform: () -> Void
    var id: String { icon }
}

/// Shared row interaction for Home and every communication collection. The
/// content owns its copy values; this owner supplies identical contextual and
/// swipe actions, selection feedback, and destructive confirmation.
struct ModemDeckListRow<Content: View>: View {
    @ObservedObject var controller: ModemDeckSessionController
    @Environment(\.modemDeckSwipeResetRevision) private var swipeResetRevision
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var selecting = false
    var selected = false
    var enabled = true
    /// Whether the server has the item. One that it does not have can only be opened.
    var listed = true
    var unread: Bool? = nil
    var favorite = false
    var accessibilityID = ""
    let deleteMessage: String
    let open: () -> Void
    var beginSelection: (() -> Void)? = nil
    var toggleRead: (() async throws -> Void)? = nil
    let toggleFavorite: () async throws -> Void
    let delete: () async throws -> Void
    @ViewBuilder let content: ([ModemDeckContextAction]) -> Content
    @State private var busy = false
    @State private var confirmingDelete = false
    @State private var errorMessage = ""

    private var unavailable: Bool { !controller.isOnline || !enabled || busy }
    private var offersActions: Bool { listed && !selecting }
    private var readTitle: String {
        unread == true ? controller.text("标为已读", "Mark Read") : controller.text("标为未读", "Mark Unread")
    }
    private var readIcon: String { unread == true ? "envelope.open" : "envelope.badge" }

    private var menuActions: [ModemDeckContextAction] {
        guard offersActions else { return [] }
        var actions: [ModemDeckContextAction] = []
        if let toggleRead {
            actions.append(.init(title: readTitle, icon: readIcon, disabled: unavailable) { perform(toggleRead) })
        }
        actions.append(.init(
            title: favorite ? controller.text("取消收藏", "Unfavorite") : controller.text("收藏", "Favorite"),
            icon: favorite ? "star.slash" : "star", disabled: unavailable
        ) { perform(toggleFavorite) })
        actions.append(.init(
            title: controller.text("删除", "Delete"), icon: "trash", destructive: true, disabled: unavailable
        ) { confirmingDelete = true })
        return actions
    }

    var body: some View {
        VStack(spacing: 0) {
            Button(action: open) {
                HStack(spacing: 0) {
                    if selecting {
                        ModemDeckSelectionMark(selected: selected)
                            .padding(.leading, ModemDeckLayout.listHorizontalPadding)
                    }
                    content(menuActions)
                        // At these sizes the text is higher than the row's usual height and would touch the next row.
                        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? ModemDeckSpacing.sm : 0)
                        .environment(\.modemDeckAllowsContextMenu, beginSelection == nil && !selecting)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // Unread sits in the leading gutter, centred on the row, as in Messages and Mail.
                .overlay(alignment: .leading) {
                    if unread == true && !selecting {
                        Circle()
                            .fill(Color.mdAccent)
                            .frame(width: ModemDeckLayout.listUnreadIndicatorSize, height: ModemDeckLayout.listUnreadIndicatorSize)
                            .padding(.leading, (ModemDeckLayout.listHorizontalPadding - ModemDeckLayout.listUnreadIndicatorSize) / 2)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(ModemDeckSelectionGesture(
                action: beginSelection, enabled: enabled && !busy && offersActions,
                title: controller.text("选择此项", "Select item")
            ))
            .disabled(!enabled || busy || (selecting && !listed))
            .accessibilityIdentifier(accessibilityID)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue([
                unread.map { $0 ? controller.text("未读", "Unread") : controller.text("已读", "Read") },
                favorite ? controller.text("已收藏", "Favorite") : nil
            ].compactMap { $0 }.joined(separator: ", "))
            ModemDeckListDivider(leading: ModemDeckLayout.listTextLeading + (selecting
                ? ModemDeckLayout.listHorizontalPadding + ModemDeckLayout.listSelectionMarkWidth : 0))
        }
        .background(selected ? Color.mdSelected : Color.mdBackground)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if offersActions, let toggleRead {
                Button { perform(toggleRead) } label: { Label(readTitle, systemImage: readIcon) }
                    .tint(.mdAccentFill)
                    .disabled(unavailable)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if offersActions {
                // No destructive role here: native rows must not disappear
                // until the user confirms and the server accepts deletion.
                Button { confirmingDelete = true } label: {
                    Label(controller.text("删除", "Delete"), systemImage: "trash")
                }
                .tint(.mdDangerFill)
                .disabled(unavailable)
            }
        }
        .alert(controller.text("确认删除？", "Confirm Delete?"), isPresented: $confirmingDelete) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("删除", "Delete"), role: .destructive) { perform(delete) }
        } message: { Text(deleteMessage) }
        .alert(controller.text("操作失败", "Action Failed"), isPresented: Binding(
            get: { !errorMessage.isEmpty }, set: { if !$0 { errorMessage = "" } }
        )) {
            Button(controller.text("好", "OK"), role: .cancel) { errorMessage = "" }
        } message: { Text(errorMessage) }
        // Closes a swipe left open when the user switched away. Only the section that was left
        // changes, and it changes while hidden, so returning shows the rows as they were.
        // The identity sits below the row's action state, so pending requests and alerts survive.
        .id(swipeResetRevision)
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        guard !unavailable else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await action() } catch { errorMessage = error.localizedDescription }
        }
    }
}
