#if !os(tvOS)
import Foundation
import Observation
import SmartTubeIOSCore
import UserNotifications

// MARK: - Local notification permission
//
// The one permission flow for local notifications (offline downloads and new uploads). The system
// shows its prompt once; later calls return the stored answer.

enum LocalNotificationPermission {
    static func request() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    static func isAuthorized() async -> Bool {
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: true
        default: false
        }
    }
}

// MARK: - NotificationTapRouter

/// The notification centre delegate. A tap on a notification that carries a `smarttube://` URL is
/// handed to the app's URL handling; the URL waits until a window asks for taps, so a tap that
/// launched the app is not lost. New-upload alerts also show while the app is in front.
@MainActor
public final class NotificationTapRouter: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = NotificationTapRouter()
    nonisolated static let urlKey = "url"

    private var pending: URL?
    private var subscribers: [(id: UUID, continuation: AsyncStream<URL>.Continuation)] = []

    /// Becomes the delegate. Call before the app finishes launching.
    public func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    /// Taps for one window; the newest listener gets them, a waiting tap is delivered at once.
    public func taps() -> AsyncStream<URL> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers.append((id, continuation))
        if let pending {
            self.pending = nil
            continuation.yield(pending)
        }
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.subscribers.removeAll { $0.id == id } }
        }
        return stream
    }

    func deliver(_ url: URL) {
        if let latest = subscribers.last {
            latest.continuation.yield(url)
        } else {
            pending = url
        }
    }

    // Async protocol witness.
    // swiftlint:disable async_without_await
    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        NewUploadNotificationContent.isUploadAlert(notification.request.identifier) ? [.banner, .list, .sound] : []
    }
    // swiftlint:enable async_without_await

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let string = response.notification.request.content.userInfo[Self.urlKey] as? String,
            let url = URL(string: string), SmartTubeRoute(url: url) != nil
        else { return }
        await deliver(url)
    }
}
#endif
