import UIKit
import UniformTypeIdentifiers

/// Serializes Files presentations and releases the continuation on cancellation or dismissal.
@MainActor
final class BackupDocumentPicker: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private var pending: CheckedContinuation<URL, Error>?
    private var active: UIDocumentPickerViewController?

    func select(_ picker: UIDocumentPickerViewController) async throws -> URL {
        guard pending == nil, let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }),
            var presenter = scene.keyWindow?.rootViewController else { throw CancellationError() }
        while let next = presenter.presentedViewController { presenter = next }
        guard presenter.viewIfLoaded?.window != nil, !presenter.isBeingDismissed else { throw CancellationError() }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                active = picker
                picker.delegate = self
                picker.allowsMultipleSelection = false
                NotificationCenter.default.addObserver(self, selector: #selector(sceneDisconnected),
                    name: UIScene.didDisconnectNotification, object: scene)
                presenter.present(picker, animated: true)
                // A rejected presentation has no delegate callback. UIKit establishes
                // the presenting relationship before the transition finishes.
                guard picker.presentingViewController != nil else {
                    finish(picker, url: nil)
                    return
                }
                picker.presentationController?.delegate = self
            }
        } onCancel: {
            Task { @MainActor [weak self, weak picker] in
                guard let picker, self?.active === picker else { return }
                picker.dismiss(animated: true)
                self?.finish(picker, url: nil)
            }
        }
    }

    @objc private func sceneDisconnected() {
        if let active { finish(active, url: nil) }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finish(controller, url: urls.first)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(controller, url: nil)
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        if let picker = presentationController.presentedViewController as? UIDocumentPickerViewController {
            finish(picker, url: nil)
        }
    }

    private func finish(_ picker: UIDocumentPickerViewController, url: URL?) {
        guard active === picker, let pending else { return }
        NotificationCenter.default.removeObserver(self, name: UIScene.didDisconnectNotification, object: nil)
        self.pending = nil
        active = nil
        if let url { pending.resume(returning: url) }
        else { pending.resume(throwing: CancellationError()) }
    }
}
