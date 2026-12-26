import SwiftUI
import UIKit
import AVFAudio

private enum ModemDeckDialTargetError: Equatable {
    case none
    case required
    case tooLong
    case invalidCharacter
    case invalidLength
}

private struct ModemDeckDialTarget {
    let original: String
    let normalized: String
    let error: ModemDeckDialTargetError
}

@MainActor
private final class ModemDeckDTMFTonePlayer {
    static let shared = ModemDeckDTMFTonePlayer()

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var prepared = false
    private var stopWorkItem: DispatchWorkItem?

    private let frequencies: [String: (Double, Double)] = [
        "1": (697, 1209), "2": (697, 1336), "3": (697, 1477),
        "4": (770, 1209), "5": (770, 1336), "6": (770, 1477),
        "7": (852, 1209), "8": (852, 1336), "9": (852, 1477),
        "*": (941, 1209), "0": (941, 1336), "#": (941, 1477)
    ]

    func play(_ digit: String) {
        // During a call CallKit owns the voice-processing session; a second
        // engine there can disturb call audio, so keys keep only haptics.
        guard !ModemDeckCallAudioSession.callAudioActive,
              let pair = frequencies[digit] else { return }
        let sampleRate = 44_100.0
        let duration = 0.12
        let frameCount = AVAudioFrameCount(sampleRate * duration)
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: 1
        ), let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: frameCount
        ), let samples = buffer.floatChannelData?[0] else {
            return
        }
        buffer.frameLength = frameCount

        for frame in 0..<Int(frameCount) {
            let time = Double(frame) / sampleRate
            let envelope: Double
            if time < 0.008 {
                envelope = time / 0.008
            } else if time > 0.085 {
                envelope = max(0, (duration - time) / (duration - 0.085))
            } else {
                envelope = 1
            }
            let mixed = sin(2 * .pi * pair.0 * time) + sin(2 * .pi * pair.1 * time)
            samples[frame] = Float(mixed * 0.055 * envelope)
        }

        do {
            if !prepared {
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: format)
                prepared = true
            }
            if !engine.isRunning {
                try engine.start()
            }
            player.stop()
            player.scheduleBuffer(buffer, at: nil, options: .interrupts)
            player.play()
            stopWorkItem?.cancel()
            let stopWorkItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.player.stop()
                self.engine.stop()
                self.stopWorkItem = nil
            }
            self.stopWorkItem = stopWorkItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: stopWorkItem)
        } catch {
            // Dialing remains available when local key feedback cannot play.
        }
    }
}

/// One round key shared by the dialer and the in-call DTMF keypad.
private struct ModemDeckDialKeyStyle: ButtonStyle {
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: size, height: size)
            .background(Circle().fill(configuration.isPressed ? Color.mdSelected : Color.mdSurfaceHover))
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .animation(
                reduceMotion ? nil : ModemDeckMotion.pressFeedback,
                value: configuration.isPressed
            )
            .hoverEffect(.highlight)
    }
}

private struct ModemDeckDialKeyButton: View {
    let digit: String
    let letters: String
    var size: CGFloat = 76
    /// The dialer accepts "+" from a long press on 0; DTMF has no "+" tone.
    var allowsPlus = true
    var plusHint = "Long press to enter plus"
    let action: (String) -> Void
    @State private var zeroLongPressTriggered = false

    var body: some View {
        Button {
            if digit == "0", zeroLongPressTriggered {
                zeroLongPressTriggered = false
            } else {
                action(digit)
            }
        } label: {
            VStack(spacing: 1) {
                Text(digit)
                    .font(.system(size: size * 0.45, weight: .regular, design: .rounded))
                    .lineLimit(1)
                Text(letters.isEmpty ? " " : letters)
                    .font(.caption2.weight(.semibold))
                    .tracking(digit == "0" ? 0 : 1.1)
                    .lineLimit(1)
                    .opacity(letters.isEmpty ? 0 : 1)
            }
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .foregroundColor(.mdText)
        }
        .buttonStyle(ModemDeckDialKeyStyle(size: size))
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                guard allowsPlus, digit == "0" else { return }
                zeroLongPressTriggered = true
                action("+")
            }
        )
        .accessibilityLabel(letters.isEmpty ? digit : "\(digit) \(letters)")
        .accessibilityHint(
            allowsPlus && digit == "0" ? plusHint : ""
        )
    }
}

/// The phone keypad's keys and their letters, shared by the dialer and the in-call keypad.
private enum ModemDeckDialKey {
    static let all: [(String, String)] = [
        ("1", ""), ("2", "ABC"), ("3", "DEF"),
        ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
        ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"),
        ("*", ""), ("0", "+"), ("#", "")
    ]
}

private func normalizeModemDeckDialTarget(_ value: String) -> ModemDeckDialTarget {
    let original = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !original.isEmpty else {
        return ModemDeckDialTarget(original: "", normalized: "", error: .required)
    }
    let characters = Array(original)
    guard characters.count <= 64 else {
        return ModemDeckDialTarget(original: original, normalized: "", error: .tooLong)
    }

    var normalized = ""
    var digitCount = 0
    for (index, character) in characters.enumerated() {
        if character.unicodeScalars.count == 1,
           let scalar = character.unicodeScalars.first,
           (48...57).contains(scalar.value) {
            normalized.append(character)
            digitCount += 1
            continue
        }
        if character == "+", index == 0 {
            normalized.append(character)
            continue
        }
        let isControl = character.unicodeScalars.contains {
            $0.value <= 0x1f || (0x7f...0x9f).contains($0.value)
        }
        let isSeparator = character.isWhitespace || "().-/".contains(character)
        if isControl || !isSeparator {
            return ModemDeckDialTarget(
                original: original,
                normalized: "",
                error: .invalidCharacter
            )
        }
    }
    guard digitCount > 0, digitCount <= 32 else {
        return ModemDeckDialTarget(
            original: original,
            normalized: "",
            error: .invalidLength
        )
    }
    return ModemDeckDialTarget(original: original, normalized: normalized, error: .none)
}

/// The session owns drafts; dismissing a presentation never destroys an edit.
@MainActor
final class ModemDeckDialDraft: ObservableObject {
    @Published var number = ""
    @Published var selectedLineID = ""
    @Published var recording = false
    var recordingInitialized = false
    var lineSelectionOverridden = false

    func clear() {
        number = ""
        selectedLineID = ""
        recording = false
        recordingInitialized = false
        lineSelectionOverridden = false
    }
}

struct ModemDeckDialSuggestion: Identifiable {
    let contact: ModemDeckContact
    let phone: ModemDeckContactPhone
    var id: String { "\(contact.id)|\(phone.displayNumber)" }
}

private extension ModemDeckNameForms {
    static let digitOfLetter: [Character: Character] = {
        var map: [Character: Character] = [:]
        for (digit, letters) in ModemDeckDialKey.all {
            for letter in letters.lowercased() { map[letter] = Character(digit) }
        }
        return map
    }()

    /// Whether digits spell the name with the letters on the keys, in pinyin from any syllable or as initials.
    func spelled(by digits: String) -> Bool {
        func begins(_ letters: some StringProtocol) -> Bool {
            letters.count >= digits.count && zip(letters, digits).allSatisfy { (Self.digitOfLetter[$0] ?? $0) == $1 }
        }
        return suffixes.contains(where: begins) || initials.indices.contains { begins(initials[$0...]) }
    }
}

extension Array where Element == ModemDeckContact {
    /// Phones of the contacts that the entry finds, best first: by name before by number. On the keys of the dialer,
    /// digits also spell names, from two on, and stand for a number from three on.
    @MainActor
    func modemDeckDialSuggestions(for value: String, onKeypad: Bool, limit: Int) -> [ModemDeckDialSuggestion] {
        let search = ModemDeckPeopleSearch(value)
        guard limit > 0, search.isName || search.digits.count >= (onKeypad ? 2 : 1) else { return [] }
        // A service code is dialed, not spelled.
        let spells = onKeypad && !search.isName && !value.contains { "+*#".contains($0) }

        var byName: [ModemDeckDialSuggestion] = [], byNumber: [ModemDeckDialSuggestion] = []
        for contact in self {
            let named = search.finds(name: contact.displayName) ||
                (spells && ModemDeckNameForms.of(contact.displayName).spelled(by: search.digits))
            for phone in contact.phones {
                let suggestion = ModemDeckDialSuggestion(contact: contact, phone: phone)
                if named {
                    byName.append(suggestion)
                } else if search.digits.count >= (onKeypad ? 3 : 1), search.finds(phone) {
                    byNumber.append(suggestion)
                }
            }
            if byName.count >= limit { break }
        }
        return [ModemDeckDialSuggestion]((byName + byNumber).prefix(limit))
    }
}

/// Uses native text selection and paste. The app keypad is its input surface until the
/// person switches to the system keyboard to search contacts by name.
private struct ModemDeckDialNumberField: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let accessibilityLabel: String
    var systemKeyboard = false
    var onReturn: () -> Void = {}

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: ModemDeckDialNumberField
        var appliedSystemKeyboard: Bool?
        init(_ parent: ModemDeckDialNumberField) { self.parent = parent }
        @objc func changed(_ field: UITextField) { parent.text = String((field.text ?? "").prefix(64)) }
        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onReturn()
            return false
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        field.textAlignment = .center
        field.font = UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: .systemFont(ofSize: 34))
        field.adjustsFontForContentSizeCategory = true
        field.adjustsFontSizeToFitWidth = true
        field.minimumFontSize = 18
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.returnKeyType = .search
        field.accessibilityIdentifier = "dial-number"
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        applyInputMode(to: field, coordinator: context.coordinator)
        return field
    }
    /// The keypad mode hides the system keyboard; the keyboard mode shows letters and digits.
    private func applyInputMode(to field: UITextField, coordinator: Coordinator) {
        guard coordinator.appliedSystemKeyboard != systemKeyboard else { return }
        let firstApply = coordinator.appliedSystemKeyboard == nil
        coordinator.appliedSystemKeyboard = systemKeyboard
        if systemKeyboard {
            field.inputView = nil
            field.keyboardType = .namePhonePad
            field.textContentType = .name
        } else {
            field.inputView = UIView(frame: .zero)
            field.keyboardType = .phonePad
            field.textContentType = .telephoneNumber
        }
        guard !firstApply else { return }
        field.reloadInputViews()
        DispatchQueue.main.async {
            if systemKeyboard { field.becomeFirstResponder() } else { field.resignFirstResponder() }
        }
    }
    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        applyInputMode(to: field, coordinator: context.coordinator)
        if field.text != text { field.text = text }
        field.textColor = UIColor(Color.mdText)
        field.tintColor = UIColor(Color.mdAccent)
        field.attributedPlaceholder = NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: UIColor(Color.mdMuted), .font: UIFont.preferredFont(forTextStyle: .title2)
        ])
        field.accessibilityLabel = accessibilityLabel
    }
}

struct ModemDeckDialerPanel: View {
    @ObservedObject var controller: ModemDeckSessionController
    let close: () -> Void
    var floating = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(controller.text("拨号", "Dial")).font(.headline).foregroundColor(.mdText)
                Spacer()
                Button(action: close) {
                    Image(systemName: "chevron.down")
                        .foregroundColor(.mdMuted)
                        .frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.controlHitSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(controller.text("收起拨号盘", "Collapse dialer"))
                .accessibilityIdentifier("dialer-collapse")
            }
            .padding(.horizontal, ModemDeckSpacing.xl)
            .padding(.top, 14)
            ModemDeckDialerView(controller: controller)
        }
        .background(Color.mdSurface.ignoresSafeArea())
        .accessibilityAction(.escape, close)
    }
}

struct ModemDeckDialerPage: View {
    @ObservedObject var controller: ModemDeckSessionController
    var body: some View {
        VStack(spacing: 0) {
            ModemDeckPageHeader(title: controller.text("拨号", "Dial"), controller: controller)
            ModemDeckDialerView(controller: controller)
        }
        .background(Color.mdBackground)
    }
}

/// Keypad geometry derived from the space the dialer is given, so every key and the call
/// button fit without scrolling on short screens, sheets and iPad form sheets.
struct ModemDeckDialerMetrics {
    static let numberHeight: CGFloat = 54
    /// Two lines: what is found or wrong, and the country. Neither moves the keys when it comes.
    static let statusHeight: CGFloat = 44
    static let optionsHeight: CGFloat = 52
    static let minimumGap: CGFloat = 8
    static let bottomPadding: CGFloat = 12
    static let maximumKey: CGFloat = 76
    static let minimumKey: CGFloat = 52

    let key: CGFloat
    let rowSpacing: CGFloat
    let columnSpacing: CGFloat
    let callKey: CGFloat

    init(size: CGSize) {
        let chrome = Self.numberHeight + 3 + Self.statusHeight + Self.optionsHeight + 2 * Self.minimumGap + Self.bottomPadding
        let callKey = min(72, max(60, size.height * 0.1))
        // Four rows of keys plus three gaps of about a sixth of a key.
        let byHeight = (size.height - chrome - callKey) / (4 + 3 * 0.16)
        let byWidth = (min(size.width, 380) - 40) / (3 + 2 * 0.32)
        let key = max(Self.minimumKey, min(Self.maximumKey, byHeight, byWidth))
        self.key = key
        rowSpacing = (key * 0.16).rounded()
        columnSpacing = (key * 0.32).rounded()
        self.callKey = callKey
    }
}

/// Says which country a number goes to from this line, once whoever types it pauses. While the line is abroad,
/// a number without a country code can be made one of the country where it is.
struct ModemDeckNumberCountry: View {
    private struct Question: Hashable { let number, lineID: String }

    let number: String
    let lineID: String
    @ObservedObject var controller: ModemDeckSessionController
    let use: (String) -> Void
    @State private var answer: (question: Question, destination: ModemDeckNumberDestination)?

    private var question: Question { .init(number: number, lineID: lineID) }

    var body: some View {
        HStack(spacing: ModemDeckSpacing.xs) {
            if let answer, answer.question == question {
                if !answer.destination.countryIso.isEmpty {
                    Text(country(answer.destination.countryIso, answer.destination.callingCode))
                        .foregroundColor(.mdMuted)
                }
                if let local = answer.destination.local {
                    let name = country(local.countryIso, local.callingCode)
                    Button { use(local.number) } label: {
                        Text(controller.text("改成\(name)", "Use \(name)"))
                            .fontWeight(.semibold)
                            .foregroundColor(.mdAccent)
                            .frame(minHeight: ModemDeckLayout.controlHitSize)
                            .contentShape(Rectangle())
                            // A full-size hit target without growing the row.
                            .padding(.vertical, -10)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("use-local-number")
                }
            } else {
                Text(" ").accessibilityHidden(true)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("number-country")
        .task(id: question) {
            guard !question.number.isEmpty, !question.lineID.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(300))
                answer = (question, try await controller.api.numberDestination(lineID: question.lineID, number: question.number))
            } catch {
                // Without an answer nothing is said here: the call or the message tells what is wrong.
                answer = nil
            }
        }
    }

    private func country(_ iso: String, _ callingCode: String) -> String {
        "\(controller.dateLocale.localizedString(forRegionCode: iso) ?? iso) +\(callingCode)"
    }
}

struct ModemDeckDialerView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var callController: ModemDeckCallController
    @ObservedObject private var contactsStore: ModemDeckContactsStore
    @ObservedObject private var draft: ModemDeckDialDraft
    @State private var showingContacts = false
    @State private var messagingNumber = false
    @State private var contactQuery = ""
    @State private var recordingError = ""
    @State private var validationAttempted = false
    @State private var systemKeyboard = false

    private let keys = ModemDeckDialKey.all

    init(controller: ModemDeckSessionController) {
        self.controller = controller
        _callController = ObservedObject(wrappedValue: controller.callController)
        _contactsStore = ObservedObject(wrappedValue: controller.contactsStore)
        _draft = ObservedObject(wrappedValue: controller.dialDraft)
    }

    private var lines: [ModemDeckLine] { controller.voiceDialLines }
    private var selectedLine: ModemDeckLine? { lines.first { $0.id == draft.selectedLineID } }
    /// The chosen line, also while it cannot call.
    private var shownLine: ModemDeckLine? { selectedLine ?? controller.bootstrap?.catalogLine(id: draft.selectedLineID) }
    /// The line picked here is also the one a message from here goes out from.
    private var messageLineID: String? {
        draft.lineSelectionOverridden ? draft.selectedLineID : matchedContact?.preferredLineId
    }
    /// Whoever is named beneath the number is the one to reach. Entered without its country, as it was saved, the number
    /// would be somebody else's for a SIM of another country.
    private var dialTarget: ModemDeckDialTarget { normalizeModemDeckDialTarget(matchedPhone?.destination ?? draft.number) }
    private var canMessage: Bool {
        !draft.number.isEmpty && dialTarget.error == .none && controller.isOnline &&
            controller.bootstrap?.capabilities.message == true
    }
    private var matchedContact: ModemDeckContact? {
        contactsStore.contacts.modemDeckContact(id: nil, number: draft.number)
    }
    /// Which of their numbers was entered.
    private var matchedPhone: ModemDeckContactPhone? { matchedContact?.phone(for: draft.number) }
    private var canDial: Bool {
        dialTarget.error == .none && selectedLine != nil && controller.isOnline && callController.canStart
    }

