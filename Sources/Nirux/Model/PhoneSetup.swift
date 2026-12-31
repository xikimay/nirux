import Foundation

/// What stands between the user and a paired iPhone (`SetupAsk.Step.iPhone`), in the order they get past it.
enum PhoneStep: String, CaseIterable, Sendable {
    /// No address in Settings › Nirux Cloud.
    case server
    /// None in the Keychain; or one the server refuses.
    case token, newToken
    /// It pairs no iPhone: too old, or not told of the phones' token.
    case serverUpdate, serverPhones
    /// The phones get in with one of their own.
    case phonesToken, newPhonesToken
    case pairing

    /// Two of the same place are one step, left for another reason.
    private var place: Int {
        switch self {
        case .server: 0
        case .token, .newToken: 1
        case .serverUpdate, .serverPhones: 2
        case .phonesToken, .newPhonesToken: 3
        case .pairing: 4
        }
    }

    func isAfter(_ other: PhoneStep) -> Bool { place > other.place }

    /// On the card.
    var title: String {
        switch self {
        case .server: "Connect your Nirux Cloud server"
        case .token: "Enter your server’s token"
        case .newToken: "Fix your server’s token"
        case .serverUpdate: "Update your Nirux Cloud server"
        case .serverPhones: "Set up iPhones on your server"
        case .phonesToken: "Enter the phones’ token"
        case .newPhonesToken: "Fix the phones’ token"
        case .pairing: "Pair your iPhone"
        }
    }

    var detail: String {
        switch self {
        case .server:
            "Your iPhone reaches this Mac through a server of your own. Enter its address and token. To install one, follow "
                + "nirux-cloud’s deploy/README.md."
        case .token: "The Client ID and Client Secret of this Mac’s Cloudflare service token. They stay in your Keychain."
        case .newToken: "Your server refuses the one this Mac has. Test Connection says why."
        case .serverUpdate: "It runs a nirux-cloud from before iPhones."
        case .serverPhones: "nirux-cloud’s deploy/README.md says how, under Phones."
        case .phonesToken: "iPhones get in with a Cloudflare token of their own, never this Mac’s. Enter it under Devices."
        case .newPhonesToken: "Your server refuses the one under Devices. Enter it again, or let it in on Cloudflare."
        case .pairing: "You scan a code in the Nirux app on your iPhone, then allow it on this Mac."
        }
    }

    var button: String { self == .pairing ? "Pair iPhone…" : "Open Settings…" }

    /// For read_setup, once it is behind the user.
    private var done: String {
        switch self {
        case .server: "a server is set"
        case .token, .newToken: "it takes this Mac's token"
        case .serverUpdate, .serverPhones: "it pairs iPhones"
        case .phonesToken, .newPhonesToken: "it takes the phones' token"
        case .pairing: "an iPhone is paired"
        }
    }

    private var missing: String {
        switch self {
        case .server: "no server is set"
        case .token: "the Keychain has no token for it"
        case .newToken: "it refuses this Mac's token"
        case .serverUpdate: "its nirux-cloud is from before iPhones"
        case .serverPhones: "it isn't set up for iPhones"
        case .phonesToken: "the phones' token isn't saved"
        case .newPhonesToken: "it refuses the phones' token"
        case .pairing: "no iPhone is paired"
        }
    }

    /// To an agent that didn't hear of this one before.
    fileprivate var refusal: String? {
        switch self {
        case .newToken: "Their server refuses the token this Mac has."
        case .newPhonesToken: "Their server refuses the phones' token."
        default: nil
        }
    }

    /// Where the user stands, up to this one.
    fileprivate var road: [String] { [Self.server, .token, .serverPhones, .phonesToken].filter(isAfter).map(\.done) + [missing] }

    fileprivate static let paired = [Self.server, .token, .pairing].map(\.done)
    fileprivate static let unread = [Self.server.done]
}

/// The way to a paired iPhone, as last read on the user's server.
struct PhoneSetup: Equatable, Sendable {
    /// Nil: it couldn't be read, for `problem`.
    var isPaired: Bool?
    /// What is left, as last known: it words the card while the server can't be read.
    var step: PhoneStep?
    var problem: String?

    static func waits(_ step: PhoneStep) -> PhoneSetup { .init(isPaired: false, step: step) }

    /// Not read yet, the likeliest.
    func stepLeft(hasServer: Bool) -> PhoneStep { step ?? (hasServer ? .pairing : .server) }

