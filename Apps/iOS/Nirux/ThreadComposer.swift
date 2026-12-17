import SwiftUI

enum ThreadComposerAction {
    case send(() -> Void)
    case sending
    case resumeAndSend(() -> Void)
}

struct ThreadComposer<Picker: View>: View {
    let state: ThreadState
    var leadReadOnly = false
    let reading: ThreadReading
    let note: String?
    @Binding var draft: String
    @Binding var photos: ReplyPhotos
    let choose: (ThreadState.Input) -> Void
    let viewQuestion: (() -> Void)?
    let latest: () -> Void
    let action: ThreadComposerAction
    @ViewBuilder let picker: () -> Picker
    @FocusState private var typing: Bool
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.colorScheme) private var scheme

    private var sending: Bool {
        if case .sending = action { true } else { false }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let note {
                ScrollView {
                    Label(note, systemImage: "exclamationmark.triangle").font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 90)
                .fixedSize(horizontal: false, vertical: true)
            }
            if state.input == .readOnly {
                HStack {
                    availability.frame(maxWidth: .infinity, alignment: .leading)
                    jumpToLatest
                }
                .padding(.vertical, 4)
            } else {
                if !state.available {
                    Label("This destination is no longer available. Your draft is saved.", systemImage: "exclamationmark.circle").font(.footnote)
                } else if state.activity == .received, !typing, state.free == nil {
                    availability
                }
                HStack {
                    if let question = state.question, state.reply?.id != question.id {
                        Button("Reply to question", systemImage: "arrowshape.turn.up.left") { choose(.reply(question)) }
                            .font(.subheadline.weight(.medium))
                            .disabled(sending)
                    } else if let free = state.free, state.input != free {
                        Button("New message", systemImage: "square.and.pencil") { choose(free) }
                            .font(.subheadline.weight(.medium))
                            .disabled(sending)
                    }
                    if let viewQuestion {
                        Button(action: viewQuestion) {
                            ViewThatFits(in: .horizontal) {
                                Label("View question", systemImage: "arrowshape.turn.up.left")
                                Image(systemName: "arrowshape.turn.up.left")
                            }
                            .font(.subheadline.weight(.medium))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                        }
                        .accessibilityLabel("View question")
                    }
                    if reading != .latest || typing { Spacer(minLength: 0) }
                    jumpToLatest
                    if typing {
                        Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") { typing = false }
                            .labelStyle(.iconOnly)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                editor
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .overlay(alignment: .top) { Divider() }
        .onChange(of: typing) { if typing && state.available { choose(state.input) } }
    }

    @ViewBuilder private var jumpToLatest: some View {
        if reading != .latest {
            let recent = reading == .newActivity
            Button(action: latest) {
                Image(systemName: recent ? "arrow.down.circle.fill" : "arrow.down.circle")
                    .font(.title2)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel(recent ? "Go to new activity" : "Go to latest message")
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
            ReplyPhotoPreviews(photos: $photos).disabled(sending)
            HStack(alignment: .bottom, spacing: 8) {
                picker().id(state.reply?.id).disabled(sending)
                let label = state.reply == nil || state.question == nil ? "New message" : "Reply"
                let prompt = size.isAccessibilitySize ? Text(label).font(.system(size: 17)) : nil
                let lines = size.isAccessibilitySize ? 2 : 4
                TextField(label, text: $draft, prompt: prompt, axis: .vertical)
                    .focused($typing)
                    .lineLimit(1...(typing && size == .accessibility5 ? 1 : lines))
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
                    .accessibilityLabel(state.reply == nil || state.question == nil ? "Send message" : "Send reply")
                    .font(.body.weight(.semibold))
                    .buttonStyle(.glassProminent)
                    .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .disabled(!state.available || sending || !photos.canSend(draft))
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