    /// Letters in the entry make it a name search rather than a number to dial.
    private var searchesName: Bool { draft.number.contains { $0.isLetter } }

    /// Contacts matching the typed name or number, offered before the number is complete.
    private var contactSuggestions: [ModemDeckDialSuggestion] {
        guard matchedContact == nil else { return [] }
        return contactsStore.contacts.modemDeckDialSuggestions(for: draft.number, onKeypad: !systemKeyboard, limit: 20)
    }

    /// The keypad has room for one suggestion under the number.
    private var suggestedContact: ModemDeckDialSuggestion? { contactSuggestions.first }

    /// One status line under the number: problems first, then who is being called, then guidance.
    private var statusLine: (text: String, problem: Bool)? {
        if !callController.errorMessage.isEmpty { return (callController.errorMessage, true) }
        if !recordingError.isEmpty { return (recordingError, true) }
        if lines.isEmpty || !controller.isOnline {
            return (controller.text("无可用线路，请检查线路连接。", "No available line. Check your connection."), true)
        }
        if searchesName {
            return contactSuggestions.isEmpty
                ? (controller.text("没有匹配的联系人", "No matching contacts"), false)
                : nil
        }
        if !draft.number.isEmpty && dialTarget.error != .none {
            return (controller.text("请输入有效的电话号码", "Enter a valid phone number"), true)
        }
        if let matchedContact { return (matchedContact.displayName, false) }
        if draft.number.isEmpty {
            return systemKeyboard
                ? (controller.text("输入姓名或号码搜索联系人", "Type a name or number to search contacts"), false)
                : (controller.text("选择联系人，或直接输入号码", "Choose a contact or enter a number"), false)
        }
        return nil
    }

    var body: some View {
        GeometryReader { geometry in
            let metrics = ModemDeckDialerMetrics(size: geometry.size)
            VStack(spacing: 0) {
                numberSection
                optionsRow.padding(.top, ModemDeckSpacing.xs)
                if systemKeyboard {
                    // The system keyboard takes the keypad's place; matches fill the space above it.
                    suggestionList.padding(.vertical, ModemDeckDialerMetrics.minimumGap)
                } else {
                    Spacer(minLength: ModemDeckDialerMetrics.minimumGap)
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.fixed(metrics.key), spacing: metrics.columnSpacing), count: 3),
                        spacing: metrics.rowSpacing
                    ) {
                        ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                            ModemDeckDialKeyButton(digit: key.0, letters: key.1, size: metrics.key,
                                                   plusHint: controller.text("长按输入 +", "Long press to enter plus"),
                                                   action: appendDigit)
                                .accessibilityIdentifier("dial-key-\(key.0)")
                        }
                    }
                    Spacer(minLength: ModemDeckDialerMetrics.minimumGap)
                }
                // The call key never scrolls out of reach: this row is pinned to the bottom, and covers the matches
                // that reach under it while the system keyboard floats.
                actionRow(callSize: metrics.callKey)
                    .padding(.bottom, ModemDeckDialerMetrics.bottomPadding)
                    .background(Color.mdSurface)
            }
            .frame(maxWidth: 340)
            .padding(.horizontal, ModemDeckSpacing.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.mdSurface)
        .onAppear { chooseLine() }
        .onChange(of: lines.map(\.id)) { chooseLine() }
        .onChange(of: draft.number) {
            validationAttempted = false
            callController.errorMessage = ""
            chooseLine()
        }
        .onChange(of: draft.selectedLineID) { callController.errorMessage = "" }
        .task {
            await contactsStore.load()
            await loadRecordingPreference()
        }
        // A call asked for in the conversation opened from here comes back to the dialer.
        .onChange(of: controller.dialRequestRevision) { messagingNumber = false }
        .sheet(isPresented: $showingContacts) { contactPicker }
        .sheet(isPresented: $messagingNumber) {
            NavigationStack {
                ModemDeckDirectMessageView(
                    number: dialTarget.normalized,
                    phone: matchedPhone,
                    displayName: matchedContact?.displayName ?? draft.number,
                    avatarSource: matchedContact?.avatar,
                    contactBound: matchedContact != nil,
                    controller: controller,
                    preferredLineID: messageLineID
                )
                .modifier(ModemDeckKeyboardSpace())
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(controller.text("关闭", "Close")) { messagingNumber = false }
                    }
                }
            }
        }
    }

    private var numberSection: some View {
        VStack(spacing: 3) {
            HStack(spacing: 0) {
                keyboardToggle
                ModemDeckDialNumberField(text: $draft.number,
                    placeholder: systemKeyboard
                        ? controller.text("姓名或号码", "Name or number")
                        : controller.text("输入号码", "Enter number"),
                    accessibilityLabel: controller.text("电话号码或联系人姓名", "Phone number or contact name"),
                    systemKeyboard: systemKeyboard,
                    onReturn: {
                        if let first = contactSuggestions.first { choose(first) } else { systemKeyboard = false }
                    })
                // Balances the toggle so the number stays centred.
                Color.clear.frame(width: ModemDeckLayout.controlHitSize, height: 1).accessibilityHidden(true)
            }
            .frame(height: ModemDeckDialerMetrics.numberHeight)
            VStack(spacing: ModemDeckSpacing.xxs) {
                if !systemKeyboard, let suggestedContact {
                    HStack(spacing: 8) {
                        Button { choose(suggestedContact) } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "person.crop.circle")
                                Text(suggestedContact.contact.displayName).fontWeight(.semibold)
                                Text(suggestedContact.phone.displayNumber).foregroundColor(.mdMuted)
                            }
                            .lineLimit(1)
                            .foregroundColor(.mdAccent)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(controller.text("填入此号码", "Fills in this number"))
                        .accessibilityIdentifier("dial-suggestion")
                        // Keypad letters often fit several names; the rest stay one tap away.
                        if contactSuggestions.count > 1 {
                            Menu {
                                ForEach(contactSuggestions.dropFirst()) { suggestion in
                                    Button("\(suggestion.contact.displayName)  \(suggestion.phone.displayNumber)") {
                                        choose(suggestion)
                                    }
                                }
                            } label: {
                                Text("+\(contactSuggestions.count - 1)")
                                    .fontWeight(.semibold)
                                    .foregroundColor(.mdAccent)
                                    .padding(.horizontal, 8).frame(minHeight: 22)
                                    .background(Capsule().fill(Color.mdSurfaceHover))
                                    .frame(minWidth: ModemDeckLayout.controlHitSize, minHeight: ModemDeckLayout.controlHitSize)
                                    .contentShape(Rectangle())
                                    // A full-size hit target without growing the status row.
                                    .padding(.vertical, -10)
                            }
                            .accessibilityLabel(controller.text(
                                "另外 \(contactSuggestions.count - 1) 个匹配的联系人",
                                "\(contactSuggestions.count - 1) more matching contacts"
                            ))
                            .accessibilityIdentifier("dial-more-suggestions")
                        }
                    }
                } else if let statusLine {
                    Text(statusLine.text)
                        .foregroundColor(statusLine.problem ? .mdDanger : .mdMuted)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                // As long as nobody is matched, the digits are what is dialed.
                if matchedContact == nil, !dialTarget.normalized.isEmpty {
                    ModemDeckNumberCountry(number: dialTarget.normalized, lineID: draft.selectedLineID, controller: controller) {
                        draft.number = $0
                    }
                }
            }
            .font(.footnote)
            .frame(minHeight: ModemDeckDialerMetrics.statusHeight, alignment: .top)
        }
    }

    /// Switches between the app keypad and the system keyboard, which can type names.
    private var keyboardToggle: some View {
        Button {
            systemKeyboard.toggle()
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            Image(systemName: systemKeyboard ? "circle.grid.3x3" : "keyboard")
                .font(.body.weight(.medium))
                .foregroundColor(systemKeyboard ? .mdAccent : .mdMuted)
                .frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.controlHitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(systemKeyboard
            ? controller.text("显示拨号键盘", "Show keypad")
            : controller.text("用键盘搜索联系人", "Search contacts with keyboard"))
        .accessibilityIdentifier("dial-keyboard-toggle")
    }

    /// Every match for the typed name or number while the system keyboard is up.
    private var suggestionList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(contactSuggestions) { suggestion in
                    Button { choose(suggestion) } label: {
                        HStack(spacing: 12) {
                            ModemDeckAvatar(name: suggestion.contact.displayName,
                                            avatarSource: suggestion.contact.avatar,
                                            paletteKey: suggestion.contact.id, size: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(suggestion.contact.displayName)
                                    .font(.body.weight(.semibold)).foregroundColor(.mdText)
                                Text("\(controller.phoneLabelText(suggestion.phone.label)) · \(suggestion.phone.displayNumber)")
                                    .font(.footnote).foregroundColor(.mdMuted)
                            }
                            .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, ModemDeckSpacing.sm)
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(controller.text("填入此号码", "Fills in this number"))
                    .accessibilityIdentifier("dial-suggestion")
                }
            }
        }
        .scrollDismissesKeyboard(.never)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// Fills in a suggested phone and returns to the keypad so the call key is in reach.
    private func choose(_ suggestion: ModemDeckDialSuggestion) {
        draft.number = suggestion.phone.destination
        if !draft.lineSelectionOverridden {
            draft.selectedLineID = controller.voiceDialLine(
                preferredID: suggestion.contact.preferredLineId
            )?.id ?? ""
        }
        systemKeyboard = false
    }

    /// Line and per-call recording sit side by side; narrow widths stack them.
    private var optionsRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { linePicker; recordingToggle }
            VStack(spacing: 6) { linePicker; recordingToggle }
        }
    }

    private var linePicker: some View {
        Menu {
            ForEach(lines) { line in
                Button {
                    draft.selectedLineID = line.id
                    draft.lineSelectionOverridden = true
                } label: {
                    if line.id == draft.selectedLineID {
                        Label(line.displayName, systemImage: "checkmark")
                    } else { Text(line.displayName) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if let shownLine {
                    ModemDeckLineTag(line: shownLine, compact: true)
                    if selectedLine == nil {
                        Text(controller.text("暂不可用", "Unavailable")).foregroundColor(.mdDanger).lineLimit(1)
                    }
                } else {
                    Text(controller.text("无可用线路", "No available line"))
                        .lineLimit(1)
                }
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .font(.subheadline.weight(.medium)).foregroundColor(.mdText)
            .padding(.horizontal, 14).frame(minHeight: 36)
            .background(Capsule().fill(Color.mdSurfaceHover))
            .fixedSize()
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .disabled(lines.isEmpty)
        .accessibilityLabel(controller.text("通话线路", "Calling line"))
        .accessibilityValue([shownLine?.displayName, selectedLine == nil ? controller.text("暂不可用", "Unavailable") : nil]
            .compactMap { $0 }.joined(separator: ", "))
    }

    /// Starts from the account default and applies to this call only.
    private var recordingToggle: some View {
        Button {
            draft.recording.toggle()
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            HStack(spacing: 6) {
                if draft.recordingInitialized {
                    Image(systemName: draft.recording ? "record.circle.fill" : "record.circle")
                } else {
                    ProgressView().controlSize(.mini)
                }
                Text(controller.text("录音", "Record"))
            }
            .font(.subheadline.weight(.medium))
            .foregroundColor(draft.recording ? .mdDanger : .mdMuted)
            .padding(.horizontal, 14).frame(minHeight: 36)
            .background(Capsule().fill(draft.recording ? Color.mdDangerSoft : Color.mdSurfaceHover))
            .fixedSize()
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!draft.recordingInitialized)
        .accessibilityLabel(controller.text("本次通话录音", "Record this call"))
        .accessibilityValue(draft.recording ? controller.text("已开启", "On") : controller.text("已关闭", "Off"))
        .accessibilityAddTraits(draft.recording ? .isSelected : [])
        .accessibilityIdentifier("dial-recording-status")
    }

    private func actionRow(callSize: CGFloat) -> some View {
        HStack(spacing: 14) {
            // A typed number can be texted as well as called; before that, pick a contact.
            if canMessage {
                Button { messagingNumber = true } label: {
                    Image(systemName: "message")
                        .font(.title2).frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.dialerSideButtonHeight)
                }
                .accessibilityLabel(controller.text("发短信", "Send Message"))
                .accessibilityIdentifier("dial-message")
            } else {
                Button { showingContacts = true } label: {
                    Image(systemName: "person.crop.circle")
                        .font(.title2).frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.dialerSideButtonHeight)
                }
                .accessibilityLabel(controller.text("选择联系人", "Choose contact"))
            }
            Spacer(minLength: 0)
            // Round green call key, as in the system Phone keypad.
            Button(action: startCall) {
                Group {
                    if callController.busy { ProgressView().tint(.mdOnSolid) }
                    else { Image(systemName: "phone.fill").font(.system(size: callSize * 0.39, weight: .semibold)) }
                }
                .foregroundColor(canDial ? .mdOnSolid : .mdFaint)
                .frame(width: callSize, height: callSize)
                .background(Circle().fill(canDial ? Color.mdCallAnswer : Color.mdSurfaceHover))
            }
            .disabled(!canDial)
            .accessibilityLabel(controller.text("拨打", "Call"))
            .accessibilityIdentifier("dial-call")
            Spacer(minLength: 0)
            Button(action: removeDigit) {
                Image(systemName: "delete.left")
                    .font(.title3).frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.dialerSideButtonHeight)
            }
            // Held down, it goes on deleting, as in Phone.
            .buttonRepeatBehavior(.enabled)
            // Present only once there is something to delete, as in Phone.
            .opacity(draft.number.isEmpty ? 0 : 1)
            .disabled(draft.number.isEmpty)
            .accessibilityHidden(draft.number.isEmpty)
            .accessibilityLabel(controller.text("删除一位", "Delete digit"))
            .accessibilityIdentifier("dial-delete")
        }
        .buttonStyle(.plain).foregroundColor(.mdText)
    }

    private var contactPicker: some View {
        NavigationStack {
            List {
                ForEach(contactsStore.contacts.modemDeckFound(by: contactQuery)) { contact in
                    Section(contact.displayName) {
                        ForEach(Array(contact.phones.enumerated()), id: \.offset) { _, phone in
                            Button {
                                draft.number = phone.destination
                                if !draft.lineSelectionOverridden {
                                    draft.selectedLineID = controller.voiceDialLine(preferredID: contact.preferredLineId)?.id ?? ""
                                }
                                showingContacts = false
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(phone.displayNumber).foregroundColor(.mdText)
                                    Text(controller.phoneLabelText(phone.label)).font(.footnote).foregroundColor(.mdMuted)
                                }
                                .frame(minHeight: 44)
                            }
                        }
                    }
                }
            }
            .searchable(text: $contactQuery, prompt: controller.text("搜索姓名或号码", "Search name or number"))
            .navigationTitle(controller.text("选择联系人", "Choose contact"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(controller.text("取消", "Cancel")) { showingContacts = false }
                }
            }
        }
    }

    /// A line the user picked stays, also while it cannot be used: the call would go out from another SIM.
    private func chooseLine() {
        guard !draft.lineSelectionOverridden else { return }
        draft.selectedLineID = controller.voiceDialLine(preferredID: matchedContact?.preferredLineId)?.id ?? ""
    }
    private func appendDigit(_ digit: String) {
        guard draft.number.count < 64 else { return }
        draft.number.append(digit)
        validationAttempted = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.65)
        ModemDeckDTMFTonePlayer.shared.play(digit)
    }
    private func removeDigit() {
        guard !draft.number.isEmpty else { return }
        draft.number.removeLast()
        validationAttempted = false
        UISelectionFeedbackGenerator().selectionChanged()
    }
    private func loadRecordingPreference() async {
        guard !draft.recordingInitialized else { return }
        do {
            let settings = try await controller.api.recordingSettings()
            if !draft.recordingInitialized { draft.recording = settings.defaultEnabled }
            draft.recordingInitialized = true
            recordingError = ""
        } catch { recordingError = error.localizedDescription }
    }
    private func startCall() {
        validationAttempted = true
        guard canDial, let line = selectedLine else { return }
        let target = dialTarget
        let displayName = matchedContact?.displayName ?? target.original
        Task {
            await callController.start(lineID: line.id, number: target.original, displayName: displayName,
                                       recording: draft.recordingInitialized ? draft.recording : nil,
                                       reportsFailureInline: true)
            // The call is only prepared so far. The server reads its number when it goes out, under another ID; one that
            // it refuses stays, to be completed.
            guard let prepared = callController.call?.callID, callController.errorMessage.isEmpty else { return }
            for await call in callController.$call.values where call?.callID != prepared {
                if call != nil { draft.clear() }
                return
            }
        }
    }
}

