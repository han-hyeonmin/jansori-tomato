import XCTest
import AppKit
@testable import PomodoroTimer

/// 팝오버 자동 닫힘 결정 로직 테스트.
///
/// 전역 마우스 이벤트(다른 앱 클릭)와 실제 앱 활성화는 `swift test`에서 합성할 수 없어
/// 전역 감시자는 끄고, 알림 경로(앱 비활성화·다른 창 key 획득)와 판정 함수만 검증한다.
@MainActor
final class PopoverOutsideClickWatcherTests: XCTestCase {
    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    private func makeWatcher(_ center: NotificationCenter, onDismiss: @escaping @MainActor () -> Void) -> PopoverOutsideClickWatcher {
        PopoverOutsideClickWatcher(notificationCenter: center, installsGlobalMonitor: false, onDismiss: onDismiss)
    }

    /// queue: .main 옵저버가 확실히 실행되도록 런루프를 한 번 돌린다.
    private func drainMainQueue() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func testResignActiveDismisses() {
        let center = NotificationCenter()
        var dismissed = 0
        let watcher = makeWatcher(center) { dismissed += 1 }
        watcher.start(popoverWindow: makeWindow())

        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        drainMainQueue()
        XCTAssertEqual(dismissed, 1)
    }

    func testOtherWindowBecomingKeyDismissesButPopoverWindowDoesNot() {
        let center = NotificationCenter()
        let popoverWindow = makeWindow()
        let overlay = makeWindow()
        var dismissed = 0
        let watcher = makeWatcher(center) { dismissed += 1 }
        watcher.start(popoverWindow: popoverWindow)

        center.post(name: NSWindow.didBecomeKeyNotification, object: popoverWindow)
        drainMainQueue()
        XCTAssertEqual(dismissed, 0, "팝오버 자신이 key가 될 때 닫으면 안 된다")

        center.post(name: NSWindow.didBecomeKeyNotification, object: overlay)
        drainMainQueue()
        XCTAssertEqual(dismissed, 1, "휴식 오버레이 같은 다른 창이 key가 되면 닫아야 한다")
    }

    func testStopRemovesObservers() {
        let center = NotificationCenter()
        var dismissed = 0
        let watcher = makeWatcher(center) { dismissed += 1 }
        watcher.start(popoverWindow: makeWindow())
        XCTAssertTrue(watcher.isWatching)
        watcher.stop()
        XCTAssertFalse(watcher.isWatching)

        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        center.post(name: NSWindow.didBecomeKeyNotification, object: makeWindow())
        drainMainQueue()
        XCTAssertEqual(dismissed, 0)
    }

    func testShouldDismissDecision() {
        let popoverWindow = makeWindow()
        let other = makeWindow()
        XCTAssertFalse(PopoverOutsideClickWatcher.shouldDismiss(newKeyWindow: nil, popoverWindow: popoverWindow))
        XCTAssertFalse(PopoverOutsideClickWatcher.shouldDismiss(newKeyWindow: popoverWindow, popoverWindow: popoverWindow))
        XCTAssertTrue(PopoverOutsideClickWatcher.shouldDismiss(newKeyWindow: other, popoverWindow: popoverWindow))
        XCTAssertTrue(PopoverOutsideClickWatcher.shouldDismiss(newKeyWindow: other, popoverWindow: nil))
    }
}
