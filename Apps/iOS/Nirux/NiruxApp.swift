import SwiftUI

@main
struct NiruxApp: App {
    @UIApplicationDelegateAdaptor private var ringer: Ringer

    var body: some Scene {
        WindowGroup {
            RootView(phone: ringer.phone, ringer: ringer)
        }
    }
}

extension Phone {
    static func onDevice() -> Phone {
        let store = PhoneStore()
        let phone = Phone(
            store: .init(load: store.load, save: store.save, make: PhoneKey.make, restore: PhoneKey.restore,
                         liveGrant: store.liveGrant, saveGrant: store.saveGrant),
            noteFiles: NoteFiles(root: .applicationSupportDirectory, defaults: .standard),
            deviceName: UIDevice.current.name
        )
        #if DEBUG && targetEnvironment(simulator)
        if let link = UserDefaults.standard.string(forKey: "pairingLink") {
            phone.scan()
            phone.scanned(link)
        }
        #endif
        return phone
    }
}