/// What a row in a list of calls stands for: one call, or a day's missed ones in a row from one caller, the latest first.
struct ModemDeckCallGroup: Identifiable, Hashable {
    private(set) var calls: [ModemDeckCallRecord]

    /// The first of them: the row stays the same one when they call again.
    var id: String { calls[calls.count - 1].id }
    var latest: ModemDeckCallRecord { calls[0] }
    var unseen: Bool { calls.contains(where: \.unseen) }
    var favorite: Bool { calls.allSatisfy(\.favorite) }

    /// The rows of a list of these calls, the latest on top.
    static func groups(of calls: [ModemDeckCallRecord]) -> [Self] { groups(latestFirst: latestFirst(calls)) }

    static func latestFirst(_ calls: [ModemDeckCallRecord]) -> [(call: ModemDeckCallRecord, date: Date)] {
        calls.map { (call: $0, date: ModemDeckDateText.date($0.startedAt) ?? .distantPast) }.sorted { $0.date > $1.date }
    }

    static func groups(latestFirst: [(call: ModemDeckCallRecord, date: Date)]) -> [Self] {
        var groups: [Self] = [], day = Date.distantPast
        for (call, date) in latestFirst {
            if let last = groups.indices.last, groups[last].sharesCaller(with: call), Calendar.current.isDate(date, inSameDayAs: day) {
                groups[last].calls.append(call)
            } else {
                groups.append(Self(calls: [call]))
                day = date
            }
        }
        return groups
    }

    /// Whether both were missed from one caller on one line. Callers who hide the number may be anybody.
    private func sharesCaller(with call: ModemDeckCallRecord) -> Bool {
        latest.missed && call.missed && latest.lineId == call.lineId && !call.remoteNumber.isEmpty &&
            ModemDeckPhoneIdentity.sameThreadPeer(latest.remoteNumber, call.remoteNumber)
    }

    func isOpen(_ route: ModemDeckRoute?) -> Bool { calls.contains { .call($0.id) == route } }
}

/// What the list of Calls is narrowed to. That decides which missed calls are next to each other, so the page opened from a
/// row asks here as well which calls it is about.
@MainActor
final class ModemDeckCallsFilter: ObservableObject {
    /// `all`, `missed` or `recorded`.
    @Published var kind = "all"
    /// `all`, `incoming` or `outgoing`.
    @Published var direction = "all"
    @Published var lineID = ""
    @Published var favoriteOnly = false
    @Published var query = ""

    /// What the rows are made from.
    private struct Source: Equatable {
        let calls: [ModemDeckCallRecord], recordings: [ModemDeckRecording], contacts: [ModemDeckContact]
        let kind: String, direction: String, lineID: String, favoriteOnly: Bool, query: String
    }
    /// The rows shown last: the page beside the list asks for them as well, and the list whenever it is drawn again.
    private var shown: (source: Source, groups: [ModemDeckCallGroup])?
    /// The calls, latest first, and the names they go by. Working these out takes longest, and no letter typed changes them.
    private var listed: (calls: [ModemDeckCallRecord], contacts: [ModemDeckContact], latestFirst: [(call: ModemDeckCallRecord, date: Date)], names: [String])?

    func groups(in store: ModemDeckCallsStore) -> [ModemDeckCallGroup] {
        let source = Source(calls: store.calls, recordings: store.recordings, contacts: store.contacts,
                            kind: kind, direction: direction, lineID: lineID, favoriteOnly: favoriteOnly, query: query)
        if let shown, shown.source == source { return shown.groups }
        let recorded = Set(store.recordings.map(\.call.id)), search = ModemDeckPeopleSearch(query), (latestFirst, names) = list(store)
        let groups = ModemDeckCallGroup.groups(latestFirst: zip(latestFirst, names).filter { listed, name in
            let call = listed.call
            return (kind == "all" || (kind == "missed" && call.missed) || (kind == "recorded" && recorded.contains(call.id))) &&
                (direction == "all" || call.direction == direction) &&
                (lineID.isEmpty || call.lineId == lineID) &&
                (!favoriteOnly || call.favorite) &&
                (search.isEmpty || search.finds(name: name, number: call.remoteNumber))
        }.map(\.0))
        shown = (source, groups)
        return groups
    }

    /// The row that a call is in. While a filter hides it, that is the one the whole list would show.
    func group(of id: String, in store: ModemDeckCallsStore) -> ModemDeckCallGroup? {
        let named = { (group: ModemDeckCallGroup) in group.calls.contains { $0.id == id } }
        return groups(in: store).first(where: named) ?? ModemDeckCallGroup.groups(latestFirst: list(store).latestFirst).first(where: named)
    }

    private func list(_ store: ModemDeckCallsStore) -> (latestFirst: [(call: ModemDeckCallRecord, date: Date)], names: [String]) {
        if let listed, listed.calls == store.calls, listed.contacts == store.contacts { return (listed.latestFirst, listed.names) }
        let latestFirst = ModemDeckCallGroup.latestFirst(store.calls)
        let names = latestFirst.map { store.contacts.modemDeckContact(id: $0.call.contactId, number: $0.call.remoteNumber)?.displayName ?? $0.call.displayName }
        listed = (store.calls, store.contacts, latestFirst, names)
        return (latestFirst, names)
    }
}

