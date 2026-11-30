import Foundation
import UserNotifications

/// 알림 센터에서 `NotificationManager`가 쓰는 부분만 추린 경계.
/// 테스트는 가짜를 넣어, 번들 밖에서 크래시하는 `UNUserNotificationCenter`를 피한다.
@MainActor
protocol NotificationScheduling: AnyObject {
    func add(_ request: UNNotificationRequest)
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
    func removeAllDeliveredNotifications()
    func removeAllPendingNotificationRequests()
}

/// 실제 시스템 알림 센터 어댑터.
///
/// 앱이 전면(활성)일 때 도착한 알림은 delegate가 없으면 배너 없이 버려진다. 팝오버를
/// 열 때 앱을 활성화하므로, 그 상태에서도 완료 알림이 보이도록 delegate로 표시를 허락한다.
/// (`center.delegate`는 weak — 이 어댑터는 `NotificationManager`가 붙잡고 있다.)
@MainActor
private final class SystemNotificationCenter: NSObject, NotificationScheduling, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()

    override init() {
        super.init()
        center.delegate = self
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // 사운드는 SoundManager가 따로 재생하므로 배너·목록만.
        completionHandler([.banner, .list])
    }

    func add(_ request: UNNotificationRequest) {
        center.add(request) { error in
            if let error {
                NSLog("[Notification] 전송 실패: \(error.localizedDescription)")
            }
        }
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func removeAllDeliveredNotifications() { center.removeAllDeliveredNotifications() }
    func removeAllPendingNotificationRequests() { center.removeAllPendingNotificationRequests() }

    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound]) { _, error in
            if let error {
                NSLog("[Notification] 권한 요청 실패: \(error.localizedDescription)")
            }
        }
    }
}

/// 세션 전환 시 macOS 네이티브 알림을 띄운다. (M3)
///
/// 알림 권한은 최초 실행 때 요청한다. 스킵으로 넘어간 전환에는 알림을 띄우지 않고,
/// 정상 완료된 전환에만 알림 + (설정 시) 사운드를 낸다.
///
/// 지난 세션의 알림은 다음 세션이 시작될 때 지운다(전달된 것과 대기 중인 것 모두).
/// 이때 `removeAll…`을 쓰지 않고 이 매니저가 게시한 식별자만 지운다 — 알림 센터 호출은
/// 비동기라, 같은 전환에서 게시하는 새 완료 알림과 순서가 뒤바뀌면 새 알림까지 지워질 수
/// 있기 때문이다.
///
/// 식별자는 UserDefaults에 저장해 재실행 후에도 이어받는다 — 앱 실행 시점에는 아무것도
/// 지우지 않고, 다음 새 세션 시작 때 이전 실행의 알림까지 함께 지운다.
///
/// 식별자 저장 이전 버전이 남긴 알림(추적 불가)은 `removeAll…`로만 지울 수 있다. 이
/// 비동기 일괄 삭제는 같은 전환에서 `add`가 없는 경우, 즉 사용자가 정지 상태에서 집중을
/// 시작할 때만 단 한 번 실행한다. 자동 휴식 시작은 완료 알림 게시와 같은 전환이라
/// 경합할 수 있으므로 절대 쓰지 않는다.
@MainActor
final class NotificationManager: ObservableObject {
    private let engine: TimerEngine
    private var center: NotificationScheduling?
    private let defaults: UserDefaults

    private enum Keys {
        static let postedIDs = "notifications.postedIdentifiers"
        static let legacySweepDone = "notifications.legacySweepDone"
    }

    /// 게시했지만 아직 정리하지 않은 알림 식별자들(재실행 후에도 유지).
    private(set) var postedIdentifiers: [String] {
        get { defaults.stringArray(forKey: Keys.postedIDs) ?? [] }
        set { defaults.set(newValue, forKey: Keys.postedIDs) }
    }

    /// - Parameters:
    ///   - center: 주입하면 그 센터를 쓴다(테스트). 생략하면 앱 번들일 때만
    ///     시스템 알림 센터를 쓰고, 개발 raw 실행에서는 알림을 건너뛴다.
    ///   - defaults: 게시 식별자 저장소. 테스트는 격리된 suite를 넘긴다.
    init(engine: TimerEngine, center: NotificationScheduling? = nil, defaults: UserDefaults = .standard) {
        self.engine = engine
        self.defaults = defaults

        if let center {
            self.center = center
        } else {
            // 번들 밖(개발 raw 실행)에서는 UNUserNotificationCenter가 크래시하므로 건너뛴다.
            guard AppEnvironment.isBundledApp else {
                NSLog("[Notification] 앱 번들이 아니어서 알림을 건너뜁니다(개발 실행).")
                return
            }
            let system = SystemNotificationCenter()
            system.requestAuthorization()
            self.center = system
        }

        engine.addSessionStartObserver { [weak self] started in
            self?.handleSessionStart(started)
        }
        engine.addSessionEndObserver { [weak self] finished, completedNormally in
            self?.handle(finished: finished, completedNormally: completedNormally)
        }
    }

    /// 새 세션 시작: 지난 세션(이전 실행 포함)의 알림을 지운다.
    ///
    /// 집중 세션은 자동 시작되지 않으므로 `.focus` 시작은 항상 사용자가 정지 상태에서
    /// 시작한 경우다 — 같은 전환에 `add`가 없어 일괄 삭제가 안전한 유일한 시점이다.
    func handleSessionStart(_ started: SessionType) {
        clearPosted()
        if started == .focus, let center, !defaults.bool(forKey: Keys.legacySweepDone) {
            defaults.set(true, forKey: Keys.legacySweepDone)
            center.removeAllDeliveredNotifications()
            center.removeAllPendingNotificationRequests()
        }
    }

    func handle(finished: SessionType, completedNormally: Bool) {
        guard completedNormally, let center else { return }

        // 새 완료 알림이 지난 완료 알림을 대체한다(집중 완료 → 휴식 끝). 자동 휴식
        // 시작 때는 시작 훅이 이미 비웠으므로 여기선 할 일이 없다.
        clearPosted()

        let loc = LocalizationManager.shared
        let content = UNMutableNotificationContent()
        if finished == .focus {
            content.title = loc("집중 완료 🍅", "Focus done 🍅")
            content.body = loc(
                "\(engine.sessionType.title(loc)) 시간이에요. 잠깐 쉬어가요.",
                "Time for \(engine.sessionType.title(loc)). Take a breather."
            )
        } else {
            content.title = loc("휴식 끝 ☕️", "Break over ☕️")
            content.body = loc("다시 집중할 준비됐나요?", "Ready to focus again?")
        }
        // 사운드는 SoundManager가 NSSound로 직접 재생한다(알림 권한과 무관하게 보장).

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        postedIdentifiers.append(request.identifier)
        center.add(request)
    }

    private func clearPosted() {
        guard let center, !postedIdentifiers.isEmpty else { return }
        let stale = postedIdentifiers
        postedIdentifiers.removeAll()
        center.removeDeliveredNotifications(withIdentifiers: stale)
        center.removePendingNotificationRequests(withIdentifiers: stale)
    }
}
