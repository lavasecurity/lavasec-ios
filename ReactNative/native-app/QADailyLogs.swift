#if LAVA_QA_TOOLS
import BackgroundTasks
import CryptoKit
import Foundation
import LavaSecAppServices
import LavaSecFilterPipeline
import SwiftUI
import UIKit

/// Owns tester consent, the single immutable retry body, and both wake-up paths.
@MainActor
final class QADailyLogs: NSObject {
    static let shared = QADailyLogs()
    static let isQABundle = Bundle.main.bundleIdentifier == "com.lavasec.dev.qa"
    private let identifier = "com.lavasec.dev.qa.daily-full-logs"
    private let folder = URL.applicationSupportDirectory.appending(path: "QADailyFullLogs", directoryHint: .isDirectory)
    private var consentURL: URL { folder.appending(path: "consent.json") }
    private var consent: Consent?
    private var loaded = false
    private var timer: Timer?
    private var operation: Task<Bool, Never>?
    private var operationID = UUID()
    private var retryAfter = Date.distantPast
    private var borders: [ObjectIdentifier: QALogBorder] = [:]
    private(set) var status = "Send the retained Full logs ZIP at or after 04:00 JST."
    var enabled: Bool { consent != nil }

    private struct Consent: Codable {
        let token: String
        let generation: UUID
        var due: Date
        var receipt: String?
        var failure: String?
    }

    private func archiveURL(_ consent: Consent, slot: String) -> URL {
        folder.appending(path: "\(consent.generation.uuidString)-\(slot).json")
    }

