import Foundation
import XCTest
import QuotaCore
import QuotaSync
@testable import AmmoMac

final class ReceivedQuotaRowTests: XCTestCase {
    func testMissingDeadlineShowsStaleValues() {
        assertValues(staleAt: nil, status: L("phone.shares.stale"))
    }

    func testUnparseableDeadlineShowsStaleValues() {
        assertValues(staleAt: "not-a-date", status: L("phone.shares.stale"))
    }

    func testExpiredDeadlineShowsStaleValues() {
        assertValues(staleAt: "2026-12-09T11:59:59Z", status: L("phone.shares.stale"))
    }

    func testDeadlineAtCurrentTimeShowsStaleValues() {
        assertValues(staleAt: "2026-12-09T12:00:00Z", status: L("phone.shares.stale"))
    }

    func testFutureDeadlineShowsValuesWithoutStaleLabel() {
        assertValues(staleAt: "2026-12-09T12:00:00.001Z", status: nil)
    }

    private func assertValues(staleAt: String?, status: String?, file: StaticString = #filePath, line: UInt = #line) {
        let now = Date(timeIntervalSince1970: 1_796_817_600)
        for availability in ["available", "unlimited"] {
            let unlimited = availability == "unlimited"
            let window = ShareWindow(quotaKey: "balance", unit: "money", currency: "USD", availability: availability,
                                     remainingBps: nil, amount: unlimited ? nil : "12", limit: nil,
                                     quality: "reported", fetchOutcome: "ok", observedAt: "2026-12-09T11:00:00Z",
                                     staleAt: staleAt, resetsAt: nil)
            let row = ReceivedQuotaRow(window: window, now: now)
            XCTAssertEqual(row.status, status, availability, file: file, line: line)
            XCTAssertEqual(row.values, [unlimited ? L("phone.shares.unlimited") : L("phone.shares.amount", "12", "USD")],
                           availability, file: file, line: line)
        }
    }
}
