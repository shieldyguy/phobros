import SwiftUI

@main
struct PhobrosApp: App {
    init() { Theme.applyAppearance() }

    var body: some Scene {
        WindowGroup {
            LibraryView().phobrosStyle()
        }
    }
}