    private static var tokyo: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return calendar
    }

    private static func nextBoundary(_ date: Date) -> Date {
        tokyo.nextDate(after: date, matching: DateComponents(hour: 4, minute: 0, second: 0), matchingPolicy: .nextTime)!
    }

    private static func slot(_ date: Date) -> String {
        let parts = tokyo.dateComponents([.year, .month, .day], from: date.addingTimeInterval(-4 * 3600))
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    func start() {
        guard Self.isQABundle else { return }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated { Self.shared.background(task) }
        }
        let center = NotificationCenter.default
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.protectedDataDidBecomeAvailableNotification,
                     UIApplication.significantTimeChangeNotification, UIScene.didActivateNotification] {
            center.addObserver(self, selector: #selector(wake), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(updateBorders), name: UIWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(lock), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        wake()
    }

    @objc private func lock() {
        if let consent { armBackground(at: max(consent.due, Date().addingTimeInterval(1800))) }
        cancelOperation()
        consent = nil
        loaded = false
        timer?.invalidate()
        updateBorders()
    }

    @objc private func wake() {
        loadIfAvailable()
        updateBorders()
        guard let consent else { return }
        if max(consent.due, retryAfter) <= Date() {
            // Unlock and timer callbacks confer no background execution time.
            // Leave the due date intact for activation or the scheduled BGTask.
            guard UIApplication.shared.applicationState == .active else { return }
            _ = begin(allowBackground: false)
        } else {
            schedule()
        }
    }

    private func loadIfAvailable() {
        guard !loaded, UIApplication.shared.isProtectedDataAvailable else { return }
        do {
            consent = try JSONDecoder().decode(Consent.self, from: Data(contentsOf: consentURL))
            status = consent?.failure ?? consent?.receipt.map { "Last received: " + $0 } ?? "Next upload at or after 04:00 JST."
            loaded = true
        } catch is DecodingError {
            // An invalid grant cannot authorize a read. Permit an explicit fresh
            // opt-in, which writes a new generation and retires the invalid data.
            loaded = true
            status = "Saved consent is invalid. Enable sharing again to opt in."
            try? removeStagedFiles()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            loaded = true
        } catch {
            status = "Sharing paused. Consent could not be read."
        }
    }

    private func persist(_ next: Consent) throws {
        try JSONEncoder().encode(next).write(to: consentURL, options: [.atomic, .completeFileProtection])
        consent = next
        loaded = true
    }

    func confirmEnable(stillAuthorized: @escaping @MainActor () -> Bool) {
        guard Self.isQABundle, loaded, !enabled, stillAuthorized(),
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
              var presenter = scene.keyWindow?.rootViewController else { return }
        while let next = presenter.presentedViewController { presenter = next }
        let revision = LavaProtectionShortcutRuntime.shared.security.viewAuthenticationRevision
        let alert = UIAlertController(title: "Auto-send Full logs daily?",
            message: "QA triagers will receive your full retained logs, including any saved browsing domains from before today. Uploads are due at 04:00 JST. Live copies expire after 7 days and backups may last 30 more days. Turn this off in Device QA to stop future uploads. Enter your installation’s QA enrollment token.",
            preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "QA enrollment token"
            field.isSecureTextEntry = true
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Enable daily upload", style: .default) { [weak alert] _ in
            guard stillAuthorized(), self.loaded, !self.enabled,
                  LavaProtectionShortcutRuntime.shared.security.viewAuthenticationRevision == revision else { return }
            let token = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard token.utf8.count == 64, token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                self.status = "Enter the 64-character token supplied by QA."
                self.changed()
                return
            }
            do {
                var directory = self.folder
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var options = URLResourceValues()
                options.isExcludedFromBackup = true
                try directory.setResourceValues(options)
                try self.persist(Consent(token: token, generation: UUID(), due: Self.nextBoundary(Date())))
                self.retryAfter = .distantPast
                self.status = "Next upload at or after 04:00 JST."
                self.schedule()
            } catch { self.status = "Could not save consent. Daily uploads are off." }
            self.changed()
        })
        presenter.present(alert, animated: true)
    }

    func turnOff() {
        cancelOperation()
        timer?.invalidate()
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        do {
            try FileManager.default.removeItem(at: consentURL)
            consent = nil
            loaded = true
            status = "Daily uploads are off."
            try? removeStagedFiles()
        } catch { status = "Could not remove saved consent. Unlock and turn sharing off again." }
        changed()
    }

    func discardPending() {
        guard Self.isQABundle else { return }
        loadIfAvailable()
        guard let state = consent else { return }
        cancelOperation()
        do {
            try removeStagedFiles()
        } catch {
            // If unlink fails, retire the old filename durably. The new
            // generation can never submit it, even after a process restart.
            var replacement = Consent(token: state.token, generation: UUID(), due: state.due, receipt: state.receipt)
            replacement.failure = state.failure
            do { try persist(replacement) } catch { turnOff(); return }
        }
        retryAfter = Date().addingTimeInterval(60)
        schedule()
    }

    private func removeStagedFiles(keeping url: URL? = nil) throws {
        for item in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            where item.lastPathComponent != consentURL.lastPathComponent && item.lastPathComponent != url?.lastPathComponent {
            try FileManager.default.removeItem(at: item)
        }
    }

    private func cancelOperation() {
        operationID = UUID()
        operation?.cancel()
        operation = nil
    }

    private func schedule() {
        timer?.invalidate()
        guard let consent else { return }
        let date = max(consent.due, retryAfter)
        armBackground(at: date)
        let next = Timer(fireAt: date, interval: 0, target: self, selector: #selector(wake), userInfo: nil, repeats: false)
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    private func armBackground(at date: Date) {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.earliestBeginDate = date
        request.requiresNetworkConnectivity = true
        do { try BGTaskScheduler.shared.submit(request) }
        catch { status = "Background scheduling unavailable. Open Lava after 04:00 JST." }
    }

    private func background(_ task: BGTask) {
        loadIfAvailable()
        guard let job = begin(allowBackground: true) else {
            // A previously opted-in one-shot can fire before first unlock. Keep
            // a wake-up armed without reading either the token or any logs.
            if loaded { schedule() } else { armBackground(at: Date().addingTimeInterval(1800)) }
            task.setTaskCompleted(success: true)
            return
        }
        task.expirationHandler = { job.cancel() }
        Task { @MainActor in task.setTaskCompleted(success: await job.value) }
    }

    private func begin(allowBackground: Bool) -> Task<Bool, Never>? {
        if let operation { return operation }
        guard let state = consent, max(state.due, retryAfter) <= Date() else { return nil }
        let id = UUID()
        operationID = id
        let job = Task { @MainActor in
            // The app can resign active before this queued job gets the main
            // actor. Do not open the history snapshot in that window.
            guard operationID == id else { return false }
            guard allowBackground || UIApplication.shared.applicationState == .active else {
                operation = nil
                armBackground(at: max(state.due, retryAfter))
                return false
            }
            var success = false
            do {
                try await deliver(state)
                success = true
            } catch where operationID == id {
                let failure = error as? UploadError
                status = failure?.message ?? "Upload deferred. Check connectivity and unlock Lava."
                retryAfter = failure?.skipSlot == true ? Self.nextBoundary(Date()) : Date().addingTimeInterval(1800)
                var deferred = state
                deferred.due = retryAfter
                deferred.failure = status
                try? persist(deferred)
            } catch {}
            if operationID == id {
                operation = nil
                schedule()
                changed()
            }
            return success
        }
        operation = job
        return job
    }

    private func validate(_ state: Consent, revision: UInt64) throws {
        let security = LavaProtectionShortcutRuntime.shared.security
        guard !Task.isCancelled, consent?.generation == state.generation, UIApplication.shared.isProtectedDataAvailable,
              security.viewAuthenticationRevision == revision, security.hasCurrentAuthorization(for: .appUnlock),
              security.hasCurrentAuthorization(for: .appSettings) else { throw CancellationError() }
    }

    private func deliver(_ state: Consent) async throws {
        let runtime = LavaProtectionShortcutRuntime.shared
        let revision = runtime.security.viewAuthenticationRevision
        try validate(state, revision: revision)
        let capture = Date()
        let slot = Self.slot(capture)
        let url = archiveURL(state, slot: slot)
        try removeStagedFiles(keeping: url)
        let prepared: (body: Data, hash: Data)
        if FileManager.default.fileExists(atPath: url.path) {
            prepared = try await Task.detached(priority: .utility) {
                let data = try Data(contentsOf: url)
                return (data, Data(SHA256.hash(data: data)))
            }.value
        } else {
            var archive = try await runtime.viewModel.makeLocalLogExportArchive(includeDomainHistory: true, generatedAt: capture)
            // Full logs by default. Only a capture over the Worker budget narrows the debug log to
            // its newest lines; every other file stays complete. The old fixed window is the floor.
            // Skip a rebuild that cannot shrink the debug log when another file is the oversized one.
            for debugLogLimit in [20_000, 5_000]
            where archive.data.count > 4194304 && archive.deviceDebugLogEntryCount > debugLogLimit {
                try validate(state, revision: revision)
                archive = try await runtime.viewModel.makeLocalLogExportArchive(
                    includeDomainHistory: true, generatedAt: capture, debugLogLimit: debugLogLimit)
            }
            try validate(state, revision: revision)
            guard archive.data.count <= 4194304 else { throw UploadError("Full logs exceed the 4 MiB limit. Next attempt tomorrow.", skipSlot: true) }
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
            prepared = try await Task.detached(priority: .utility) {
                let enrollment = SHA256.hash(data: Data(state.token.utf8)).map { String(format: "%02x", $0) }.joined()
                let fields = ["installation": enrollment, "slot": slot, "captured_at": ISO8601DateFormatter().string(from: capture),
                              "build": build, "archive": archive.data.base64EncodedString()]
                // The Worker budgets Base64 plus 2 KiB of metadata. Escaping every
                // slash in compressed bytes can exceed that budget below 4 MiB.
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.withoutEscapingSlashes]
                let data = try encoder.encode(fields)
                return (data, Data(SHA256.hash(data: data)))
            }.value
            try validate(state, revision: revision)
            // The atomic publication shares the consent/clear serialization point.
            try prepared.body.write(to: url, options: [.atomic, .completeFileProtection])
        }
        try validate(state, revision: revision)
        var request = URLRequest(url: LavaSecAPI.productionBaseURL.appending(path: "v1/qa-daily-full-logs"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + state.token, forHTTPHeaderField: "Authorization")
        request = try await DiagnosticsController.attestQAArchive(request, bodyHash: prepared.hash)
        try validate(state, revision: revision)
        let (data, response) = try await PrivateServiceSession.shared.upload(for: request, from: prepared.body, delegate: QARejectRedirect())
        try validate(state, revision: revision)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            let permanent = (400..<500).contains(http.statusCode) && ![408, 425, 429].contains(http.statusCode)
            throw UploadError("Upload failed (HTTP \(http.statusCode)). Check QA enrollment and service availability.", skipSlot: permanent)
        }
        struct Receipt: Decodable { let received_at: String }
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data).received_at else {
            throw UploadError("Invalid upload receipt. Next attempt tomorrow.", skipSlot: true)
        }
        var next = state
        next.receipt = receipt
        next.failure = nil
        next.due = Self.nextBoundary(capture)
        try persist(next)
        try? FileManager.default.removeItem(at: url)
        status = "Last received: " + receipt
        retryAfter = .distantPast
    }

    private struct UploadError: Error {
        let message: String
        let skipSlot: Bool
        init(_ message: String, skipSlot: Bool) { self.message = message; self.skipSlot = skipSlot }
    }

    private func changed() {
        updateBorders()
        LavaAppBridge.shared.qaSession?.changed()
    }

    @objc private func updateBorders() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeIDs = Set(scenes.map(ObjectIdentifier.init))
        borders = borders.filter { activeIDs.contains($0.key) }
        guard enabled else {
            borders.values.forEach { $0.hide() }
            borders.removeAll()
            return
        }
        for scene in scenes {
            let id = ObjectIdentifier(scene)
            if borders[id] == nil { borders[id] = QALogBorder(scene: scene) }
        }
    }
}

