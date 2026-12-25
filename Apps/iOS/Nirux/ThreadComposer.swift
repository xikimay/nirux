import SwiftUI

enum ThreadComposerAction {
    case send(() -> Void)
    case sending
    /// Its session is on its way: what is written stays until it arrives.
    case held
    case resumeAndSend(() -> Void)
}

struct ThreadComposer<Picker: View>: View {
    let state: ThreadState
    var destination: String?
    var leadReadOnly = false
    var navigation: ThreadNavigation?
    var notice: String?
    var stop: StopBar?
    var move: MoveBar?
    let note: String?
    @Binding var draft: String
    @Binding var photos: ReplyPhotos
    let choose: ((ThreadState.Input) -> Void)?
    let viewQuestion: (() -> Void)?
    let action: ThreadComposerAction
    @ViewBuilder let picker: () -> Picker
    @State private var showingProblem = false
    @FocusState private var typing: Bool
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.colorScheme) private var scheme

    private var sending: Bool {
        if case .sending = action { true } else { false }
    }

    private var canSend: Bool {
        guard case .send = action else { return false }
        return state.available && notice == nil && photos.canSend(draft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            stop.transition(.opacity)
            move.transition(.opacity)
            feedback
            if state.input == .readOnly || state.dialogOnMac {
                HStack {
                    if move == nil, !state.dialogOnMac || stop?.state != .refused(.question) { availability }
                    Spacer(minLength: 0)
                    jumpToLatest
                }
                .padding(.vertical, 4)
            } else {
                if state.available, state.activity == .received, !typing, state.free == nil { availability }
                HStack(spacing: 4) {
                    if let destination {
                        Label(destination, systemImage: state.reply == nil ? "square.and.pencil" : "arrowshape.turn.up.left")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel(destination)
                    }
                    if let choose {
                        if let question = state.question, state.reply != question {
                            shortcut("Reply to question", icon: "arrowshape.turn.up.left") { choose(.reply(question)) }
                                .disabled(sending)
                        } else if let free = state.free, state.input != free {
                            shortcut("New message", icon: "square.and.pencil") { choose(free) }
                                .disabled(sending)
                        }
                    }
                    if let viewQuestion, navigation?.reading != .latest, navigation?.fits != true {
                        shortcut("View question", icon: "text.bubble", action: viewQuestion)
                    }
                    if destination == nil, let navigation, navigation.reading != .latest { Spacer(minLength: 0) }
                    jumpToLatest
                }
            }
            if state.input != .readOnly {
                editor
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(scheme == .dark ? HomeBackground.night : Color(uiColor: .secondarySystemGroupedBackground))
        .overlay(alignment: .top) { Divider() }
        .onChange(of: navigation?.focusComposer, initial: true) {
            guard let navigation, navigation.focusComposer else { return }
            navigation.focusComposer = false
            if !sending && state.available { typing = true }
        }
        .onChange(of: typing) { if typing && state.available { choose?(state.input) } }
    }

    private func shortcut(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .font(.subheadline.weight(.medium))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .accessibilityLabel(title)
    }

    @ViewBuilder private var jumpToLatest: some View {
        if let navigation, navigation.reading != .latest {
            let recent = navigation.reading == .newActivity
            shortcut(recent ? "New activity" : "Go to bottom", icon: recent ? "arrow.down.circle.fill" : "arrow.down.circle") {
                navigation.bottom()
            }
        }
    }

    @ViewBuilder private var feedback: some View {
        let photoProblem = photos.missing.isEmpty ? photos.preparation.failure : String(localized: "This draft has missing photos.")
        let unavailable = state.available || state.dialogOnMac || state.input == .readOnly ? nil
            : state.closing?.reason ?? String(localized: "This destination is no longer available.")
        let reason = notice ?? (leadReadOnly && state.input != .readOnly ? ReplyAvailability.readOnly.notice : unavailable)
        if let message = reason ?? photoProblem ?? note {
            Button { showingProblem = true } label: {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(message).lineLimit(2).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .font(.footnote).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(minHeight: 44).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(message)
            .preference(key: ThreadCovered.self, value: showingProblem)
            .sheet(isPresented: $showingProblem) {
                NavigationStack {
                    Form {
                        if let reason { Text(reason) }
                        if let note { Text(note).textSelection(.enabled) }
                        ReplyPhotoProblems(photos: $photos)
                    }
                    .navigationTitle(state.reply == nil ? "Message" : "Reply").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { showingProblem = false } }
                }
            }
        }
    }

    private var availability: some View {
        HStack(spacing: 12) {
            Image(systemName: leadReadOnly ? "lock" : state.activity.symbol)
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                switch state.activity {
                case _ where leadReadOnly && state.activity != .away:
                    notice("Read-only for now", detail: "Check the Lead on your Mac.", compact: "Read-only")
                case _ where state.dialogOnMac:
                    notice("Waiting for you on your Mac", detail: "Answer in the agent’s terminal.", compact: "Answer on your Mac")
                case _ where state.closing == .goingBack:
                    notice("Going back to your Mac", detail: "\(ThreadState.Closing.goingBack.reason)", compact: "Going back to your Mac")
                case _ where state.closing == .over:
                    notice(
                        state.activity == .stopped ? "Session stopped" : "Stop requested…",
                        detail: "\(ThreadState.Closing.over.reason)", compact: "Takes no more messages"
                    )
                case .received:
                    notice("Answer received", detail: "Waiting for the agent to read it.", compact: "Answer received")
                case .stopped:
                    notice("Session stopped", detail: "Resume on your Mac.", compact: "Stopped on Mac")
                case .away:
                    notice("Mac away", detail: "Its status comes back when it does.", compact: "Mac away")
                case .asking:
                    notice("Permission requested", detail: "Review in the thread.", compact: "Review request")
                default:
                    notice(
                        state.activity == .working ? "Working on your Mac" : "No open question",
                        detail: "Reply when asked, or update your Mac and server for direct messages.", compact: "No open question"
                    )
                }
            }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func notice(_ title: LocalizedStringKey, detail: LocalizedStringKey, compact: LocalizedStringKey) -> some View {
        if size.isAccessibilitySize {
            Text(compact).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(Text("\(Text(title)). \(Text(detail))"))
        } else {
            Text(title).fontWeight(.semibold)
            Text(detail).foregroundStyle(Color.primary.opacity(0.75))
        }
    }

    private var message: Binding<String> {
        Binding(get: { ThreadQuote.removing(from: draft) }, set: { draft = (ThreadQuote.prefix(in: draft) ?? "") + $0 })
    }

    private var editor: some View {
        VStack(spacing: 6) {
            if !state.dialogOnMac, let quote = ThreadQuote.prefix(in: draft) {
                HStack {
                    Text(quote.dropFirst(2).trimmingCharacters(in: .newlines))
                        .font(.subheadline)
                        .lineLimit(2)
                    Spacer()
                    Button("Remove quote", systemImage: "xmark.circle.fill") { draft = ThreadQuote.removing(from: draft) }
                        .labelStyle(.tapTarget)
                        .disabled(sending)
                }
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Capsule().fill(.tint).frame(width: 3) }
            }
            if !state.dialogOnMac { ReplyPhotoThumbnails(photos: $photos).disabled(sending) }
            HStack(alignment: .bottom, spacing: 8) {
                // Why: it stays through a dialog on the Mac, which must not end the photos it loads.
                picker().id(state.reply?.id).disabled(sending)
                if !state.dialogOnMac { writing }
            }
            if !state.dialogOnMac, case .resumeAndSend(let resume) = action {
                Button(action: resume) {
                    Label("Resume and send", systemImage: "play.fill")
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                .disabled(!state.available || !photos.canSend(draft))
            }
        }
    }

    @ViewBuilder private var writing: some View {
        if typing {
            Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") { typing = false }
                .labelStyle(.tapTarget)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        let label: LocalizedStringKey = state.reply == nil ? "New message" : "Reply"
        let prompt = size.isAccessibilitySize ? Text(label).font(.caption) : nil
        let lines = size.isAccessibilitySize || !photos.pictures.isEmpty ? 2 : 4
        TextField(label, text: message, prompt: prompt, axis: .vertical)
            .focused($typing)
            .disabled(sending)
            .lineLimit(1...(typing && size.isAccessibilitySize ? 1 : lines))
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .glassEffect(in: .rect(cornerRadius: 22))
        switch action {
        case .resumeAndSend: EmptyView()
        case .sending, .send, .held:
            Button {
                if case .send(let send) = action { send() }
            } label: {
                if sending { ProgressView() } else { Image(systemName: "arrow.up") }
            }
            .accessibilityLabel(state.reply == nil ? "Send message" : "Send reply")
            .font(.body.weight(.semibold))
            .buttonStyle(.glassProminent)
            .foregroundStyle(scheme == .dark ? Color.black : Color.white)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .disabled(!canSend)
        }
    }
}
