import Messages
import SwiftUI
import UIKit

class MessagesViewController: MSMessagesAppViewController {
    private let model = OverdubModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        let root = OverdubView(model: model, onSend: { [weak self] url in
            self?.send(url)
        })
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
        model.refreshClipboard()
        requestPresentationStyle(.expanded)
    }

    override func didResignActive(with conversation: MSConversation) {
        super.didResignActive(with: conversation)
        model.capture.stopRunning()
    }

    private func send(_ url: URL) {
        let model = self.model
        activeConversation?.insertAttachment(url, withAlternateFilename: nil) { error in
            if let error {
                Task { @MainActor in model.status = "couldn't add to thread: \(error.localizedDescription)" }
            }
        }
        requestPresentationStyle(.compact)
    }
}
