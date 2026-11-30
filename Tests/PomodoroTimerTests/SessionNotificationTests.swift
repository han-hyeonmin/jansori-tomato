import XCTest
import UserNotifications
@testable import PomodoroTimer

/// 알림 센터 호출을 기록하는 가짜.
@MainActor
private final class FakeNotificationCenter: NotificationScheduling {
    var added: [String] = []
    var removedDelivered: [String] = []
    var removedPending: [String] = []
    var removeAllDeliveredCount = 0
    var removeAllPendingCount = 0

    func add(_ request: UNNotificationRequest) { added.append(request.identifier) }
    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) { removedDelivered += identifiers }
    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) { removedPending += identifiers }
    func removeAllDeliveredNotifications() { removeAllDeliveredCount += 1 }
    func removeAllPendingNotificationRequests() { removeAllPendingCount += 1 }
}

@MainActor
final class SessionNotificationTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "PomodoroTimerTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// 1분 집중 · 1분 짧은 휴식으로 테스트를 빠르게 돈다.
    private func makeEngine() -> TimerEngine {
        var settings = PomodoroSettings.default
        settings.focusMinutes = 1
        settings.shortBreakMinutes = 1
        settings.longBreakMinutes = 1
        return TimerEngine(settings: settings, defaults: defaults)
    }

    /// 현재 세션이 끝날 때까지 tick한다(실제 시간을 기다리지 않는다).
    private func finishCurrentSession(_ engine: TimerEngine) {
        let type = engine.sessionType
        for _ in 0..<(engine.totalSeconds + 1) where engine.sessionType == type {
            engine.tick()
        }
        XCTAssertNotEqual(engine.sessionType, type, "세션이 끝나지 않았다")
    }

    // MARK: TimerEngine 세션 시작 훅

    func testStartFromIdleBeginsSessionButResumeDoesNot() {
        let engine = makeEngine()
        var started: [SessionType] = []
        engine.addSessionStartObserver { started.append($0) }

        engine.start()
        XCTAssertEqual(started, [.focus])

        engine.pause()
        engine.start()   // 재개(잠자기 복귀와 같은 경로) — 새 세션 아님
        XCTAssertEqual(started, [.focus])
        engine.reset()
    }

    func testAutomaticBreakStartBeginsSessionBeforeEndObservers() {
        let engine = makeEngine()
        var events: [String] = []
        engine.addSessionStartObserver { events.append("start:\($0)") }
        engine.addSessionEndObserver { finished, _ in events.append("end:\(finished)") }

        engine.start()
        events.removeAll()
        finishCurrentSession(engine)

        XCTAssertEqual(engine.sessionType, .shortBreak)
        XCTAssertEqual(events, ["start:shortBreak", "end:focus"])
        engine.reset()
    }

    // MARK: NotificationManager

    func testLaunchClearsNothing() {
        let center = FakeNotificationCenter()
        defaults.set(["left-from-last-run"], forKey: "notifications.postedIdentifiers")
        let manager = NotificationManager(engine: makeEngine(), center: center, defaults: defaults)
        defer { withExtendedLifetime(manager) {} }

        XCTAssertEqual(center.removeAllDeliveredCount, 0)
        XCTAssertEqual(center.removeAllPendingCount, 0)
        XCTAssertTrue(center.removedDelivered.isEmpty)
        XCTAssertTrue(center.removedPending.isEmpty)
        XCTAssertEqual(manager.postedIdentifiers, ["left-from-last-run"])
    }

    func testRelaunchClearsPreviousRunNotificationAtNextStartButKeepsNewOne() {
        // 1회차 실행: 집중 완료 알림 게시 후 종료.
        let firstCenter = FakeNotificationCenter()
        var firstEngine: TimerEngine? = makeEngine()
        var first: NotificationManager? = NotificationManager(engine: firstEngine!, center: firstCenter, defaults: defaults)
        firstEngine!.start()
        finishCurrentSession(firstEngine!)
        XCTAssertEqual(firstCenter.added.count, 1)
        guard let previous = firstCenter.added.first else { return }
        firstEngine!.reset()
        first = nil
        firstEngine = nil
        XCTAssertNil(first)

        // 2회차 실행: 실행 시점엔 아무것도 지우지 않는다.
        let engine = makeEngine()
        let center = FakeNotificationCenter()
        let manager = NotificationManager(engine: engine, center: center, defaults: defaults)
        defer { withExtendedLifetime(manager) {} }
        XCTAssertTrue(center.removedDelivered.isEmpty)
        XCTAssertEqual(manager.postedIdentifiers, [previous])

        // 다음 새 세션 시작에 이전 실행의 알림을 delivered·pending 모두 지운다.
        engine.start()
        XCTAssertEqual(center.removedDelivered, [previous])
        XCTAssertEqual(center.removedPending, [previous])
        XCTAssertTrue(manager.postedIdentifiers.isEmpty)

        // 이번 실행의 새 완료 알림은 지워지지 않는다.
        finishCurrentSession(engine)
        guard let fresh = center.added.first else { return XCTFail("새 알림이 게시되지 않았다") }
        XCTAssertFalse(center.removedDelivered.contains(fresh))
        XCTAssertFalse(center.removedPending.contains(fresh))
        XCTAssertEqual(manager.postedIdentifiers, [fresh])
        engine.reset()
    }

    func testLegacySweepRunsOnceOnUserFocusStartOnly() {
        let engine = makeEngine()
        let center = FakeNotificationCenter()
        let manager = NotificationManager(engine: engine, center: center, defaults: defaults)
        defer { withExtendedLifetime(manager) {} }

        engine.start()                       // 정지 → 집중: 일괄 삭제 1회
        XCTAssertEqual(center.removeAllDeliveredCount, 1)
        XCTAssertEqual(center.removeAllPendingCount, 1)

        finishCurrentSession(engine)         // 휴식 자동 시작 + 완료 알림 게시
        XCTAssertEqual(center.removeAllDeliveredCount, 1, "자동 휴식 시작에서 removeAll을 부르면 새 알림과 경합한다")
        finishCurrentSession(engine)
        engine.start()                       // 두 번째 사용자 시작: 다시 하지 않는다
        XCTAssertEqual(center.removeAllDeliveredCount, 1)
        XCTAssertEqual(center.removeAllPendingCount, 1)
        engine.reset()
    }

    func testLegacySweepNeverRunsOnAutomaticBreakStart() {
        let engine = makeEngine()
        let center = FakeNotificationCenter()
        let manager = NotificationManager(engine: engine, center: center, defaults: defaults)
        defer { withExtendedLifetime(manager) {} }

        // 사용자 시작 없이 집중을 건너뛰어 휴식이 자동 시작되는 경로.
        engine.skip()
        XCTAssertTrue(engine.isRunning)
        XCTAssertEqual(center.removeAllDeliveredCount, 0)
        XCTAssertEqual(center.removeAllPendingCount, 0)
        engine.reset()
    }

    func testFullCycleClearsStaleNotificationsWithoutRemovingNewOne() {
        let engine = makeEngine()
        let center = FakeNotificationCenter()
        let manager = NotificationManager(engine: engine, center: center, defaults: defaults)

        // 집중 시작 → 완료: 휴식이 자동 시작되고 "집중 완료" 알림이 게시된다.
        engine.start()
        finishCurrentSession(engine)
        XCTAssertEqual(center.added.count, 1)
        let focusDone = center.added[0]
        XCTAssertFalse(center.removedDelivered.contains(focusDone), "새 완료 알림이 같은 전환에서 지워졌다")
        XCTAssertFalse(center.removedPending.contains(focusDone))

        // 휴식 자연 종료: "휴식 끝" 알림이 "집중 완료"를 대체한다.
        finishCurrentSession(engine)
        XCTAssertEqual(center.added.count, 2)
        let breakOver = center.added[1]
        XCTAssertTrue(center.removedDelivered.contains(focusDone))
        XCTAssertTrue(center.removedPending.contains(focusDone))
        XCTAssertFalse(center.removedDelivered.contains(breakOver))
        XCTAssertFalse(center.removedPending.contains(breakOver))

        // 사용자가 다음 집중을 시작하면 "휴식 끝" 알림을 지운다.
        engine.start()
        XCTAssertTrue(center.removedDelivered.contains(breakOver))
        XCTAssertTrue(center.removedPending.contains(breakOver))
        XCTAssertTrue(manager.postedIdentifiers.isEmpty)

        // 일시정지 → 재개는 아무것도 지우지 않는다.
        let removedBefore = center.removedDelivered.count
        engine.pause()
        engine.start()
        XCTAssertEqual(center.removedDelivered.count, removedBefore)
        engine.reset()
    }

    func testSkippingBreakThenStartingFocusClearsFocusDoneNotification() {
        let engine = makeEngine()
        let center = FakeNotificationCenter()
        let manager = NotificationManager(engine: engine, center: center, defaults: defaults)
        defer { withExtendedLifetime(manager) {} }

        engine.start()
        finishCurrentSession(engine)
        XCTAssertEqual(center.added.count, 1)
        guard let focusDone = center.added.first else { return }

        // 휴식 오버레이의 "바로 집중" 경로: skip() 후 start().
        engine.skip()
        XCTAssertEqual(center.added.count, 1, "스킵은 알림을 게시하지 않는다")
        engine.start()
        XCTAssertTrue(center.removedDelivered.contains(focusDone))
        XCTAssertTrue(center.removedPending.contains(focusDone))
        engine.reset()
    }
}
