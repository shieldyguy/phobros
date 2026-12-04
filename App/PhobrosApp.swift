import SwiftUI

@main
struct PhobrosApp: App {
    @StateObject private var model = OverdubModel()

    var body: some Scene {
        WindowGroup {
            OverdubView(model: model, onSend: nil)
        }
    }
}
