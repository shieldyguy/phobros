import SwiftUI

@main
struct PhobrosApp: App {
    init() {
        Theme.applyAppearance()
        Screen.keepAwake = { UIApplication.shared.isIdleTimerDisabled = $0 }
    }

    var body: some Scene {
        WindowGroup {
            LibraryView().phobrosStyle()
        }
    }
}
