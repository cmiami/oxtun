import ScreenCaptureKit
import OxtunKit

/// One picture of a window or display the user chooses in macOS's own sharing picker. That choice is the
/// permission: the app never asks for Screen Recording and sees nothing else. The picture stays in memory.
@MainActor
final class ScreenPicker: NSObject, SCContentSharingPickerObserver {
    private var waiting: CheckedContinuation<CGImage?, any Error>?

    /// Nil if the user cancels.
    func image() async throws -> CGImage? {
        // Asked for again while the picker is up: the first request ends as if cancelled.
        finish(.success(nil))
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow, .singleDisplay]
        configuration.allowsChangingSelectedContent = false
        configuration.excludedBundleIDs = [OxtunIdentifiers.appBundleID]
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        return try await withCheckedThrowingContinuation {
            waiting = $0
            picker.present()
        }
    }

    private func finish(_ result: Result<CGImage?, any Error>) {
        guard let waiting else { return }
        self.waiting = nil
        // Inactive again, or macOS keeps offering to share the screen with the app.
        SCContentSharingPicker.shared.isActive = false
        SCContentSharingPicker.shared.remove(self)
        waiting.resume(with: result)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        let shot = SCStreamConfiguration()
        shot.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
        shot.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
        shot.showsCursor = false
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: shot) { image, error in
            Task { @MainActor in self.finish(error.map(Result.failure) ?? .success(image)) }
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in finish(.success(nil)) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        Task { @MainActor in finish(.failure(error)) }
    }
}
