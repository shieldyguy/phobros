import SwiftUI

@main
struct PhobrosApp: App {
    @StateObject private var probe = AudioProbe(context: "app")

    var body: some Scene {
        WindowGroup {
            ProbeView(probe: probe,
                      sendLog: nil,
                      sendTake: nil)
                .task {
                    probe.configureSession()
                    probe.report()
                }
        }
    }
}