struct ModemDeckCallsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject var filter: ModemDeckCallsFilter
    @ObservedObject private var callController: ModemDeckCallController
    @StateObject private var store: ModemDeckCallsStore
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace
    @Environment(\.modemDeckNavigation) private var navigation
    @Environment(\.modemDeckSelection) private var selectedRoute
    @Environment(\.modemDeckShortScene) private var shortScene
    @State private var selecting = false
    @State private var selectedIDs = Set<String>()
    @State private var batchBusy = false
    @State private var confirmBatchDelete = false

    init(controller: ModemDeckSessionController, filter: ModemDeckCallsFilter) {
        self.controller = controller
        self.filter = filter
        callController = controller.callController
        _store = StateObject(wrappedValue: controller.callsStore)
    }

    private func contact(for call: ModemDeckCallRecord) -> ModemDeckContact? {
        store.contacts.modemDeckContact(id: call.contactId, number: call.remoteNumber)
    }

    private func displayName(for call: ModemDeckCallRecord) -> String {
        contact(for: call)?.displayName ?? call.displayName
    }

    var body: some View {
        let groups = filter.groups(in: store)
        let selectedCalls = groups.filter { selectedIDs.contains($0.id) }.flatMap(\.calls)
        Group {
            if usesSplitWorkspace {
                ModemDeckSplitColumns(controller: controller) {
                    callListColumn(groups)
                } detail: {
                    callDetail
                }
            } else {
                callListColumn(groups)
            }
        }
        .background(Color.mdBackground)
        .task { await store.load() }
        .onChange(of: groups.map(\.id)) { _, visibleIDs in
            guard selecting else { return }
            selectedIDs.formIntersection(Set(visibleIDs))
        }
        .alert(
            controller.text("删除所选通话？", "Delete Selected Calls?"),
            isPresented: $confirmBatchDelete
        ) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("删除", "Delete"), role: .destructive) {
                mutate(.delete, calls: selectedCalls)
            }
        } message: {
            Text(modemDeckCallDeletionMessage(
                controller: controller,
                calls: selectedCalls.count,
                recordings: recordingCount(for: selectedCalls)
            ))
        }
    }

    private func recordingCount(for calls: [ModemDeckCallRecord]) -> Int {
        let ids = Set(calls.map(\.id))
        return store.recordings.filter { ids.contains($0.call.id) }.count
    }

    private func callListColumn(_ groups: [ModemDeckCallGroup]) -> some View {
        VStack(spacing: 0) {
            // The dialer is this page's main action; the header places it last.
            ModemDeckCollectionHeader(
                controller: controller, title: controller.text("通话", "Calls"), query: $filter.query, selecting: selecting
            ) {
                // Short scenes cannot spare a filter row, so the filters join the bar.
                if shortScene { filtersMenu }
                Button { navigation?.path.append(.recordings) } label: {
                    Image(systemName: "waveform")
                }
                .accessibilityLabel(controller.text("录音管理", "Manage recordings"))
            }
            if !shortScene { filterBar }
            callList(groups)
        }
        .background(Color.mdBackground)
        .overlay(alignment: .top) {
            if selecting { callBatchBar(groups) }
        }
        .modemDeckPageNotices(controller, error: store.calls.isEmpty ? "" : store.errorMessage)
    }

    @ViewBuilder
    private var callDetail: some View {
        if case .call(let id) = selectedRoute {
            if let group = filter.group(of: id, in: store) {
                ModemDeckCallDetailView(
                    route: .call(id), group: group, controller: controller, contact: contact(for: group.latest), showsBackButton: false
                )
            }
        } else if let selectedRoute {
            ModemDeckRouteContent(route: selectedRoute, controller: controller, showsBackButton: false)
        } else {
            ModemDeckStateView(
                icon: "tray",
                title: controller.text("选择通话", "Select a call"),
                detail: controller.text("通话详情会显示在这里。", "Call details appear here."),
                fillsPane: true
            )
        }
    }

    private var kindOptions: [ModemDeckSegmentOption] {
        [
            .init(id: "all", title: controller.text("全部", "All")),
            .init(id: "missed", title: controller.text("未接", "Missed")),
            .init(id: "recorded", title: controller.text("有录音", "Recorded"))
        ]
    }

    /// In a short scene the call-kind choice moves into this menu with the other filters.
    private var filtersMenu: some View {
        let kindCount = shortScene && filter.kind != "all" ? 1 : 0
        return ModemDeckCollectionFilters(controller: controller, line: $filter.lineID, favoriteOnly: $filter.favoriteOnly,
            extraCount: (filter.direction == "all" ? 0 : 1) + kindCount,
            clearExtra: {
                filter.direction = "all"
                if shortScene { filter.kind = "all" }
            }, inToolbar: shortScene) {
            if shortScene {
                Picker(controller.text("类型", "Type"), selection: $filter.kind) {
                    ForEach(kindOptions) { Text($0.title).tag($0.id) }
                }
            }
            Picker(controller.text("通话方向", "Direction"), selection: $filter.direction) {
                Text(controller.text("所有方向", "All directions")).tag("all")
                Text(controller.text("呼入", "Incoming")).tag("incoming")
                Text(controller.text("呼出", "Outgoing")).tag("outgoing")
            }
        }
    }

    private var filterBar: some View {
        HStack(spacing: ModemDeckLayout.toolbarGap) {
            ModemDeckSegmentPicker(options: kindOptions, selection: $filter.kind, compact: true)
            filtersMenu
        }
        .modemDeckListFilterBar()
    }

    @ViewBuilder
    private func callList(_ groups: [ModemDeckCallGroup]) -> some View {
        if store.loading && store.calls.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !store.errorMessage.isEmpty && store.calls.isEmpty {
            ModemDeckLoadErrorState(
                controller: controller,
                detail: store.errorMessage
            ) {
                Task { await store.load() }
            }
        } else if groups.isEmpty {
            ScrollView {
                ModemDeckStateView(
                    icon: "phone",
                    title: store.calls.isEmpty
                        ? controller.text("还没有通话记录", "No Call History")
                        : controller.text("没有匹配结果", "No Matches"),
                    detail: store.calls.isEmpty
                        ? controller.text("拨打或接听电话后会显示在这里。", "Placed and received calls appear here.")
                        : controller.text("请调整搜索或筛选条件。", "Adjust the search or filters.")
                )
            }
            .refreshable { await store.load() }
        } else {
            let recorded = Set(store.recordings.map(\.call.id))
            List {
                ForEach(groups) { group in
                    callListRow(group, recorded: group.calls.contains { recorded.contains($0.id) })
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

    private func callListRow(_ group: ModemDeckCallGroup, recorded: Bool) -> some View {
        ModemDeckListRow(
            controller: controller, selecting: selecting,
            selected: selecting ? selectedIDs.contains(group.id) : group.isOpen(selectedRoute),
            enabled: !batchBusy, unread: group.latest.missed ? group.unseen : nil, favorite: group.favorite,
            accessibilityID: "call-\(group.id)",
            deleteMessage: modemDeckCallDeletionMessage(controller: controller, group: group, name: displayName(for: group.latest), recorded: recorded),
            open: {
                if selecting {
                    if !selectedIDs.insert(group.id).inserted { selectedIDs.remove(group.id) }
                } else { navigation?.open(.call(group.latest.id)) }
            },
            beginSelection: { modemDeckAnimated(ModemDeckMotion.selection) { selecting = true; selectedIDs = [group.id] } },
            toggleRead: group.latest.missed ? { try await store.mutate(group.unseen ? .read : .unread, calls: group.calls) } : nil,
            toggleFavorite: { try await store.mutate(group.favorite ? .unfavorite : .favorite, calls: group.calls) },
            delete: { try await store.mutate(.delete, calls: group.calls) }
        ) { actions in
            ModemDeckCallRecordRow(
                group: group, contact: contact(for: group.latest), controller: controller, callController: callController,
                recorded: recorded, contextActions: actions
            )
        }
    }

    private func callBatchBar(_ groups: [ModemDeckCallGroup]) -> some View {
        let rows = groups.filter { selectedIDs.contains($0.id) }
        let selected = rows.flatMap(\.calls)
        let missed = selected.filter(\.missed)
        // Any unread missed call makes "Mark Read" the primary action, as in Messages.
        let missedHasUnread = missed.contains(where: \.unseen)
        let allFavorite = !selected.isEmpty && selected.allSatisfy(\.favorite)

        return ModemDeckBatchActionBar(
            selectedCount: rows.count,
            totalCount: groups.count,
            busy: batchBusy,
            selectedText: controller.text("已选择 %d 项", "%d selected"),
            selectAllText: controller.text("全选", "Select All"),
            clearAllText: controller.text("清除", "Clear"),
            doneText: controller.text("完成", "Done"),
            selectAll: { selectedIDs.modemDeckToggleAll(groups.map(\.id)) },
            done: endCallSelection
        ) {
            // What is for one row only stays in place and is disabled for several, so the bar never reflows. Five buttons are
            // as many as fit beside a detail on an iPad (54 pt each, iPadOS 27.3), so the rest is under "More".
            let call = rows.count == 1 ? rows[0].latest : nil
            ForEach(controller.reachActions(for: call, name: call.map(displayName(for:)) ?? "", navigation: navigation)) { action in
                ModemDeckBatchActionButton(title: action.title, icon: action.icon, disabled: action.disabled || batchBusy) {
                    endCallSelection()
                    action.perform()
                }
            }
            // Read state applies to missed calls; it stays in the bar, disabled for other calls.
            ModemDeckBatchActionButton(
                title: missed.isEmpty || missedHasUnread
                    ? controller.text("标为已读", "Mark Read")
                    : controller.text("标为未读", "Mark Unread"),
                icon: missed.isEmpty || missedHasUnread ? "phone.badge.checkmark" : "phone.badge.waveform",
                disabled: missed.isEmpty || batchBusy || !controller.isOnline
            ) { mutate(missedHasUnread ? .read : .unread, calls: missed) }
            Menu {
                Button {
                    mutate(allFavorite ? .unfavorite : .favorite, calls: selected)
                } label: {
                    Label(allFavorite ? controller.text("取消收藏", "Unfavorite") : controller.text("收藏", "Favorite"),
                          systemImage: allFavorite ? "star.slash" : "star")
                }
                .disabled(!controller.isOnline)
                ForEach(call.map { controller.callCopyItems(name: displayName(for: $0), number: $0.remoteNumber) } ?? []) { item in
                    Button { UIPasteboard.general.string = item.value } label: { Label(item.label, systemImage: "doc.on.doc") }
                }
            } label: {
                ModemDeckBatchToolbarLabel(title: controller.text("更多操作", "More Actions"), icon: "ellipsis")
            }
            .disabled(selected.isEmpty || batchBusy)
            ModemDeckBatchActionButton(
                title: controller.text("删除", "Delete"),
                icon: "trash",
                destructive: true,
                disabled: selected.isEmpty || batchBusy || !controller.isOnline
            ) { confirmBatchDelete = true }
        }
    }

    private func endCallSelection() {
        modemDeckAnimated(ModemDeckMotion.selection) {
            selecting = false
            selectedIDs.removeAll()
        }
    }

    private func mutate(_ action: ModemDeckCallBatchAction, calls: [ModemDeckCallRecord]) {
        guard controller.isOnline, !calls.isEmpty, !batchBusy else { return }
        batchBusy = true
        Task {
            do {
                try await store.mutate(action, calls: calls)
                if action == .delete { endCallSelection() }
                await store.load()
                store.errorMessage = ""
            } catch {
                store.errorMessage = error.localizedDescription
            }
            batchBusy = false
        }
    }
}

/// What is asked before a row of a list of calls is deleted.
@MainActor
func modemDeckCallDeletionMessage(
    controller: ModemDeckSessionController, group: ModemDeckCallGroup, name: String, recorded: Bool
) -> String {
    if group.calls.count > 1 {
        return controller.text(
            "“\(name)”的 \(group.calls.count) 通未接来电将被永久删除。",
            "These \(group.calls.count) missed calls from “\(name)” will be permanently deleted."
        )
    }
    return recorded
        ? controller.text("将永久删除此通话记录及其录音。", "This permanently deletes the call record and its recordings.")
        : controller.text("将永久删除此通话记录。", "This permanently deletes the call record.")
}

/// The server deletes a call's recording segments with the call, so every
/// call-deletion confirmation names the recordings it will remove.
@MainActor
private func modemDeckCallDeletionMessage(
    controller: ModemDeckSessionController,
    calls: Int,
    recordings: Int
) -> String {
    let recordingNoun = recordings == 1 ? "recording" : "recordings"
    if calls == 1 {
        return recordings > 0
            ? controller.text(
                "该通话记录及其 \(recordings) 个录音将被永久删除。",
                "This call record and its \(recordings) \(recordingNoun) will be permanently deleted."
            )
            : controller.text("该通话记录将被永久删除。", "This call record will be permanently deleted.")
    }
    return recordings > 0
        ? controller.text(
            "将永久删除 \(calls) 条通话记录及其 \(recordings) 个录音。",
            "This permanently deletes \(calls) call records and their \(recordings) \(recordingNoun)."
        )
        : controller.text(
            "将永久删除 \(calls) 条通话记录。",
            "This permanently deletes \(calls) call records."
        )
}

extension ModemDeckSessionController {
    /// What there is to copy about the other side of a call: nothing if the number was hidden.
    func callCopyItems(name: String, number: String) -> [ModemDeckCopyItem] {
        number.isEmpty ? [] : [
            ModemDeckCopyItem(label: text("复制联系人", "Copy Contact"), value: name),
            ModemDeckCopyItem(label: text("复制号码", "Copy Number"), value: number)
        ]
    }
}

extension ModemDeckSessionController {
    /// Calling and writing to the other side of a call right from its list, over the line of the call. Both are disabled
    /// without a call and for a hidden number, which cannot be reached.
    func reachActions(for call: ModemDeckCallRecord?, name: String, navigation: ModemDeckSectionNavigation?) -> [ModemDeckContextAction] {
        let number = call?.remoteNumber ?? "", unreachable = number.isEmpty || !isOnline
        return [
            ModemDeckContextAction(
                title: text("呼叫", "Call"), icon: "phone", disabled: unreachable || voiceDialLines.isEmpty || !callController.canStart
            ) { Task { await self.startCall(lineID: call?.lineId, number: number, displayName: name) } },
            ModemDeckContextAction(title: text("发短信", "Send Message"), icon: "message", disabled: unreachable) {
                navigation?.open(.writeTo(number: number, contactID: call?.contactId, lineID: call?.lineId))
            }
        ]
    }

    /// Making a contact of a number that is nobody's yet, or putting it into one that is there.
    func savingActions(for number: String, saved: Bool, navigation: ModemDeckSectionNavigation?) -> [ModemDeckHeaderAction] {
        guard let navigation, !saved, ModemDeckPhoneIdentity.canBeSaved(number) else { return [] }
        return [
            ModemDeckHeaderAction(
                id: "new-contact", icon: "person.badge.plus", title: text("新建联系人", "New Contact"), disabled: !isOnline
            ) { navigation.form = .contact(nil, number: number) },
            ModemDeckHeaderAction(
                id: "add-to-contact", icon: "person.crop.circle.badge.plus", title: text("加入已有联系人", "Add to Existing Contact"),
                disabled: !isOnline
            ) { navigation.form = .addNumber(number) }
        ]
    }
}

/// Whose number it is. Whoever is chosen opens with the number added, to be looked at and saved.
struct ModemDeckAddNumberView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var store: ModemDeckContactsStore
    let number: String
    @Environment(\.dismiss) private var dismiss
    @State private var contact: ModemDeckContact?
    @State private var query = ""

    init(controller: ModemDeckSessionController, number: String) {
        self.controller = controller
        store = controller.contactsStore
        self.number = number
    }

    var body: some View {
        if let contact {
            ModemDeckContactEditor(controller: controller, contact: contact, number: number) { _ in }
        } else {
            NavigationStack {
                List(store.contacts.modemDeckFound(by: query)) { contact in
                    Button { self.contact = contact } label: {
                        HStack(spacing: ModemDeckLayout.listAvatarTextSpacing) {
                            ModemDeckAvatar(name: contact.displayName, avatarSource: contact.avatar, size: ModemDeckLayout.controlVisualSize)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(contact.displayName).foregroundColor(.mdText)
                                Text(contact.primaryPhone?.displayNumber ?? "").font(.footnote).foregroundColor(.mdMuted)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: ModemDeckLayout.controlHitSize, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("add-number-\(contact.id)")
                }
                .scrollContentBackground(.hidden)
                .background(Color.mdBackground)
                .searchable(text: $query, prompt: controller.text("搜索姓名或号码", "Search name or number"))
                .navigationTitle(controller.text("加入已有联系人", "Add to Existing Contact"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(controller.text("取消", "Cancel")) { dismiss() }
                    }
                }
            }
            .tint(.mdAccent)
        }
    }
}

struct ModemDeckCallRecordRow: View {
    let group: ModemDeckCallGroup
    var contact: ModemDeckContact? = nil
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject var callController: ModemDeckCallController
    var recorded = false
    var contextActions: [ModemDeckContextAction] = []
    @Environment(\.modemDeckRowsShowTimeOnly) private var rowsShowTimeOnly
    @Environment(\.modemDeckNavigation) private var navigation

    private var call: ModemDeckCallRecord { group.latest }

    private var line: ModemDeckLine? { controller.bootstrap?.listedLine(id: group.latest.lineId) }

    private var displayName: String {
        contact?.displayName ?? call.displayName
    }

    private var contactBound: Bool {
        contact != nil || !(call.contactId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    var body: some View {
        HStack(alignment: .center, spacing: ModemDeckLayout.listAvatarTextSpacing) {
            ModemDeckCommunicationAvatar(
                channel: .call,
                name: displayName,
                address: call.remoteNumber,
                avatarSource: contact?.avatar,
                contactBound: contactBound,
                size: ModemDeckLayout.listAvatarSize
            )
            ModemDeckRowText(
                time: Text(rowsShowTimeOnly
                    ? controller.timeOfDayText(call.startedAt)
                    : controller.compactDateText(call.startedAt)),
                line: line, recorded: recorded ? controller.text("有录音", "Recorded") : nil, favorite: group.favorite
            ) {
                let count = group.calls.count
                // A name that is too long is cut in its middle, so that the count stays.
                Text(count > 1 ? "\(displayName) (\(count))" : displayName)
                    .truncationMode(count > 1 ? .middle : .tail)
                    .accessibilityLabel(count > 1 ? controller.text("\(displayName)，\(count) 通", "\(displayName), \(count) calls") : displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(call.missed ? .mdDanger : .mdText)
            } detail: {
                HStack(spacing: 7) {
                    Image(systemName: directionIcon)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(call.missed ? .mdDanger : .mdMuted)
                        .accessibilityLabel(directionText)
                        .accessibilityHidden(!showsNumber)
                    // Without a contact the number is already the title, if there is one; say what kind of call it was.
                    Text(showsNumber ? call.remoteNumber : directionText)
                        .font(.footnote)
                        .foregroundColor(.mdMuted)
                }
            }
        }
        .padding(.horizontal, ModemDeckLayout.listHorizontalPadding)
        .frame(minHeight: ModemDeckLayout.listRowMinHeight)
        .contentShape(Rectangle())
        .modemDeckCopyMenu(
            controller.callCopyItems(name: displayName, number: call.remoteNumber),
            first: call.remoteNumber.isEmpty ? [] : controller.reachActions(for: call, name: displayName, navigation: navigation),
            actions: contextActions
        )
    }

    private var showsNumber: Bool { !call.remoteNumber.isEmpty && displayName != call.remoteNumber }

    private var directionIcon: String { call.outcomeIcon }

    private var directionText: String { call.outcomeText(controller.text) }
}

struct ModemDeckRecordingsView: View {
    @ObservedObject var controller: ModemDeckSessionController
    @StateObject private var store: ModemDeckCallsStore
    @Environment(\.modemDeckUsesSplitWorkspace) private var usesSplitWorkspace
    @Environment(\.modemDeckNavigation) private var navigation
    @Environment(\.modemDeckSelection) private var selectedRoute
    @Environment(\.modemDeckShortScene) private var shortScene
    @State private var query = ""
    @State private var lineFilter = ""
    @State private var favoriteOnly = false
    @State private var selecting = false
    @State private var selectedIDs = Set<String>()
    @State private var batchBusy = false
    @State private var confirmBatchDelete = false

    /// Side by side, Recordings replaces the Calls page instead of being pushed into its
    /// detail column, and this returns to Calls.
    var close: (() -> Void)?

    init(controller: ModemDeckSessionController, close: (() -> Void)? = nil) {
        self.controller = controller
        self.close = close
        _store = StateObject(wrappedValue: controller.callsStore)
    }

    private var filteredRecordings: [ModemDeckRecording] {
        let search = ModemDeckPeopleSearch(query)
        return store.recordings.filter { recording in
            (lineFilter.isEmpty || recording.call.lineId == lineFilter) &&
                (!favoriteOnly || recording.favorite) &&
                (search.isEmpty || search.finds(name: displayName(for: recording), number: recording.call.remoteNumber))
        }
    }

    private var selectedRecording: ModemDeckRecording? {
        store.recordings.first { .recording($0.id) == selectedRoute }
    }

    private var selectedRecordings: [ModemDeckRecording] {
        filteredRecordings.filter { selectedIDs.contains($0.id) }
    }

    private func contact(for recording: ModemDeckRecording) -> ModemDeckContact? {
        store.contacts.modemDeckContact(
            id: recording.call.contactId,
            number: recording.call.remoteNumber
        )
    }

    private func displayName(for recording: ModemDeckRecording) -> String {
        contact(for: recording)?.displayName ?? recording.call.displayName
    }

    var body: some View {
        Group {
            if usesSplitWorkspace {
                ModemDeckSplitColumns(controller: controller) {
                    recordingListColumn
                } detail: {
                    recordingDetail
                }
            } else {
                recordingListColumn
            }
        }
        .background(Color.mdBackground)
        .task { await store.load() }
        .onChange(of: filteredRecordings.map(\.id)) { _, visibleIDs in
            guard selecting else { return }
            selectedIDs.formIntersection(Set(visibleIDs))
        }
        .alert(
            controller.text("删除所选录音？", "Delete Selected Recordings?"),
            isPresented: $confirmBatchDelete
        ) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("删除", "Delete"), role: .destructive) {
                mutateSelectedRecordings(.delete)
            }
        } message: {
            Text(controller.text(
                "将永久删除 \(selectedRecordings.count) 条录音。",
                "This permanently deletes \(selectedRecordings.count) \(selectedRecordings.count == 1 ? "recording" : "recordings")."
            ))
        }
    }

    private var recordingListColumn: some View {
        VStack(spacing: 0) {
            ModemDeckCollectionHeader(
                controller: controller, title: controller.text("录音管理", "Recordings"), query: $query, selecting: selecting,
                showsSettings: false
            ) {
                // Short scenes cannot spare a filter row, so the filters join the bar.
                if shortScene { recordingFilters(inToolbar: true) }
            }
            if !shortScene {
                HStack(spacing: ModemDeckLayout.toolbarGap) {
                    Text(controller.text("\(filteredRecordings.count) 条录音", "\(filteredRecordings.count) \(filteredRecordings.count == 1 ? "recording" : "recordings")"))
                        .font(.subheadline).foregroundColor(.mdMuted)
                    Spacer(minLength: 0)
                    recordingFilters(inToolbar: false)
                }
                .modemDeckListFilterBar()
            }

            recordingList
        }
        .background(Color.mdBackground)
        .toolbar {
            if let close, !selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: close) {
                        Image(systemName: "chevron.backward")
                    }
                    .accessibilityLabel(controller.text("通话", "Calls"))
                    .accessibilityIdentifier("recordings-close")
                }
            }
        }
        .overlay(alignment: .top) {
            if selecting { recordingBatchBar() }
        }
        .modemDeckPageNotices(controller, error: store.recordings.isEmpty ? "" : store.errorMessage)
    }

    private func recordingFilters(inToolbar: Bool) -> some View {
        ModemDeckCollectionFilters(controller: controller, line: $lineFilter, favoriteOnly: $favoriteOnly,
            inToolbar: inToolbar) {}
    }

    @ViewBuilder
    private var recordingDetail: some View {
        if let recording = selectedRecording, let navigation {
            ModemDeckRecordingDetailView(
                recording: recording,
                player: navigation.player(for: recording, api: controller.api),
                controller: controller,
                contact: contact(for: recording),
                showsBackButton: false,
                onChanged: reloadRecordings,
                onDeleted: handleDeletedRecording
            )
        } else {
            ModemDeckStateView(
                icon: "tray",
                title: controller.text("选择录音", "Select a recording"),
                fillsPane: true
            )
        }
    }

    @ViewBuilder
    private var recordingList: some View {
        if store.loading && store.recordings.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !store.errorMessage.isEmpty && store.recordings.isEmpty {
            ModemDeckLoadErrorState(
                controller: controller,
                detail: store.errorMessage
            ) {
                Task { await store.load() }
            }
        } else if filteredRecordings.isEmpty {
            ScrollView {
                ModemDeckStateView(
                    icon: "waveform",
                    title: store.recordings.isEmpty
                        ? controller.text("还没有录音", "No Recordings")
                        : controller.text("没有匹配结果", "No Matches"),
                    detail: store.recordings.isEmpty
                        ? controller.text("启用通话录音后会显示在这里。", "Recorded calls appear here.")
                        : controller.text("请调整搜索或筛选条件。", "Adjust the search or filters.")
                )
            }
            .refreshable { await store.load() }
        } else {
            List {
                ForEach(filteredRecordings) { recording in
                    recordingListRow(recording)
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

    private func recordingListRow(_ recording: ModemDeckRecording) -> some View {
        ModemDeckListRow(
            controller: controller, selecting: selecting,
            selected: selecting ? selectedIDs.contains(recording.id) : selectedRoute == .recording(recording.id),
            enabled: !batchBusy, favorite: recording.favorite,
            accessibilityID: "recording-\(recording.id)",
            deleteMessage: controller.text("将永久删除此录音。", "This permanently deletes this recording."),
            open: {
                if selecting {
                    if !selectedIDs.insert(recording.id).inserted { selectedIDs.remove(recording.id) }
                } else { navigation?.open(.recording(recording.id)) }
            },
            beginSelection: { modemDeckAnimated(ModemDeckMotion.selection) { selecting = true; selectedIDs = [recording.id] } },
            toggleFavorite: { try await store.mutate(recording.favorite ? .unfavorite : .favorite, recordings: [recording]) },
            delete: { try await store.mutate(.delete, recordings: [recording]) }
        ) { actions in
            ModemDeckRecordingRow(
                recording: recording, contact: contact(for: recording), controller: controller,
                contextActions: actions
            )
        }
    }

    private func recordingBatchBar() -> some View {
        let selected = selectedRecordings
        let allFavorite = !selected.isEmpty && selected.allSatisfy(\.favorite)

        return ModemDeckBatchActionBar(
            selectedCount: selected.count,
            totalCount: filteredRecordings.count,
            busy: batchBusy,
            selectedText: controller.text("已选择 %d 项", "%d selected"),
            selectAllText: controller.text("全选", "Select All"),
            clearAllText: controller.text("清除", "Clear"),
            doneText: controller.text("完成", "Done"),
            selectAll: toggleAllRecordings,
            done: endRecordingSelection
        ) {
            // Copy stays in place and only enables for a single item, so the bar never reflows.
            ModemDeckBatchCopyMenu(controller: controller, items: selected.count == 1 ? selected.first.map { recording in
                controller.callCopyItems(name: displayName(for: recording), number: recording.call.remoteNumber)
            } ?? [] : [])
            ModemDeckBatchActionButton(
                title: allFavorite
                    ? controller.text("取消收藏", "Unfavorite")
                    : controller.text("收藏", "Favorite"),
                icon: allFavorite ? "star.slash" : "star",
                disabled: selected.isEmpty || batchBusy || !controller.isOnline
            ) { mutateSelectedRecordings(allFavorite ? .unfavorite : .favorite) }
            ModemDeckBatchActionButton(
                title: controller.text("删除", "Delete"),
                icon: "trash",
                destructive: true,
                disabled: selected.isEmpty || batchBusy || !controller.isOnline
            ) { confirmBatchDelete = true }
        }
    }

    private func toggleAllRecordings() {
        selectedIDs.modemDeckToggleAll(filteredRecordings.map(\.id))
    }

    private func endRecordingSelection() {
        modemDeckAnimated(ModemDeckMotion.selection) {
            selecting = false
            selectedIDs.removeAll()
        }
    }

    private func mutateSelectedRecordings(_ action: ModemDeckRecordingBatchAction) {
        let recordings = selectedRecordings
        guard controller.isOnline, !recordings.isEmpty, !batchBusy else { return }
        batchBusy = true
        Task {
            do {
                try await store.mutate(action, recordings: recordings)
                if action == .delete { endRecordingSelection() }
                await store.load()
                store.errorMessage = ""
            } catch {
                store.errorMessage = error.localizedDescription
            }
            batchBusy = false
        }
    }

    private func reloadRecordings() {
        Task { await store.load() }
    }

    private func handleDeletedRecording(_ id: String) {
        selectedIDs.remove(id)
        reloadRecordings()
    }
}

private extension ModemDeckRecordingSegment {
    var endedEarly: Bool {
        status == "ready" && failureCode?.isEmpty == false
    }

    /// Why it cannot be played.
    func unplayableText(_ text: (String, String) -> String) -> String {
        switch status {
        case "pending": return text("等待录音", "Waiting to Record")
        case "recording": return text("录音中", "Recording")
        case "failed": return text("录音失败", "Recording Failed")
        default: return text("不可播放", "Unavailable")
        }
    }
}

private struct ModemDeckRecordingEarlyEndBadge: View {
    let segment: ModemDeckRecordingSegment
    @ObservedObject var controller: ModemDeckSessionController

    var body: some View {
        if segment.endedEarly {
            Text(controller.text("录音提前结束", "Ended Early"))
                .font(.caption.weight(.semibold))
                .foregroundColor(.mdMuted)
                .padding(.horizontal, ModemDeckSpacing.xs)
                .frame(minHeight: ModemDeckLayout.badgeMinHeight)
                .background(Color.mdSurfaceHover)
                .clipShape(Capsule())
        }
    }
}

struct ModemDeckRecordingRow: View {
    let recording: ModemDeckRecording
    var contact: ModemDeckContact? = nil
    @ObservedObject var controller: ModemDeckSessionController
    var contextActions: [ModemDeckContextAction] = []

    private var line: ModemDeckLine? { controller.bootstrap?.listedLine(id: recording.call.lineId) }

    private var displayName: String {
        contact?.displayName ?? recording.call.displayName
    }

    private var contactBound: Bool {
        contact != nil || !(recording.call.contactId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    var body: some View {
        HStack(alignment: .center, spacing: ModemDeckLayout.listAvatarTextSpacing) {
            ModemDeckCommunicationAvatar(
                channel: .recording,
                name: displayName,
                address: recording.call.remoteNumber,
                avatarSource: contact?.avatar,
                contactBound: contactBound,
                muted: !recording.playable,
                size: ModemDeckLayout.listAvatarSize
            )
            VStack(alignment: .leading, spacing: 4) {
                ModemDeckRowText(
                    time: Text(controller.compactDateText(recording.segment.createdAt)),
                    line: line, favorite: recording.favorite
                ) {
                    Text(displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.mdText)
                } detail: {
                    HStack(spacing: 7) {
                        Image(systemName: "waveform")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(recording.playable ? .mdBlue : .mdFaint)
                            .accessibilityHidden(true)
                        Text(ModemDeckDateText.duration(recording.segment.durationMs / 1_000))
                            .font(.footnote)
                            .foregroundColor(.mdMuted)
                    }
                }
                ModemDeckRecordingEarlyEndBadge(segment: recording.segment, controller: controller)
            }
        }
        .padding(.horizontal, ModemDeckLayout.listHorizontalPadding)
        .frame(minHeight: ModemDeckLayout.listRowMinHeight)
        .contentShape(Rectangle())
        .modemDeckCopyMenu(controller.callCopyItems(name: displayName, number: recording.call.remoteNumber), actions: contextActions)
    }
}

private struct ModemDeckDetailCard<Content: View>: View {
    let title: String
    let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title.uppercased())
                .font(.caption2.weight(.bold))
                .tracking(0.6)
                .foregroundColor(.mdFaint)
                .padding(.horizontal, ModemDeckSpacing.xxs)
                .padding(.bottom, 7)
            VStack(spacing: 0) { content }
                .background(Color.mdSurface)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.mdBorder, lineWidth: ModemDeckStroke.regular)
                )
        }
    }
}

private struct ModemDeckDetailAction: View {
    let title: String
    let icon: String
    var prominent = false
    var busy = false

    var body: some View {
        // Contact-card style action tile: symbol above a short label.
        VStack(spacing: 4) {
            if busy {
                ProgressView().tint(prominent ? .mdOnAccent : .mdAccent)
                    .frame(minHeight: 22)
            } else {
                Image(systemName: icon)
                    .symbolVariant(.fill)
                    .font(.title3.weight(.semibold))
                    .frame(minHeight: 22)
            }
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundColor(prominent ? .mdOnAccent : .mdAccent)
        .padding(.vertical, ModemDeckSpacing.xs)
        .frame(maxWidth: .infinity, minHeight: 58)
        .background(prominent ? Color.mdAccent : Color.mdSurface)
        .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.medium))
        .overlay(
            RoundedRectangle.modemDeck(ModemDeckRadius.medium)
                .stroke(prominent ? Color.clear : Color.mdBorder, lineWidth: ModemDeckStroke.thin)
        )
        .accessibilityElement(children: .combine)
    }
}

/// Calls or writes to the other side of a call. A hidden number cannot be reached.
private struct ModemDeckReachBackButtons: View {
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject var callController: ModemDeckCallController
    let name: String
    let number: String
    let contactID: String?
    let lineID: String

    var body: some View {
        if !number.isEmpty {
            HStack(spacing: 10) {
                Button {
                    Task { await controller.startCall(lineID: lineID, number: number, displayName: name) }
                } label: {
                    ModemDeckDetailAction(
                        title: controller.text("呼叫", "Call"),
                        icon: "phone.fill",
                        prominent: true,
                        busy: callController.busy
                    )
                }
                .buttonStyle(.plain)
                .disabled(controller.voiceDialLines.isEmpty || !callController.canStart || !controller.isOnline)

                NavigationLink(value: ModemDeckRoute.writeTo(number: number, contactID: contactID, lineID: lineID)) {
                    ModemDeckDetailAction(
                        title: controller.text("短信", "Message"),
                        icon: "message.fill"
                    )
                }
                .buttonStyle(.plain)
                .disabled(!controller.isOnline)
            }
        }
    }
}

/// The page of a row of a list of calls: one call, or the missed ones that share the row.
struct ModemDeckCallDetailView: View {
    let route: ModemDeckRoute
    let group: ModemDeckCallGroup
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var store: ModemDeckCallsStore
    @ObservedObject private var callController: ModemDeckCallController
    let contact: ModemDeckContact?
    let showsBackButton: Bool
    @Environment(\.presentationMode) private var presentationMode
    @Environment(\.modemDeckNavigation) private var navigation
    @State private var mutationBusy = false
    @State private var mutationError = ""
    @State private var confirmDelete = false

    init(route: ModemDeckRoute, group: ModemDeckCallGroup, controller: ModemDeckSessionController, contact: ModemDeckContact?, showsBackButton: Bool) {
        self.route = route
        self.group = group
        self.controller = controller
        _store = ObservedObject(wrappedValue: controller.callsStore)
        _callController = ObservedObject(wrappedValue: controller.callController)
        self.contact = contact
        self.showsBackButton = showsBackButton
    }

    private var call: ModemDeckCallRecord { group.latest }

    private var recordings: [ModemDeckRecording] {
        store.recordings.filter { recording in group.calls.contains { $0.id == recording.call.id } }
    }

    private var line: ModemDeckLine? {
        controller.bootstrap?.catalogLine(id: call.lineId)
    }

    private var displayName: String {
        contact?.displayName ?? call.displayName
    }

    private var contactBound: Bool {
        contact != nil || !(call.contactId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    var body: some View {
        VStack(spacing: 0) {
            ModemDeckIdentityHeader(
                title: displayName,
                subtitle: call.remoteNumber,
                avatarSource: contact?.avatar,
                channel: .call,
                contactBound: contactBound,
                showsBackButton: showsBackButton,
                backTitle: controller.text("返回通话", "Back to calls"),
                moreActionsTitle: controller.text("更多操作", "More actions"),
                actions: callHeaderActions,
                copyItems: controller.callCopyItems(name: displayName, number: call.remoteNumber)
            )

            if !mutationError.isEmpty {
                ModemDeckInlineError(message: mutationError)
                    .padding(.horizontal, ModemDeckSpacing.md)
                    .padding(.top, ModemDeckSpacing.xs)
            }

            ScrollView {
                VStack(spacing: 18) {
                    ModemDeckReachBackButtons(
                        controller: controller, callController: callController, name: displayName,
                        number: call.remoteNumber, contactID: call.contactId, lineID: call.lineId
                    )

                    ModemDeckDetailCard(title: controller.text("通话详情", "Call Details")) {
                        ModemDeckValueRow(
                            title: controller.text("方向", "Direction"),
                            value: directionText,
                            icon: directionIcon,
                            valueColor: call.missed ? .mdDanger : .mdMuted
                        )
                        ModemDeckRowDivider()
                        ModemDeckValueRow(
                            title: controller.text("时间", "Time"),
                            value: group.calls.map { controller.dateText($0.startedAt) }.joined(separator: "\n"),
                            icon: "clock"
                        )
                        ModemDeckRowDivider()
                        ModemDeckValueRow(
                            title: controller.text("时长", "Duration"),
                            value: ModemDeckDateText.duration(call.durationSeconds),
                            icon: "timer"
                        )
                        ModemDeckRowDivider()
                        ModemDeckValueRow(
                            title: controller.text("线路", "Line"),
                            value: line?.displayName ?? call.lineId,
                            icon: "simcard"
                        )
                        if let failure = call.failureCode, !failure.isEmpty {
                            ModemDeckRowDivider()
                            ModemDeckValueRow(
                                title: controller.text("失败原因", "Failure"),
                                value: ModemDeckAPIError.callFailure(code: failure),
                                icon: "exclamationmark.triangle",
                                valueColor: .mdDanger
                            )
                        }
                    }

                    if !recordings.isEmpty {
                        ModemDeckDetailCard(title: controller.text("录音", "Recordings")) {
                            ForEach(Array(recordings.enumerated()), id: \.element.id) { index, recording in
                                if index > 0 { ModemDeckRowDivider() }
                                NavigationLink(value: ModemDeckRoute.recording(recording.id)) {
                                    HStack(spacing: 12) {
                                        Image(systemName: recording.playable ? "waveform.circle.fill" : "waveform.circle")
                                            .font(.system(size: 22))
                                            .foregroundColor(recording.playable ? .mdBlue : .mdFaint)
                                            .frame(width: ModemDeckLayout.recordingIconWidth)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(controller.text(
                                                "录音片段 \(recording.segment.segmentIndex)",
                                                "Segment \(recording.segment.segmentIndex)"
                                            ))
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundColor(.mdText)
                                            Text(ModemDeckDateText.duration(recording.segment.durationMs / 1_000))
                                                .font(.footnote)
                                                .foregroundColor(.mdMuted)
                                            ModemDeckRecordingEarlyEndBadge(segment: recording.segment, controller: controller)
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 58)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .frame(maxWidth: ModemDeckLayout.readableContentWidth)
                .padding(ModemDeckSpacing.md)
                .frame(maxWidth: .infinity)
            }
            .background(Color.mdBackground)
        }
        .modemDeckPageNotices(controller)
        // Opening missed calls has seen them, as in Phone; the Calls badge clears with it. So has one more that comes in
        // meanwhile. Marked as unread after that, they stay so.
        .task(id: store.calls) {
            guard controller.isOnline, let navigation else { return }
            let new = navigation.unknown(Set(store.calls.map(\.id)), on: route)
            if group.calls.contains(where: { $0.unseen && new.contains($0.id) }) { mutateCall(.read) }
        }
        .alert(
            controller.text("删除通话记录？", "Delete Call Record?"),
            isPresented: $confirmDelete
        ) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("删除", "Delete"), role: .destructive) { deleteCall() }
        } message: {
            Text(modemDeckCallDeletionMessage(controller: controller, group: group, name: displayName, recorded: !recordings.isEmpty))
        }
    }

    private var callHeaderActions: [ModemDeckHeaderAction] {
        var items = controller.savingActions(for: call.remoteNumber, saved: contactBound, navigation: navigation)
        if call.missed {
            items.append(ModemDeckHeaderAction(
                id: "read",
                icon: group.unseen ? "envelope.open" : "envelope.badge",
                title: group.unseen
                    ? controller.text("标为已读", "Mark Read")
                    : controller.text("标为未读", "Mark Unread"),
                disabled: mutationBusy || !controller.isOnline
            ) { mutateCall(group.unseen ? .read : .unread) })
        }
        items.append(ModemDeckHeaderAction(
            id: "favorite",
            icon: group.favorite ? "star.fill" : "star",
            title: group.favorite
                ? controller.text("取消收藏", "Unfavorite")
                : controller.text("收藏", "Favorite"),
            color: group.favorite ? .mdFavorite : .mdMuted,
            disabled: mutationBusy || !controller.isOnline
        ) { mutateCall(group.favorite ? .unfavorite : .favorite) })
        items.append(ModemDeckHeaderAction(
            id: "delete",
            icon: "trash",
            title: controller.text("删除通话", "Delete call"),
            color: .mdDanger,
            disabled: mutationBusy || !controller.isOnline,
            destructive: true
        ) { confirmDelete = true })
        return items
    }

    private var directionText: String { call.outcomeText(controller.text) }

    private var directionIcon: String { call.outcomeIcon }

    private func mutateCall(_ action: ModemDeckCallBatchAction) {
        guard controller.isOnline, !mutationBusy else { return }
        mutationBusy = true
        mutationError = ""
        Task {
            do {
                try await store.mutate(action, calls: group.calls)
            } catch {
                mutationError = error.localizedDescription
            }
            mutationBusy = false
        }
    }

    private func deleteCall() {
        guard controller.isOnline, !mutationBusy else { return }
        mutationBusy = true
        mutationError = ""
        Task {
            do {
                try await store.mutate(.delete, calls: group.calls)
                if showsBackButton { presentationMode.wrappedValue.dismiss() }
            } catch {
                mutationError = error.localizedDescription
                mutationBusy = false
            }
        }
    }
}

@MainActor
final class ModemDeckRecordingPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var loading = false
    @Published private(set) var playing = false
    @Published var errorMessage = ""

    private let api: ModemDeckAPIClient
    private let callID: String
    private let segmentID: String
    /// The recording is read once, to be played and to be shared.
    private var download: Task<Data, Error>?
    private var player: AVAudioPlayer?
    /// Holds the file that is shared, as long as the page is open.
    private var sharedFolder: URL?
    /// Whether to play once loaded.
    private var wanted = false
    /// True while this player holds the media session it activated.
    private var ownsPlaybackSession = false

    init(api: ModemDeckAPIClient, callID: String, segmentID: String) {
        self.api = api
        self.callID = callID
        self.segmentID = segmentID
    }

    var isLoaded: Bool { player != nil }
    var currentTime: TimeInterval { player?.currentTime ?? 0 }
    var duration: TimeInterval { player?.duration ?? 0 }

    /// Seeks within the loaded recording; the UI only offers seeking after the first load.
    func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = min(max(0, time), player.duration)
        objectWillChange.send()
    }

    func skip(by seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    func pause() {
        wanted = false
        guard let player, player.isPlaying else { return }
        player.pause()
        playing = false
        deactivatePlaybackSession()
    }

    private func play(_ player: AVAudioPlayer) {
        activatePlaybackSession()
        playing = player.play()
    }

    func toggle() {
        if let player {
            if player.isPlaying { pause() } else { play(player) }
            return
        }
        wanted = true
        guard !loading else { return }
        loading = true
        errorMessage = ""
        Task {
            do {
                let player = try AVAudioPlayer(data: try await audio())
                player.delegate = self
                player.prepareToPlay()
                self.player = player
                if wanted { play(player) }
            } catch {
                ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
                errorMessage = error.localizedDescription
            }
            loading = false
        }
    }

    private func audio() async throws -> Data {
        let download = download ?? Task { [api, callID, segmentID] in try await api.recordingAudio(callID: callID, segmentID: segmentID) }
        self.download = download
        do { return try await download.value } catch {
            self.download = nil
            throw error
        }
    }

    /// The recording as a file with this name, or nil if it could not be read, which `errorMessage` tells.
    func file(named name: String) async -> URL? {
        errorMessage = ""
        do {
            let audio = try await audio()
            let folder = sharedFolder ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            sharedFolder = folder
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: name)
            try audio.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return file
        } catch {
            ModemDeckDiagnostics.shared.record(.app, "operation_failed", error: error)
            errorMessage = error.localizedDescription
            return nil
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.playing = false
            self?.deactivatePlaybackSession()
        }
    }

    /// Calls leave the shared session in playAndRecord/voiceChat, which routes
    /// playback to the receiver; the default category obeys the silent switch.
    /// Recordings use media playback unless CallKit owns a live call session.
    private func activatePlaybackSession() {
        guard !ModemDeckCallAudioSession.callAudioActive else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            ownsPlaybackSession = true
        } catch {
            ModemDeckDiagnostics.shared.record(.audio, "recording_session_failed", error: error)
        }
    }

    /// Lets other apps resume after a pause, the end, or leaving the screen.
    private func deactivatePlaybackSession() {
        guard ownsPlaybackSession else { return }
        ownsPlaybackSession = false
        Self.releasePlaybackSession()
    }

    deinit {
        // The page was closed, possibly mid-playback; the player stops
        // with this object, so hand the session back as well.
        player?.stop()
        if ownsPlaybackSession { Self.releasePlaybackSession() }
        if let sharedFolder { try? FileManager.default.removeItem(at: sharedFolder) }
    }

    private nonisolated static func releasePlaybackSession() {
        guard !ModemDeckCallAudioSession.callAudioActive else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            ModemDeckDiagnostics.shared.record(.audio, "playback_session_release_failed", error: error)
        }
    }
}

extension ModemDeckRecording {
    /// What its file is called for whoever gets it: whom the call was with and when, not the number of a segment on the server.
    func fileName(with name: String) -> String {
        // Characters that a file name cannot have on every system. The longest name of a contact would not fit either.
        let person = name.prefix(50).map { "/\\:*?\"<>|".contains($0) || $0.isNewline ? "-" : $0 }
        let recorded = DateFormatter()
        recorded.locale = Locale(identifier: "en_US_POSIX")
        recorded.dateFormat = "yyyy-MM-dd HH.mm"
        let when = ModemDeckDateText.date(segment.createdAt).map { " " + recorded.string(from: $0) } ?? ""
        return String(person) + when + (segment.segmentIndex > 1 ? " (\(segment.segmentIndex))" : "") + ".ogg"
    }
}

/// The system's sheet that hands a file to somebody or to another app.
private struct ModemDeckShareSheet: UIViewControllerRepresentable {
    let file: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [file], applicationActivities: nil)
    }

    func updateUIViewController(_ sheet: UIActivityViewController, context: Context) {}
}

struct ModemDeckRecordingDetailView: View {
    private let initialRecording: ModemDeckRecording
    @ObservedObject private var store: ModemDeckCallsStore

    private var recording: ModemDeckRecording {
        store.recordings.first(where: { $0.id == initialRecording.id }) ?? initialRecording
    }
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject private var callController: ModemDeckCallController
    let contact: ModemDeckContact?
    let showsBackButton: Bool
    let onChanged: () -> Void
    let onDeleted: (String) -> Void
    @ObservedObject private var player: ModemDeckRecordingPlayer
    @Environment(\.presentationMode) private var presentationMode
    @Environment(\.modemDeckNavigation) private var navigation
    @State private var favorite: Bool
    @State private var mutationBusy = false
    @State private var mutationError = ""
    @State private var confirmDelete = false
    @State private var preparingFile = false
    @State private var sharedFile: URL?

    init(
        recording: ModemDeckRecording,
        player: ModemDeckRecordingPlayer,
        controller: ModemDeckSessionController,
        contact: ModemDeckContact? = nil,
        showsBackButton: Bool = true,
        onChanged: @escaping () -> Void = {},
        onDeleted: @escaping (String) -> Void = { _ in }
    ) {
        initialRecording = recording
        _store = ObservedObject(wrappedValue: controller.callsStore)
        self.controller = controller
        _callController = ObservedObject(wrappedValue: controller.callController)
        self.contact = contact
        self.showsBackButton = showsBackButton
        self.onChanged = onChanged
        self.onDeleted = onDeleted
        self.player = player
        _favorite = State(initialValue: recording.favorite)
    }

    private var line: ModemDeckLine? {
        controller.bootstrap?.catalogLine(id: recording.call.lineId)
    }

    private var displayName: String {
        contact?.displayName ?? recording.call.displayName
    }

    private var contactBound: Bool {
        contact != nil || !(recording.call.contactId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    var body: some View {
        VStack(spacing: 0) {
            ModemDeckIdentityHeader(
                title: displayName,
                subtitle: recording.call.remoteNumber,
                avatarSource: contact?.avatar,
                channel: .recording,
                contactBound: contactBound,
                showsBackButton: showsBackButton,
                backTitle: controller.text("返回录音", "Back to recordings"),
                moreActionsTitle: controller.text("更多操作", "More actions"),
                actions: recordingHeaderActions,
                copyItems: controller.callCopyItems(name: displayName, number: recording.call.remoteNumber)
            )

            if !mutationError.isEmpty {
                ModemDeckInlineError(message: mutationError)
                    .padding(.horizontal, ModemDeckSpacing.md)
                    .padding(.top, ModemDeckSpacing.xs)
            }

            ScrollView {
                VStack(spacing: 18) {
                    ModemDeckDetailCard(title: controller.text("播放", "Playback")) {
                        ModemDeckRecordingPlaybackControls(
                            player: player,
                            controller: controller,
                            segment: recording.segment,
                            playable: recording.playable,
                            knownDuration: TimeInterval(recording.segment.durationMs) / 1_000
                        )
                    }

                    if !player.errorMessage.isEmpty {
                        ModemDeckInlineError(message: player.errorMessage)
                    }

                    ModemDeckReachBackButtons(
                        controller: controller, callController: callController, name: displayName,
                        number: recording.call.remoteNumber, contactID: recording.call.contactId, lineID: recording.call.lineId
                    )

                    ModemDeckDetailCard(title: controller.text("录音详情", "Recording Details")) {
                        ModemDeckValueRow(
                            title: controller.text("录制时间", "Recorded"),
                            value: controller.dateText(recording.segment.createdAt),
                            icon: "clock"
                        )
                        ModemDeckRowDivider()
                        ModemDeckValueRow(
                            title: controller.text("时长", "Duration"),
                            value: ModemDeckDateText.duration(recording.segment.durationMs / 1_000),
                            icon: "timer"
                        )
                        ModemDeckRowDivider()
                        ModemDeckValueRow(
                            title: controller.text("文件大小", "File Size"),
                            value: ByteCountFormatter.string(
                                fromByteCount: Int64(recording.segment.sizeBytes),
                                countStyle: .file
                            ),
                            icon: "doc"
                        )
                        ModemDeckRowDivider()
                        ModemDeckValueRow(
                            title: controller.text("线路", "Line"),
                            value: line?.displayName ?? recording.call.lineId,
                            icon: "simcard"
                        )
                        ModemDeckRowDivider()
                        ModemDeckValueRow(
                            title: controller.text("状态", "Status"),
                            value: recording.playable
                                ? controller.text("可播放", "Playable")
                                : recording.segment.unplayableText(controller.text),
                            icon: recording.playable ? "checkmark.circle" : "exclamationmark.circle",
                            valueColor: recording.playable ? .mdAccent : .mdDanger
                        )
                    }
                }
                .frame(maxWidth: ModemDeckLayout.readableContentWidth)
                .padding(ModemDeckSpacing.md)
                .frame(maxWidth: .infinity)
            }
            .background(Color.mdBackground)
        }
        .modemDeckPageNotices(controller)
        .onChange(of: recording) { favorite = $1.favorite }
        .sheet(isPresented: Binding(get: { sharedFile != nil }, set: { if !$0 { sharedFile = nil } })) {
            if let sharedFile {
                ModemDeckShareSheet(file: sharedFile).ignoresSafeArea().presentationDetents([.medium, .large])
            }
        }
        .alert(
            controller.text("删除录音？", "Delete Recording?"),
            isPresented: $confirmDelete
        ) {
            Button(controller.text("取消", "Cancel"), role: .cancel) {}
            Button(controller.text("删除", "Delete"), role: .destructive) { deleteRecording() }
        } message: {
            Text(controller.text("该录音文件将被永久删除。", "This recording will be permanently deleted."))
        }
    }

    private var recordingHeaderActions: [ModemDeckHeaderAction] {
        controller.savingActions(for: recording.call.remoteNumber, saved: contactBound, navigation: navigation) + [
            ModemDeckHeaderAction(
                id: "share",
                icon: "square.and.arrow.up",
                title: controller.text("分享录音", "Share Recording"),
                color: .mdAccent,
                disabled: !recording.playable,
                busy: preparingFile,
                inline: true
            ) { share() },
            ModemDeckHeaderAction(
                id: "favorite",
                icon: favorite ? "star.fill" : "star",
                title: favorite
                    ? controller.text("取消收藏", "Unfavorite")
                    : controller.text("收藏", "Favorite"),
                color: favorite ? .mdFavorite : .mdMuted,
                disabled: mutationBusy || !controller.isOnline
            ) { toggleFavorite() },
            ModemDeckHeaderAction(
                id: "delete",
                icon: "trash",
                title: controller.text("删除录音", "Delete recording"),
                color: .mdDanger,
                disabled: mutationBusy || !controller.isOnline,
                destructive: true
            ) { confirmDelete = true }
        ]
    }

    private func share() {
        preparingFile = true
        Task {
            sharedFile = await player.file(named: recording.fileName(with: displayName))
            preparingFile = false
        }
    }

    private func toggleFavorite() {
        guard controller.isOnline, !mutationBusy else { return }
        mutationBusy = true
        mutationError = ""
        Task {
            do {
                try await controller.callsStore.mutate(
                    favorite ? .unfavorite : .favorite,
                    recordings: [recording]
                )
                favorite.toggle()
                onChanged()
            } catch {
                mutationError = error.localizedDescription
            }
            mutationBusy = false
        }
    }

    private func deleteRecording() {
        guard controller.isOnline, !mutationBusy else { return }
        mutationBusy = true
        mutationError = ""
        Task {
            do {
                try await controller.callsStore.mutate(.delete, recordings: [recording])
                onDeleted(recording.id)
                if showsBackButton { presentationMode.wrappedValue.dismiss() }
            } catch {
                mutationError = error.localizedDescription
                mutationBusy = false
            }
        }
    }
}

extension ModemDeckPresentedCall {
    /// The active call screen's status line: the ended result, ending, audio recovery, then the
    /// call's state; a test call reports its test phase. `endedCall` is this call's result.
    func statusText(endedCall: ModemDeckEndedCall?, ending: Bool, chinese: Bool) -> String {
        let text = { (chineseText: String, englishText: String) in chinese ? chineseText : englishText }
        if let endedCall { return text(endedCall.message.chinese, endedCall.message.english) }
        if ending { return text("正在结束…", "Ending…") }
        if mediaState == "reconnecting" { return text("正在恢复音频连接…", "Reconnecting audio…") }
        if mediaState == "waiting_for_audio" { return text("等待系统启用音频…", "Waiting for system audio…") }
        if state == "ringing-out" { return text("对方振铃中…", "Ringing…") }
        let isActive = state == "active"
        let countdown = testRemainingMS > 0 ? " · \((testRemainingMS + 999) / 1000)s" : ""
        if testCall {
            if state == "connecting" { return text("正在连接测试音频…", "Connecting test audio…") }
            if isActive && testAudio {
                switch testPhase {
                case "guide": return text("请听语音提示", "Listen to the instructions")
                case "tone": return text("音频已连接 · 正在播放提示音", "Audio connected · Playing test tone")
                case "speak": return text("请说几句话", "Say a few words") + countdown
                case "playback_prompt": return text("准备回放你的声音", "Preparing your playback")
                case "playback": return text("正在回放你的声音", "Playing back your voice") + countdown
                case "pause": return text("即将再次测试", "The test will repeat shortly")
                default: return text("测试音频已连接", "Test audio connected")
                }
            }
            return isActive
                ? text("测试通话已接通", "Test call connected")
                : text("ModemDeck 测试通话", "ModemDeck Test Call")
        }
        switch state {
        case "ringing": return text("来电", "Incoming Call")
        case "connecting": return text("正在连接…", "Connecting…")
        case "active": return text("通话中", "Connected")
        default: return state
        }
    }
}

private func modemDeckCallLine(_ call: ModemDeckPresentedCall, in bootstrap: ModemDeckBootstrap?) -> ModemDeckLine? {
    bootstrap?.liveLine(id: call.lineID, singleLineFallback: true)
}

struct ModemDeckMiniCallBar: View {
    let call: ModemDeckPresentedCall
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject var callController: ModemDeckCallController
    let restore: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var endedCall: ModemDeckEndedCall? { callController.endedCall?.id == call.callID ? callController.endedCall : nil }
    private var isLive: Bool { endedCall == nil && !callController.ending && call.state == "active" }
    private var activeDate: Date? { call.activeAt.flatMap { ModemDeckDateText.date($0) } }
    private var name: String { modemDeckCallName(call.displayName, number: call.remoteNumber) }
    private var line: ModemDeckLine? { modemDeckCallLine(call, in: controller.bootstrap) }

    private var endLabel: String {
        endedCall == nil ? controller.text("挂断", "End call") : controller.text("关闭结束结果", "Close call result")
    }

    private var muteLabel: String {
        call.muted ? controller.text("取消静音", "Unmute") : controller.text("静音", "Mute")
    }

    private func status(at now: Date) -> String {
        if let endedCall { return controller.text(endedCall.message.chinese, endedCall.message.english) }
        if callController.ending { return controller.text("正在结束…", "Ending…") }
        if isLive, let activeDate { return ModemDeckDateText.duration(Int(now.timeIntervalSince(activeDate)), style: .callClock) }
        if call.state == "ringing" && call.direction == "incoming" { return controller.text("来电", "Incoming Call") }
        return controller.text("通话进行中", "Call in progress")
    }

    var body: some View {
        TimelineView(.periodic(from: activeDate ?? Date(), by: 1)) { context in
            bar(status: status(at: context.date))
        }
        .opacity(callController.endedCallClosing ? 0 : 1)
        .animation(reduceMotion ? nil : ModemDeckMotion.stateChange, value: callController.endedCallClosing)
        .allowsHitTesting(!callController.endedCallClosing)
    }

    private func bar(status: String) -> some View {
        HStack(spacing: 0) {
            Button(action: restore) {
                HStack(spacing: 12) {
                    Image(systemName: endedCall == nil ? "waveform" : "phone.down.fill")
                        .font(.body.weight(.semibold))
                        .foregroundColor(endedCall == nil ? .mdAccent : .mdMuted)
                        .symbolEffect(.variableColor.iterative, isActive: isLive && !reduceMotion)
                        .frame(width: ModemDeckLayout.callBarIconWidth)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.mdText)
                            .lineLimit(1)
                        if let line {
                            ModemDeckLineTag(line: line, compact: true)
                                .font(.caption)
                                .foregroundColor(.mdMuted)
                        }
                    }
                    Spacer(minLength: 4)
                    Text(status)
                        .font(.subheadline.weight(isLive ? .semibold : .regular))
                        .monospacedDigit()
                        .foregroundColor(isLive ? .mdText : .mdMuted)
                        .lineLimit(1)
                }
                .padding(.leading, ModemDeckSpacing.md)
                .padding(.trailing, ModemDeckSpacing.xxs)
                .frame(minHeight: ModemDeckLayout.callBarMinHeight)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(
                [isLive ? controller.text("通话中", "In call") : nil, name, status]
                    .compactMap { $0 }
                    .joined(separator: " · ")
            )
            .accessibilityHint(controller.text("恢复通话", "Return to call"))
            .accessibilityActions {
                if isLive {
                    Button(muteLabel) { Task { await callController.setMuted(!call.muted) } }
                }
                Button(endLabel) { endOrClose() }
            }
            .accessibilityIdentifier("call-restore")

            if isLive {
                Button {
                    Task { await callController.setMuted(!call.muted) }
                } label: {
                    Image(systemName: "mic.slash.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(call.muted ? .mdSurface : .mdText)
                        .frame(width: ModemDeckLayout.controlVisualSize, height: ModemDeckLayout.controlVisualSize)
                        .background(Circle().fill(call.muted ? Color.mdText : Color.mdSurfaceHover))
                        .frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.controlHitSize)
                        .contentShape(Rectangle())
                }
                .disabled(callController.muteBusy)
                .accessibilityLabel(controller.text("静音", "Mute"))
                .accessibilityValue(call.muted ? controller.text("已开启", "On") : controller.text("已关闭", "Off"))
                .accessibilityAddTraits(call.muted ? .isSelected : [])
                .sensoryFeedback(.selection, trigger: call.muted)
                .accessibilityIdentifier("call-mini-mute")
            }
            Button(action: endOrClose) {
                Group {
                    if callController.ending { ProgressView().tint(.mdOnSolid) }
                    else { Image(systemName: endedCall == nil ? "phone.down.fill" : "xmark") }
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.mdOnSolid)
                .frame(width: ModemDeckLayout.controlVisualSize, height: ModemDeckLayout.controlVisualSize)
                .background(Circle().fill(Color.mdCallEnd))
                .frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.controlHitSize)
                .contentShape(Rectangle())
            }
            .disabled(endedCall == nil && callController.ending)
            .accessibilityLabel(endLabel)
            .accessibilityIdentifier("call-mini-end")
            .padding(.trailing, ModemDeckSpacing.xs)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: RoundedRectangle.modemDeck(ModemDeckRadius.large))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(endedCall == nil ? Color.mdAccent : Color.mdBorder)
                .frame(width: ModemDeckLayout.callBarStripeWidth)
                .accessibilityHidden(true)
        }
        .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.large))
        .overlay(RoundedRectangle.modemDeck(ModemDeckRadius.large).stroke(Color.mdBorder, lineWidth: ModemDeckStroke.thin))
        .shadow(color: Color.black.opacity(0.12), radius: 12, y: 4)
    }

    private func endOrClose() {
        if endedCall != nil { callController.closeEndedCall() }
        else { Task { await callController.end() } }
    }
}

