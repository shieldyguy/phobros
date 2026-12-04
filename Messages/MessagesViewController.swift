import Messages
import SwiftUI
import UIKit

class MessagesViewController: MSMessagesAppViewController {
    private let probe = AudioProbe(context: "imessage")

    override func viewDidLoad() {
        super.viewDidLoad()
        let root = ProbeView(
            probe: probe,
            sendLog: { [weak self] text in
                self?.activeConversation?.insertText(text, completionHandler: nil)
            },
            sendTake: { [weak self] url in
                self?.sendAttachment(url)
            }
        )
        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
    }

    override func didBecomeActive(with conversation: MSConversation) {
        super.didBecomeActive(with: conversation)
        probe.log("extension active")
        requestPresentationStyle(.expanded)
        // Start audio only once Messages has finished activating us.
        probe.configureSession()
        probe.report()
    }

    /// Tests whether a multichannel CAF survives the trip through Messages untouched.
    private func sendAttachment(_ url: URL) {
        let probe = self.probe
        activeConversation?.insertAttachment(url, withAlternateFilename: nil) { error in
            let msg = error.map { "attach error: \($0.localizedDescription)" } ?? "take staged in thread"
            Task { @MainActor in probe.log(msg) }
        }
    }
}
