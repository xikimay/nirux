import SwiftUI

@main
struct NiruxApp: App {
    @State private var phone = Phone(store: PhoneStore())

    var body: some Scene {
        WindowGroup {
            RootView(phone: phone)
        }
    }
}