enum ModemDeckCallStageLayout {
    /// Below this scrollable stage height the avatar and spacing shrink to keep controls visible.
    static let compactHeight: CGFloat = 480
    /// Four 84 pt control cells with 16 pt gaps.
    static let oneRowControlsWidth: CGFloat = 4 * 84 + 3 * 16
    static let widePanelMaximumHeight: CGFloat = 760

    /// The DTMF keypad shows all twelve keys in the stage it is given instead of scrolling
    /// its last row under the footer: room for the compact identity and pressed digits first.
    static func keypadKey(for size: CGSize) -> CGFloat {
        let identityAndDigits: CGFloat = 150
        let byHeight = (size.height - identityAndDigits) / (4 + 3 * 0.16)
        let byWidth = size.width / (3 + 2 * 0.32)
        return max(48, min(76, byHeight, byWidth))
    }
}

struct ModemDeckActiveCallView: View {
    let call: ModemDeckPresentedCall
    @ObservedObject var controller: ModemDeckSessionController
    @ObservedObject var callController: ModemDeckCallController
    @ObservedObject private var audioRoute = ModemDeckAudioRoute.shared

    var collapse: () -> Void = {}
    @GestureState private var collapseOffset: CGFloat = 0

    @State private var showingKeypad = false
    @State private var dtmfDigits = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var endedCall: ModemDeckEndedCall? { callController.endedCall?.id == call.callID ? callController.endedCall : nil }
    private var isEnded: Bool { endedCall != nil }
    private var isRinging: Bool { !isEnded && call.state == "ringing" }
    private var isActive: Bool { !isEnded && call.state == "active" }