private final class QARejectRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Outline the entire scene without changing the host's safe area or intercepting touches.
@MainActor
private final class QALogBorder {
    private let window: UIWindow

    init(scene: UIWindowScene) {
        window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.isUserInteractionEnabled = false
        window.rootViewController = OutlineController()
        window.isHidden = false
    }

    private final class OutlineController: UIViewController {
        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.layer.borderWidth = 3
            updateBorderColor()
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: OutlineController, _: UITraitCollection) in
                controller.updateBorderColor()
            }
            view.layer.cornerCurve = .continuous
            if #available(iOS 26.0, *) {
                view.cornerConfiguration = .corners(radius: .containerConcentric())
            }
            view.isAccessibilityElement = true
            view.accessibilityLabel = "Daily log upload is ON"
        }

        private func updateBorderColor() {
            let orange = UIColor(LavaStyle.lavaOrange).withAlphaComponent(0.2)
            view.layer.borderColor = orange.resolvedColor(with: traitCollection).cgColor
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            if #unavailable(iOS 26.0) {
                // Earlier UIKit has no window corner API. Approximate rounded phones
                // using the cutout inset in either orientation, leaving square screens flat.
                let insets = view.safeAreaInsets
                view.layer.cornerRadius = traitCollection.userInterfaceIdiom == .phone && insets.bottom > 0
                    ? max(insets.top, insets.left, insets.right) : 0
            }
            // Keep the original top-strip VoiceOver target clear of the app's controls.
            let strip = CGRect(x: 0, y: 0, width: view.bounds.width, height: view.layer.borderWidth)
            view.accessibilityFrame = UIAccessibility.convertToScreenCoordinates(strip, in: view)
        }
    }

    func hide() {
        window.isHidden = true
    }
}
#endif
