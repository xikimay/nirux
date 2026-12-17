import SwiftUI

enum ThreadComposerAction {
    case send(() -> Void)
    case sending
    case resumeAndSend(() -> Void)
}

struct ThreadComposer<Picker: View>: View {
    let state: ThreadState
    var leadReadOnly = false
    var navigation: ThreadNavigation?
    var notice: String?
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            feedback
            if state.input == .readOnly {
                HStack {
                    availability.frame(maxWidth: .infinity, alignment: .leading)
                    jumpToLatest
                }
                .padding(.vertical, 4)
            } else {
                if state.available, state.activity == .received, !typing, state.free == nil { availability }
                HStack(spacing: 4) {
                    if let choose {
                        if let question = state.question, state.reply != question {
                            shortcut("Reply to question", icon: "arrowshape.turn.up.left") { choose(.reply(question)) }
                                .disabled(sending)
                        } else if let free = state.free, state.input != free {
                            shortcut("New message", icon: "square.and.pencil") { choose(free) }
                                .disabled(sending)
                        }
                    }
                    if let viewQuestion, navigation?.fits != true {
                        shortcut("View question", icon: "text.bubble", action: viewQuestion)
                    }
                    if let navigation, navigation.reading != .latest { Spacer(minLength: 0) }
                    jumpToLatest
                }
                editor
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .overlay(alignment: .top) { Divider() }
        .onChange(of: typing) { if typing && state.available { choose?(state.input) } }
    }

    private func shortcut(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ViewThatFits(in: .horizontal) {
                Label(title, systemImage: icon).fixedSize()
                Image(systemName: icon).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            }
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
        let photoProblem = photos.missing.isEmpty ? photos.preparation.failure : "This draft has missing photos."
        let unavailable = state.available || state.input == .readOnly ? nil : "This destination is no longer available."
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
                case _ where leadReadOnly:
                    notice("Read-only for now", detail: "Check the Lead on your Mac to send again.", compact: "Read-only")
                case .received:
                    notice("Answer received", detail: "Waiting for the agent to read it.", compact: "Answer sent")
                case .stopped:
                    notice("Session stopped on your Mac", detail: "Resume on your Mac to continue.", compact: "Stopped on Mac")
                case .asking:
                    notice("Permission requested", detail: "Review the request in the conversation.", compact: "Review request")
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

    @ViewBuilder private func notice(_ title: String, detail: String, compact: String) -> some View {
        if size.isAccessibilitySize {
            Text(compact).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("\(title). \(detail)")
        } else {
            Text(title).fontWeight(.semibold)
            Text(detail).foregroundStyle(Color.primary.opacity(0.75))
        }
    }

    private var editor: some View {
        VStack(spacing: 6) {
            ReplyPhotoThumbnails(photos: $photos).disabled(sending)
            HStack(alignment: .bottom, spacing: 8) {
                picker().id(state.reply?.id).disabled(sending)
                if typing {
                    Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") { typing = false }
                        .labelStyle(.iconOnly)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .frame(minWidth: 44, minHeight: 44)
                }
                let label = state.reply == nil ? "New message" : "Reply"
                let prompt = size.isAccessibilitySize ? Text(label).font(.caption) : nil
                let lines = size.isAccessibilitySize || !photos.pictures.isEmpty ? 2 : 4
                TextField(label, text: $draft, prompt: prompt, axis: .vertical)
                    .focused($typing)
                    .disabled(sending)
                    .lineLimit(1...(typing && size.isAccessibilitySize ? 1 : lines))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .glassEffect(in: .rect(cornerRadius: 22))
                switch action {
                case .resumeAndSend: EmptyView()
                case .sending, .send:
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
                    .disabled(!state.available || notice != nil || sending || !photos.canSend(draft))
                }
            }
            if case .resumeAndSend(let resume) = action {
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
}