    private var callLine: ModemDeckLine? { modemDeckCallLine(call, in: controller.bootstrap) }

    private var contact: ModemDeckContact? {
        call.testCall ? nil : controller.contactsStore.contacts.modemDeckContact(id: nil, number: call.remoteNumber)
    }

    private var displayName: String {
        modemDeckCallName(call.displayName.isEmpty ? contact?.displayName : call.displayName, number: call.remoteNumber)
    }

    private var canAnswer: Bool {
        if call.testCall { return true }
        guard let bootstrap = controller.bootstrap else { return true }
        return bootstrap.capabilities.wssAudio &&
            callLine?.capabilities?.answerCall == true &&
            callLine?.capabilities?.media == true
    }

    private var canSendDTMF: Bool {
        !isEnded && !call.testCall && callLine?.capabilities?.sendDtmf != false
    }

    /// The controller applies recording to an outgoing call before it connects.
    private var canRecordBeforeConnect: Bool {
        !isEnded && !isActive && !call.testCall && call.direction == "outgoing" && !callController.ending
    }

    var body: some View {
        GeometryReader { geometry in
            // Regular in both axes covers iPad and iPhone Duo's unfolded display; compact
            // scenes such as Slide Over or the folded cover screen keep the full-screen stage.
            let presentsAsPadPanel = horizontalSizeClass == .regular && verticalSizeClass == .regular
            // A short regular scene (iPad or iPhone Duo in landscape) gets a wider panel so the
            // call controls can sit in one row instead of overflowing the height.
            let panelWidth = min(
                geometry.size.height < ModemDeckCallStageLayout.widePanelMaximumHeight ? 480 : 420,
                max(0, geometry.size.width - 24)
            )
            let panelHeight = min(720, max(0, geometry.size.height - 24))

            ZStack {
                if presentsAsPadPanel {
                    Color.black.opacity(0.38)
                        .ignoresSafeArea()

                    callStage
                        .frame(width: panelWidth, height: panelHeight)
                        .background(callBackground)
                        .clipShape(RoundedRectangle.modemDeck(ModemDeckRadius.xLarge))
                        .overlay(
                            RoundedRectangle.modemDeck(ModemDeckRadius.xLarge)
                                .stroke(Color.mdBorder, lineWidth: ModemDeckStroke.thin)
                        )
                        .shadow(color: Color.black.opacity(0.34), radius: 28, y: 12)
                } else {
                    callStage
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(callBackground.ignoresSafeArea())
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            #if DEBUG
            if ProcessInfo.processInfo.environment["MODEMDECK_UAT_CALL_KEYPAD"] == "1",
               isActive,
               canSendDTMF {
                showingKeypad = true
            }
            #endif
        }
        .onChange(of: canSendDTMF) { _, available in
            if !available { showingKeypad = false }
        }
    }

    /// Accent-soft wash into the surface, so the live call reads apart from
    /// the workspace behind it. Both tokens keep text above 4.5:1.
    private var callBackground: some View {
        LinearGradient(
            stops: [
                .init(color: .mdAccentSoft, location: 0),
                .init(color: .mdSurface, location: 0.42)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var collapseHeader: some View {
        HStack {
            Color.clear.frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.controlHitSize).accessibilityHidden(true)
            Spacer()
            if isEnded {
                Text(controller.text("通话结果", "Call result")).font(.headline)
            }
            Spacer()
            Button(action: collapse) {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.controlHitSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel(controller.text("收起通话", "Collapse call"))
            .accessibilityIdentifier("call-collapse")
        }
        .foregroundColor(.mdText)
        .padding(.top, 14)
        .overlay(alignment: .top) {
            Capsule().fill(Color.mdBorder).frame(width: ModemDeckLayout.sheetGrabberWidth, height: ModemDeckLayout.sheetGrabberHeight).padding(.top, 5)
                .accessibilityHidden(true)
        }
        // Without a title the row would otherwise merge into the collapse button.
        .accessibilityElement(children: .contain)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 8)
            .updating($collapseOffset) { value, offset, _ in
                if abs(value.translation.height) > abs(value.translation.width) {
                    offset = max(0, value.translation.height)
                }
            }
            .onEnded { value in
                guard value.translation.height > abs(value.translation.width) else { return }
                if value.translation.height > 100 || value.predictedEndTranslation.height > 220 { collapse() }
            })
    }

    private var isIncomingRinging: Bool { isRinging && call.direction == "incoming" }
    private var keypadVisible: Bool { showingKeypad && isActive && canSendDTMF }

    private var callStage: some View {
        VStack(spacing: 0) {
            collapseHeader
            GeometryReader { available in
                // Short stages (iPhone Duo's cover screen, iPhone SE) tighten the identity block
                // so the controls fit without scrolling.
                // Accessibility text sizes take the same tighter stage, so the larger labels fit.
                let compact = available.size.height < ModemDeckCallStageLayout.compactHeight ||
                    dynamicTypeSize.isAccessibilitySize
                let controlsInOneRow = available.size.width >= ModemDeckCallStageLayout.oneRowControlsWidth
                let keypadKey = ModemDeckCallStageLayout.keypadKey(for: available.size)
                ScrollView {
                    VStack(spacing: 0) {
                        Spacer(minLength: keypadVisible || compact ? ModemDeckSpacing.xs : ModemDeckSpacing.md)
                        callIdentity(compact: compact)
                        Spacer(minLength: keypadVisible ? ModemDeckSpacing.lg : compact ? ModemDeckSpacing.xs : ModemDeckSpacing.xxl)
                        VStack(spacing: ModemDeckSpacing.xl) {
                            if !isIncomingRinging && !isEnded {
                                if call.testAudio && isActive { testAudioFeedback }
                                if keypadVisible {
                                    ModemDeckInCallKeypad(
                                        keySize: keypadKey,
                                        pressedDigits: dtmfDigits,
                                        pressedLabel: controller.text("已按按键", "Pressed keys"),
                                        action: sendDTMF
                                    )
                                } else if !controlKinds.isEmpty {
                                    auxiliaryControls(oneRow: controlsInOneRow, compact: compact,
                                                      width: available.size.width)
                                }
                            }
                            ModemDeckInlineError(message: callController.errorMessage)
                            if !isEnded { ModemDeckInlineError(message: audioRoute.errorMessage) }
                            if let endedCall, !endedCall.failureMessage.isEmpty { ModemDeckInlineError(message: endedCall.failureMessage) }
                        }
                    }
                    .foregroundColor(.mdText)
                    .padding(.vertical, ModemDeckSpacing.xs)
                    .frame(maxWidth: .infinity, minHeight: available.size.height)
                }
            }
            callFooter
                .padding(.top, ModemDeckSpacing.xl)
                .padding(.bottom, ModemDeckSpacing.xl)
        }
        .frame(maxWidth: 640)
        .padding(.horizontal, ModemDeckSpacing.xl)
        .offset(y: collapseOffset)
        .animation(reduceMotion ? nil : ModemDeckMotion.keypad, value: collapseOffset == 0)
        .accessibilityAction(.escape, collapse)
    }

    // MARK: Identity

    private var showsNumber: Bool {
        !call.remoteNumber.isEmpty && displayName != call.remoteNumber
    }

    private func callIdentity(compact: Bool) -> some View {
        VStack(spacing: 0) {
            if !keypadVisible {
                callAvatar(compact: compact).padding(.bottom, compact ? ModemDeckSpacing.xs : ModemDeckSpacing.md)
            }
            Text(displayName)
                .font(keypadVisible ? .title3.weight(.semibold) : .title.weight(.semibold))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .minimumScaleFactor(0.7)
                .multilineTextAlignment(.center)
            if !keypadVisible, showsNumber || callLine != nil {
                subtitleRow.padding(.top, 6)
            }
            statusSlot.padding(.top, keypadVisible ? ModemDeckSpacing.xxs : ModemDeckSpacing.sm)
            if canRecordBeforeConnect {
                Text(callController.recordingReady
                    ? controller.text(callController.recordingEnabled ? "录音已开启" : "录音已关闭", callController.recordingEnabled ? "Recording on" : "Recording off")
                    : controller.text("正在读取录音设置…", "Loading recording setting…"))
                    .font(.footnote).foregroundColor(.mdMuted)
                    .padding(.top, 6)
                    .accessibilityIdentifier("call-recording-status")
            }
        }
    }

    @ViewBuilder private func callAvatar(compact: Bool) -> some View {
        let size: CGFloat = compact || dynamicTypeSize.isAccessibilitySize ? 64 : 96
        if call.testCall {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: compact ? 28 : 40, weight: .medium))
                .foregroundColor(.mdAccent)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.mdSurface))
                .overlay(Circle().stroke(Color.mdBorder, lineWidth: ModemDeckStroke.regular))
                .accessibilityHidden(true)
        } else {
            let known = contact != nil || showsNumber
            ModemDeckAvatar(
                name: displayName,
                avatarSource: contact?.avatar,
                fallback: known ? .initials : .unknown,
                paletteKey: call.remoteNumber,
                size: size
            )
        }
    }

    private var subtitleRow: some View {
        let number = Text(call.remoteNumber).monospacedDigit()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                if showsNumber { number }
                if showsNumber, callLine != nil { Text("·").accessibilityHidden(true) }
                if let callLine { ModemDeckLineTag(line: callLine, compact: true) }
            }
            VStack(spacing: 4) {
                if showsNumber { number }
                if let callLine { ModemDeckLineTag(line: callLine, compact: true) }
            }
        }
        .font(.subheadline)
        .foregroundColor(.mdMuted)
        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
    }

    private var connectedText: String { controller.text("通话中", "Connected") }

    @ViewBuilder private var statusSlot: some View {
        if let endedCall {
            VStack(spacing: 4) {
                Text(stateText)
                    .font(.title3.weight(.medium))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("call-ended-status")
                if let elapsed = endedCall.elapsedSeconds {
                    Text(controller.text("通话时长 ", "Duration ") + ModemDeckDateText.duration(elapsed, style: .callClock))
                        .font(.subheadline).monospacedDigit().foregroundColor(.mdMuted)
                        .accessibilityIdentifier("call-ended-duration")
                }
            }
        } else if isActive, let activeAt = call.activeAt, let date = ModemDeckDateText.date(activeAt) {
            VStack(spacing: 4) {
                ModemDeckCallTimerText(
                    start: date,
                    font: keypadVisible ? .headline : .title2.weight(.medium),
                    accessibilityLabel: stateText
                )
                if stateText != connectedText {
                    Text(stateText)
                        .font(.subheadline.weight(.medium)).foregroundColor(.mdMuted)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(reduceMotion ? .identity : .opacity)
                        .animation(reduceMotion ? nil : ModemDeckMotion.stateChange, value: stateText)
                        .accessibilityIdentifier("call-status")
                }
            }
        } else {
            Text(stateText)
                .font(.title3.weight(.medium))
                .foregroundColor(isIncomingRinging ? .mdText : .mdMuted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(reduceMotion ? .identity : .opacity)
                .animation(reduceMotion ? nil : ModemDeckMotion.stateChange, value: stateText)
                .accessibilityIdentifier("call-status")
        }
    }

    // MARK: Controls

    private enum ControlKind: Hashable { case mute, keypad, audio, record }

    /// Mute · Keypad · Audio · Record. Only actions this call supports. An outgoing call shows
    /// the same grid while dialling, with what needs a connection disabled, so nothing jumps.
    private var controlKinds: [ControlKind] {
        if isActive {
            return call.testCall ? [.mute, .audio] : [.mute, .keypad, .audio, .record]
        }
        return canRecordBeforeConnect ? [.mute, .keypad, .audio, .record] : []
    }

    private var availableOnceConnected: String {
        controller.text("接通后可用", "Available once connected")
    }

    private func auxiliaryControls(oneRow: Bool, compact: Bool = false, width: CGFloat = 0) -> some View {
        let kinds = controlKinds
        // Four controls sit in one row when they fit, otherwise in a balanced 2×2 grid.
        let columns = dynamicTypeSize.isAccessibilitySize ? 2 : oneRow ? 4 : (kinds.count == 4 ? 2 : 3)
        // Rows are centered, so a short last row (e.g. Record alone) sits under the middle.
        let rows: [[ControlKind]] = stride(from: 0, to: kinds.count, by: columns).map { start in
            Array(kinds[start..<min(start + columns, kinds.count)])
        }
        // At accessibility sizes two wide cells keep labels on one line instead of hyphenating.
        let cellWidth: CGFloat = dynamicTypeSize.isAccessibilitySize
            ? max(128, min(180, (width - ModemDeckSpacing.md) / 2)) : 84
        return VStack(spacing: compact ? ModemDeckSpacing.sm : ModemDeckSpacing.lg) {
            ForEach(rows.indices, id: \.self) { index in
                HStack(alignment: .top, spacing: ModemDeckSpacing.md) {
                    ForEach(rows[index], id: \.self) { kind in
                        control(kind).frame(width: cellWidth)
                    }
                }
            }
        }
    }

    private var onValue: String { controller.text("已开启", "On") }
    private var offValue: String { controller.text("已关闭", "Off") }

    @ViewBuilder private func control(_ kind: ControlKind) -> some View {
        switch kind {
        case .mute:
            ModemDeckCallControl(
                title: controller.text("静音", "Mute"),
                icon: "mic.slash.fill",
                isOn: call.muted,
                value: call.muted ? onValue : offValue,
                busy: callController.muteBusy,
                unavailableHint: isActive ? nil : availableOnceConnected
            ) {
                Task { await callController.setMuted(!call.muted) }
            }
            .accessibilityIdentifier("call-mute")
        case .keypad:
            ModemDeckCallControl(
                title: controller.text("拨号盘", "Keypad"),
                icon: "circle.grid.3x3.fill",
                unavailableHint: !isActive ? availableOnceConnected
                    : canSendDTMF ? nil : controller.text("此线路不支持拨号音", "This line can't send keypad tones")
            ) {
                if reduceMotion { showingKeypad.toggle() }
                else { modemDeckAnimated(ModemDeckMotion.keypad) { showingKeypad.toggle() } }
            }
            .accessibilityIdentifier("call-keypad")
        case .audio:
            audioRouteControl
        case .record:
            ModemDeckCallControl(
                title: isActive ? recordingTitle : controller.text("本次录音", "Record call"),
                icon: callController.recordingEnabled ? "record.circle.fill" : "record.circle",
                isOn: callController.recordingEnabled,
                onGlyph: .mdDanger,
                pulse: callController.recordingStatus == "recording",
                value: callController.recordingEnabled ? onValue : offValue,
                busy: !callController.recordingReady || callController.recordingBusy || callController.busy,
                hint: isActive ? nil : controller.text("仅对本次通话生效", "Applies to this call only")
            ) {
                Task { await callController.toggleRecording() }
            }
            .accessibilityIdentifier("call-recording")
        }
    }

    private var callFooter: some View {
        // The incoming targets sit outside the centered end-call target, so a
        // second tap at Answer's position cannot immediately end the call.
        HStack(alignment: .top, spacing: 84) {
            if isEnded {
                ModemDeckCallPrimaryAction(title: controller.text("完成", "Done"), icon: "xmark", color: .mdAccent) {
                    callController.closeEndedCall()
                }
                .accessibilityIdentifier("call-ended-done")
            } else if isIncomingRinging {
                ModemDeckCallPrimaryAction(
                    title: callController.ending ? controller.text("正在结束…", "Ending…") : controller.text("拒绝", "Decline"), icon: "phone.down.fill", color: .mdCallEnd,
                    busy: callController.ending, disabled: callController.ending
                ) { Task { await callController.end() } }
                .accessibilityIdentifier("call-decline")
                ModemDeckCallPrimaryAction(
                    title: controller.text("接听", "Answer"), icon: "phone.fill", color: .mdCallAnswer,
                    disabled: callController.busy || callController.ending || !canAnswer
                ) { Task { await callController.answer() } }
                .accessibilityIdentifier("call-answer")
            } else {
                ModemDeckCallPrimaryAction(
                    title: callController.ending ? controller.text("正在结束…", "Ending…") : controller.text("挂断", "End"), icon: "phone.down.fill", color: .mdCallEnd,
                    busy: callController.ending, disabled: callController.ending
                ) { Task { await callController.end() } }
                .accessibilityIdentifier("call-end")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .top)
        .overlay(alignment: .topTrailing) {
            if keypadVisible {
                Button {
                    if reduceMotion { showingKeypad = false }
                    else { modemDeckAnimated(ModemDeckMotion.keypad) { showingKeypad = false } }
                } label: {
                    Text(controller.text("隐藏", "Hide"))
                        .font(.body.weight(.medium))
                        .foregroundColor(.mdText)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .padding(.top, 14)
                .accessibilityLabel(controller.text("隐藏拨号盘", "Hide Keypad"))
                .accessibilityIdentifier("call-keypad-hide")
            }
        }
    }

    private func sendDTMF(_ digit: String) {
        guard callController.enqueueDTMF(digit) else { return }
        dtmfDigits = String((dtmfDigits + digit).suffix(64))
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.65)
        ModemDeckDTMFTonePlayer.shared.play(digit)
    }

    private var recordingTitle: String {
        if callController.recordingBusy {
            return controller.text("正在更新", "Updating")
        }
        switch callController.recordingStatus {
        case "recording":
            return controller.text("录音中", "Recording")
        case "pending":
            return controller.text("待录音", "Record On")
        case "failed":
            return controller.text("录音失败", "Record Failed")
        default:
            return controller.text("录音", "Record")
        }
    }

    private var stateText: String {
        call.statusText(endedCall: endedCall, ending: callController.ending, chinese: controller.usesChinese)
    }

    // MARK: Audio route

    private var speakerOn: Bool { audioRoute.output == "speaker" }

    private var routeTitle: String {
        audioRoute.outputTitle(speaker: controller.text("扬声器", "Speaker"), audio: controller.text("音频", "Audio"))
    }

    private var routeIcon: String { audioRoute.outputIcon }

    private var speakerUnavailableHint: String? {
        if !audioRoute.active { return controller.text("通话音频连接后可用", "Available once call audio connects") }
        if !audioRoute.hasReceiver { return controller.text("此设备始终使用扬声器", "This device always uses its speaker") }
        return nil
    }

    private func routeMenuItem(_ title: String, icon: String, selected: Bool) -> some View {
        Label(title, systemImage: selected ? "checkmark" : icon)
    }

    @ViewBuilder private var audioRouteControl: some View {
        if audioRoute.externalInputs.isEmpty {
            ModemDeckCallControl(
                title: controller.text("扬声器", "Speaker"),
                icon: "speaker.wave.2.fill",
                isOn: speakerOn,
                value: speakerOn ? onValue : offValue,
                unavailableHint: speakerUnavailableHint
            ) {
                audioRoute.selectSpeaker(!speakerOn)
            }
            .accessibilityIdentifier("call-speaker")
        } else {
            // Routes still switch through the CallKit-activated session.
            Menu {
                Button { audioRoute.selectSpeaker(true) } label: {
                    routeMenuItem(controller.text("扬声器", "Speaker"), icon: "speaker.wave.2.fill", selected: speakerOn)
                }
                if audioRoute.hasReceiver {
                    Button { audioRoute.selectSpeaker(false) } label: {
                        routeMenuItem(controller.text("iPhone 听筒", "iPhone receiver"), icon: "iphone", selected: audioRoute.output == "receiver")
                    }
                }
                ForEach(audioRoute.externalInputs, id: \.uid) { input in
                    Button { audioRoute.selectInput(input) } label: {
                        routeMenuItem(input.portName, icon: "headphones",
                                      selected: !speakerOn && audioRoute.currentInputUID == input.uid)
                    }
                }
            } label: {
                ModemDeckCallControlFace(title: routeTitle, icon: routeIcon, isOn: speakerOn, unavailable: !audioRoute.active)
            }
            .disabled(!audioRoute.active)
            .accessibilityLabel(controller.text("音频输出", "Audio output"))
            .accessibilityValue(routeTitle)
            .accessibilityHint(audioRoute.active ? "" : controller.text("通话音频连接后可用", "Available once call audio connects"))
            .accessibilityIdentifier("call-audio-route")
        }
    }

    private var testAudioFeedback: some View {
        VStack(spacing: 8) {
            Text(controller.text("麦克风", "Microphone"))
                .font(.caption).foregroundColor(.mdMuted)
            ProgressView(value: Double(max(0, min(60, (call.microphoneDBFS ?? -96) + 60))) / 60)
                .tint(.mdAccent)
                .animation(reduceMotion ? nil : .linear(duration: 0.1), value: call.microphoneDBFS)
                .accessibilityLabel(controller.text("收音电平", "Microphone level"))
            Text(testAudioHint).font(.caption).foregroundColor(.mdMuted)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 250)
        .accessibilityIdentifier("call-test-audio-feedback")
    }

    private var testAudioHint: String {
        if call.muted { return controller.text("麦克风已静音", "Microphone is muted") }
        if ["playback", "playback_prompt", "pause"].contains(call.testPhase) {
            if call.serverReceivedPackets == 0 {
                if call.localCapturedFrames == 0 { return controller.text("等待麦克风开始收音", "Waiting for microphone capture") }
                if call.localSentPackets == 0 { return controller.text("正在发送麦克风音频…", "Sending microphone audio…") }
                return controller.text("等待服务端确认收音…", "Waiting for the server audio report…")
            }
            if call.capturedPeakDBFS <= -80 { return controller.text("未检测到声音，请检查麦克风", "No sound detected. Check your microphone") }
            if call.capturedPeakDBFS < -40 { return controller.text("收音偏小，请靠近麦克风再试", "Audio is quiet. Move closer to the microphone") }
            return controller.text("请确认能否听清自己的回放", "Check whether you can hear your voice clearly")
        }
        return controller.text("提示音结束后说话，随后会回放", "Speak after the beep, then listen to the playback")
    }
}

/// Live call clock; the status is its VoiceOver label so "Connected" is not lost.
private struct ModemDeckCallTimerText: View {
    let start: Date
    let font: Font
    let accessibilityLabel: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: start, by: 1)) { context in
            let clock = ModemDeckDateText.duration(Int(context.date.timeIntervalSince(start)), style: .callClock)
            Text(clock)
                .font(font)
                .monospacedDigit()
                .foregroundColor(.mdText)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(reduceMotion ? nil : ModemDeckMotion.stateChange, value: clock)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityValue(clock)
                .accessibilityIdentifier("call-timer")
        }
    }
}

