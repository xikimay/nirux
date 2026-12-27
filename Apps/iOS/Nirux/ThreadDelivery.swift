import NiruxCore
import SwiftUI

enum ThreadDelivery: View {
    case reply(ThreadHistory.Receipt)
    case pending(cancel: (() -> Void)?)
    case queued(NiruxCloud.DirectReason?, cancel: (() -> Void)?)
    case deferred(cancel: (() -> Void)?)
    case cancelling, cancelled
    case claimed, delivered, active
    case refused(NiruxCloud.DirectReason?)
    case uncertain(NiruxCloud.DirectReason?)
    case failed(reason: String, retry: () -> Void)

    var body: some View {
        Group {
            if case .reply(let receipt) = self {
                switch receipt {
                case .sent: Label("Reply sent", systemImage: "checkmark")
                case .delivered: Label("Reply delivered", systemImage: "checkmark.circle")
                case .missed: Label("Closed without delivery", systemImage: "exclamationmark.circle")
                }
            } else {
                message.frame(minHeight: 44)
            }
        }
        .font(.footnote)
        .foregroundStyle(Color.primary.opacity(0.75))
    }

    @ViewBuilder private var message: some View {
        switch self {
        case .reply: EmptyView()
        case .pending(let cancel):
            status(String(localized: "On iPhone · waiting for Cloud"), symbol: "iphone", button: "Cancel", action: cancel)
        case .queued(let reason, let cancel):
            let text = switch reason {
            case .question: String(localized: "Waiting · answer the agent on your Mac")
            case .draft: String(localized: "Waiting · a draft is in the prompt on your Mac")
            case .unreadMessage: String(localized: "Waiting · the previous message isn’t read yet")
            case .turnRunning: String(localized: "Waiting for the turn to end")
            default: String(localized: "Queued in Cloud")
            }
            status(text, symbol: "clock", button: "Cancel", action: cancel)
        case .deferred(let cancel):
            status(String(localized: "In Cloud · awaiting Mac connection"), symbol: "wifi.slash", button: "Cancel", action: cancel)
        case .cancelling: Label("Cancelling", systemImage: "clock")
        case .cancelled: Label("Cancelled", systemImage: "xmark.circle")
        case .claimed: Label("Received by Mac", systemImage: "laptopcomputer")
        case .delivered: Label("Delivered to agent", systemImage: "checkmark.circle")
        case .active: Label("Agent resumed work", systemImage: "play.circle")
        case .refused(let reason):
            let text = switch reason {
            case .question: String(localized: "Message declined · the agent was asking something on your Mac")
            case .draft: String(localized: "Message declined · a draft was in the prompt on your Mac")
            case .agentGone: String(localized: "Message declined · the agent wasn’t at the front of its terminal")
            case .turnRunning: String(localized: "Message declined · the agent was busy on your Mac")
            case .turnOver: String(localized: "Message declined · that turn was already over")
            default: String(localized: "Message declined")
            }
            Label(text, systemImage: "exclamationmark.circle")
        case .uncertain(.returned): Label("Left unsent in the prompt · check on Mac before resending", systemImage: "questionmark.circle")
        case .uncertain: Label("Delivery unconfirmed · check on Mac before resending", systemImage: "questionmark.circle")
        case .failed(let reason, let retry):
            status(reason, symbol: "exclamationmark.circle", button: "Retry", action: retry)
        }
    }

    @ViewBuilder private func status(_ text: String, symbol: String, button: LocalizedStringKey, action: (() -> Void)?) -> some View {
        if let action {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Label(text, systemImage: symbol).fixedSize()
                    control(button, action: action)
                }
                VStack(alignment: .trailing, spacing: 0) {
                    Label(text, systemImage: symbol).fixedSize(horizontal: false, vertical: true)
                    control(button, action: action)
                }
            }
        } else {
            Label(text, systemImage: symbol)
        }
    }

    private func control(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).fontWeight(.semibold).fixedSize()
                .foregroundStyle(.tint)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
    }
}
