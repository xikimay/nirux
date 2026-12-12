import SwiftUI

@main
struct NiruxApp: App {
    @UIApplicationDelegateAdaptor private var ringer: Ringer
    @State private var phone = Phone(store: PhoneStore())

    var body: some Scene {
        WindowGroup {
            RootView(phone: phone, ringer: ringer)
        }
    }
}