/// 72pt control circle + label. "On" is inverted (text-colored fill), like
/// the system Phone app; unavailable is dashed and faint, not just faded.
private struct ModemDeckCallControlFace: View {
    let title: String
    let icon: String
    var isOn = false
    var onGlyph: Color? = nil
    var pulse = false
    var unavailable = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var glyphColor: Color {
        if unavailable { return .mdFaint }
        if isOn { return onGlyph ?? .mdSurface }
        return .mdText
    }

    var body: some View {
        VStack(spacing: ModemDeckSpacing.xs) {
            Image(systemName: icon)
                .font(.system(size: 26, weight: .medium))
                .foregroundColor(glyphColor)
                // A status glyph on the inverted fill resolves in the opposite
                // appearance, so it keeps its contrast against that fill.
                .environment(\.colorScheme, isOn && onGlyph != nil ? (colorScheme == .dark ? .light : .dark) : colorScheme)
                .symbolEffect(.pulse, isActive: pulse && !reduceMotion)
                .frame(width: ModemDeckLayout.callControlSize, height: ModemDeckLayout.callControlSize)
                .background(Circle().fill(isOn ? Color.mdText : Color.mdSurfaceHover))
                .overlay {
                    if unavailable {
                        Circle().strokeBorder(Color.mdBorder, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    }
                }
                .contentShape(.hoverEffect, Circle())
                .hoverEffect(.highlight)
            Text(title)
                .font(.footnote)
                .foregroundColor(unavailable ? .mdFaint : .mdText)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: ModemDeckLayout.callControlSize)
        .contentShape(Rectangle())
    }
}

private struct ModemDeckCallControl: View {
    let title: String
    let icon: String
    var isOn = false
    var onGlyph: Color? = nil
    var pulse = false
    var value = ""
    /// Temporarily disabled while a change applies.
    var busy = false
    /// Present when the action is not supported right now; read as a hint.
    var unavailableHint: String? = nil
    var hint: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ModemDeckCallControlFace(
                title: title, icon: icon, isOn: isOn, onGlyph: onGlyph,
                pulse: pulse, unavailable: unavailableHint != nil
            )
        }
        .buttonStyle(ModemDeckCallFooterStyle())
        .disabled(busy || unavailableHint != nil)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityValue(value)
        .accessibilityHint(unavailableHint ?? hint ?? "")
        .sensoryFeedback(.selection, trigger: isOn)
    }
}