    /// For read_setup, in order.
    var road: [String] {
        switch isPaired {
        case true?: PhoneStep.paired
        case false?: step?.road ?? []
        case nil: PhoneStep.unread + ["Nirux couldn't check the rest: \(problem ?? "the Keychain or their server hasn't answered yet.")"]
        }
    }

    struct KeychainRefusal: Error {
        let token: String
        let reason: Error
        var at = Date().timeIntervalSince1970
    }

    /// Whether Access or the server turned the token down.
    static func isRefusal(_ error: Error) -> Bool {
        switch error as? NiruxCloudClient.Failure {
        case .refused?, .signInAsked?, .answered(status: 403, _)?: true
        default: false
        }
    }

    /// Why a reading that failed says nothing of the steps. Without the server's address, which an agent isn't told.
    static func problem(_ error: Error) -> String {
        if let refusal = error as? KeychainRefusal {
            return "The Keychain didn’t give Nirux \(refusal.token): \(refusal.reason.localizedDescription)"
        }
        let why: String? = switch error {
        case NiruxCloudClient.Failure.answered(let status, _) where status >= 500: "It answered \(status): the server or its tunnel is down."
        case NiruxCloudClient.Failure.answered, NiruxCloudClient.Failure.unreadable, NiruxCloudClient.Failure.notHTTP:
            "What answers at its address isn’t a Nirux Cloud server, or not one Nirux knows."
        case URLError.notConnectedToInternet: "This Mac is offline."
        case URLError.cannotFindHost, URLError.dnsLookupFailed: "Nothing has the address they entered."
        default: nil
        }
        return ["Nirux couldn’t reach their Nirux Cloud server.", why].compactMap(\.self).joined(separator: " ")
    }
}

// MARK: - What leaves the Mac

/// A switch that sends something to the user's server, off until they turn it on.
struct CloudShare: Equatable, Sendable {
    let title: String
    let place: SetupSetting.Place
    let isOn: Bool
    let leaves: String

    fileprivate static let tasksTitle = "Show tasks in Nirux Cloud"

    /// `isLeadCardOn`, `isLeadThreadOn`: for the server in use. Nil: the space has no Lead to share.
    static func all(_ values: SetupSetting.Values, isLeadCardOn: Bool?, isLeadThreadOn: Bool?) -> [CloudShare] {
        let app = values.app
        return [
            .init(title: tasksTitle, place: .defaults, isOn: values.showsTasksInCloud, leaves: SpaceDefaults.cloudSharing),
            .init(
                title: "Show agent profiles on iPhone", place: .defaults,
                isOn: values.showsTasksInCloud && values.space.cloudAgentProfiles == true,
                leaves: "Promoted agents’ names, spaces, appearance, CLI and status."
            ),
            isLeadCardOn.map {
                .init(title: "Show Lead card on iPhone", place: .defaults, isOn: values.showsTasksInCloud && $0, leaves: "“Lead” and the space.")
            },
            isLeadThreadOn.map {
                .init(
                    title: "Share Lead thread…", place: .defaults, isOn: $0,
                    leaves: "The Lead’s new replies and questions, for one iPhone, which can write to it."
                )
            },
            .init(
                title: "Let paired iPhones start sessions", place: .cloud, isOn: app.cloudServer != nil && app.phonesStartOn == app.cloudServer,
                leaves: "This Mac’s name, the shared spaces, their repositories and agents. iPhones then start sessions there, with this Mac’s "
                    + "usual permissions."
            ),
            .init(
                title: "Leave a copy of each session on the server", place: .cloud,
                isOn: app.cloudServer != nil && app.copiesLeftOn == app.cloudServer,
                leaves: "Whole conversations, secrets the agent read included, and the code origin lacks."
            ),
            .init(
                title: "Share live agent text from this Mac", place: .cloud,
                isOn: app.cloudServer != nil && app.liveScreenConsent?.server.absoluteString == app.cloudServer,
                leaves: "The agents’ terminal text while an allowed iPhone watches, end-to-end encrypted. It may hold secrets."
            ),
        ].compactMap(\.self)
    }
}

extension SetupSetting.Values {
    var showsTasksInCloud: Bool { app.showsAllSpacesInCloud || space.showsTasksInCloud }
}

// MARK: - For the agent

extension PhoneSetup {
    /// The one step to give the user, and the call that brings them to it. Nil: none is left, or Nirux can't tell.
    func nextStep(showsTasks: Bool) -> String? {
        let (tool, iPhone, tasks) = (ChangeSetupTool.name, SetupAsk.Step.iPhone.rawValue, SpaceDefaults.CodingKeys.cloudJournal.rawValue)
        return switch isPaired {
        case nil: nil
        case false?:
            #"“\#((step ?? .server).title)”, the user's: \#(tool) {"user_steps": ["\#(iPhone)"]} puts its button on a card."#
                + (step == .server ? " Installing the server is theirs too: nirux-cloud's deploy/README.md says how." : "")
        case true? where showsTasks: nil
        case true?: #"“\#(CloudShare.tasksTitle)”, the user's click: \#(tool) {"settings": {"\#(tasks)": true}} asks for it."#
        }
    }

    /// Once a step is behind them.
    func news(showsTasks: Bool) -> String? {
        nextStep(showsTasks: showsTasks).map { "Next: " + $0 }
            ?? (isPaired == true ? "This space's tasks show on their iPhone, to read and answer there." : nil)
    }
}

extension SetupAsk.Step {
    /// Where `card` has the user on the way to their iPhone.
    private static func phoneStep(on card: AskCard?) -> PhoneStep? {
        (card?.lines.first { $0.id == iPhone.line }?.thing).flatMap(PhoneStep.init(rawValue:))
    }

    /// What became of the step they were at. Nil: nothing an agent should hear.
    static func phoneNews(from card: AskCard?, to next: AskCard) -> String? {
        guard let before = phoneStep(on: card), let now = phoneStep(on: next), before != now else { return nil }
        return now.isAfter(before) ? "Done: \(before.title)." : now.refusal
    }
}