private struct ModemDeckCallFooterStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(
                reduceMotion ? nil : ModemDeckMotion.pressFeedback,
                value: configuration.isPressed
            )
    }
}

private struct ModemDeckCallPrimaryAction: View {
    let title: String
    let icon: String
    let color: Color
    var busy = false
    var disabled = false
    let action: () -> Void
    @State private var taps = 0

    var body: some View {
        Button {
            taps += 1
            action()
        } label: {
            VStack(spacing: ModemDeckSpacing.xs) {
                Group {
                    if busy { ProgressView().tint(.mdOnSolid) }
                    else { Image(systemName: icon) }
                }
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundColor(.mdOnSolid)
                    .frame(width: ModemDeckLayout.callControlSize, height: ModemDeckLayout.callControlSize)
                    .background(Circle().fill(color))
                    .contentShape(.hoverEffect, Circle())
                    .hoverEffect(.lift)
                Text(title).font(.footnote.weight(.medium)).foregroundColor(.mdMuted)
                    // The 80pt column keeps Answer clear of End; cap growth so labels stay words.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: ModemDeckLayout.callActionColumnWidth)
            .frame(minHeight: 104, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(ModemDeckCallFooterStyle())
        .disabled(disabled)
        .opacity(disabled && !busy ? 0.5 : 1)
        .sensoryFeedback(.impact(weight: .medium), trigger: taps)
    }
}

private struct ModemDeckInCallKeypad: View {
    var keySize: CGFloat = 76
    let pressedDigits: String
    let pressedLabel: String
    let action: (String) -> Void
    private let keys = ModemDeckDialKey.all

    var body: some View {
        VStack(spacing: ModemDeckSpacing.md) {
            Text(pressedDigits.isEmpty ? " " : pressedDigits)
                .font(.system(size: 30, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundColor(.mdText)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: gridWidth, minHeight: 40)
                .accessibilityLabel(pressedLabel)
                .accessibilityValue(pressedDigits)

            LazyVGrid(
                columns: Array(repeating: GridItem(.fixed(keySize), spacing: columnSpacing), count: 3),
                spacing: (keySize * 0.16).rounded()
            ) {
                ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                    ModemDeckDialKeyButton(digit: key.0, letters: key.1, size: keySize, allowsPlus: false, action: action)
                        .accessibilityIdentifier("call-dtmf-\(key.0)")
                }
            }
            .frame(width: gridWidth)
        }
    }

    private var columnSpacing: CGFloat { (keySize * 0.32).rounded() }
    private var gridWidth: CGFloat { 3 * keySize + 2 * columnSpacing }
}

/// Play/pause with elapsed time, a scrubber once audio is loaded, and 15-second skips.
private struct ModemDeckRecordingPlaybackControls: View {
    @ObservedObject var player: ModemDeckRecordingPlayer
    @ObservedObject var controller: ModemDeckSessionController
    let segment: ModemDeckRecordingSegment
    let playable: Bool
    let knownDuration: TimeInterval
    @State private var scrubbing: TimeInterval?

    var body: some View {
        // Refresh the clock while playing; a paused player needs no timeline ticks.
        TimelineView(.periodic(from: .now, by: player.playing ? 0.25 : 3_600)) { _ in
            let duration = player.isLoaded ? player.duration : knownDuration
            let elapsed = scrubbing ?? player.currentTime
            VStack(spacing: 10) {
                ModemDeckRecordingEarlyEndBadge(segment: segment, controller: controller)
                HStack(spacing: 14) {
                    Button { player.toggle() } label: {
                        ZStack {
                            Circle()
                                .fill(playable ? Color.mdAccent : Color.mdSurfaceHover)
                                .frame(width: 52, height: 52)
                            if player.loading {
                                ProgressView().tint(.mdOnAccent)
                            } else {
                                Image(systemName: player.playing ? "pause.fill" : "play.fill")
                                    .font(.title3.weight(.bold))
                                    .foregroundColor(playable ? .mdOnAccent : .mdFaint)
                                    .offset(x: player.playing ? 0 : 1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!playable || player.loading)
                    .accessibilityLabel(player.playing
                        ? controller.text("暂停", "Pause")
                        : controller.text("播放录音", "Play Recording"))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(clock(elapsed)) / \(clock(duration))")
                            .font(.headline.monospacedDigit())
                            .foregroundColor(.mdText)
                        Text(player.playing
                             ? controller.text("正在播放", "Playing")
                             : controller.text("录音", "Recording"))
                            .font(.footnote)
                            .foregroundColor(.mdMuted)
                    }
                    Spacer(minLength: 0)
                    skipButton(-15, icon: "gobackward.15", label: controller.text("后退 15 秒", "Back 15 seconds"))
                    skipButton(15, icon: "goforward.15", label: controller.text("前进 15 秒", "Forward 15 seconds"))
                }
                Slider(
                    value: Binding(
                        get: { min(elapsed, max(duration, 0.1)) },
                        set: { scrubbing = $0 }
                    ),
                    in: 0...max(duration, 0.1),
                    onEditingChanged: { editing in
                        if !editing, let target = scrubbing {
                            player.seek(to: target)
                            scrubbing = nil
                        }
                    }
                )
                .tint(.mdAccent)
                .disabled(!player.isLoaded)
                .accessibilityLabel(controller.text("播放进度", "Playback position"))
                .accessibilityValue(clock(elapsed))
            }
            .padding(14)
        }
    }

    private func skipButton(_ seconds: TimeInterval, icon: String, label: String) -> some View {
        Button { player.skip(by: seconds) } label: {
            Image(systemName: icon)
                .font(.title3)
                .foregroundColor(player.isLoaded ? .mdAccent : .mdFaint)
                .frame(width: ModemDeckLayout.controlHitSize, height: ModemDeckLayout.controlHitSize)
        }
        .buttonStyle(.plain)
        .disabled(!player.isLoaded)
        .accessibilityLabel(label)
    }

    private func clock(_ seconds: TimeInterval) -> String {
        ModemDeckDateText.duration(Int(seconds.rounded(.down)))
    }
}
