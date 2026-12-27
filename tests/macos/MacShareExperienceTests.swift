import AppKit
import Foundation
import SwiftUI
import XCTest
import QuotaCore
import QuotaDesign
import QuotaSync
@testable import AmmoMac

#if DEBUG
@MainActor
final class MacShareExperienceTests: XCTestCase {
    // MARK: - 1. Received shares overview mapping

    func testReceivedResetCountdownStopsUntilNewObservation() throws {
        let reset = try XCTUnwrap(QuotaRules.date("2026-12-26T02:00:00Z"))
        func window(observed: String) -> ShareWindow {
            ShareWindow(quotaKey: "primary", unit: "percent", currency: nil, availability: "available",
                remainingBps: 5000, amount: nil, limit: nil, quality: "reported", fetchOutcome: "ok",
                observedAt: observed, staleAt: nil, resetsAt: "2026-12-26T02:00:00Z", durationSeconds: 18000)
        }
        let previous = window(observed: "2026-12-26T01:00:00Z")
        XCTAssertNotEqual(previous.title(providerID: "codex"), "primary")
        XCTAssertEqual(previous.resetDescription(now: reset.addingTimeInterval(-60)), L("quota.reset.inMinutes", 1))
        XCTAssertEqual(previous.resetDescription(now: reset), L("quota.reset.waitingForRefresh"))
        XCTAssertNil(window(observed: "2026-12-26T02:00:00Z").resetDescription(now: reset))
    }

    func testEmptyReceivedSharesProduceNoOverviewItems() {
        let model = MacModel.preview(receivedClaims: [], receivedGrants: [], receivedProjections: [:])
        XCTAssertTrue(model.dashboardReceivedShares.isEmpty)
    }

    func testOverviewMapsGrantsProjectionsAndClaimsWithSourceAndReadOnly() throws {
        let endpoint = try XCTUnwrap(URL(string: "https://sync.example.invalid"))
        let activeGrant = ShareGrant(endpoint: endpoint, shareId: "share-active", token: "tok-1")
        let blankLabelGrant = ShareGrant(endpoint: endpoint, shareId: "share-blank-label", token: "tok-2")
        let pendingValuesGrant = ShareGrant(endpoint: endpoint, shareId: "share-waiting", token: "tok-3")
        let pendingClaim = ShareClaim(
            endpoint: endpoint,
            shareId: "share-claim",
            claimId: "claim-1",
            claimToken: "claim-tok",
            verificationCode: "8421-9032"
        )

        let window = ShareWindow(
            quotaKey: "5h",
            unit: "percent",
            currency: nil,
            availability: "available",
            remainingBps: 7500,
            amount: nil,
            limit: nil,
            quality: "reported",
            fetchOutcome: "ok",
            observedAt: "2026-12-26T01:00:00Z",
            staleAt: "2026-12-26T02:00:00Z",
            resetsAt: nil,
            displayName: "5h limit"
        )
        let activeKey = MacModel.receivedShareKey(endpoint: endpoint, shareID: activeGrant.shareId)
        let blankKey = MacModel.receivedShareKey(endpoint: endpoint, shareID: blankLabelGrant.shareId)
        let projections: [String: ShareProjection] = [
            activeKey: ShareProjection(
                shareId: activeGrant.shareId,
                providerId: "codex",
                label: "Alice Studio",
                capturedAt: "2026-12-26T01:00:00Z",
                windows: [window]
            ),
            blankKey: ShareProjection(
                shareId: blankLabelGrant.shareId,
                providerId: "claude",
                label: "   ",
                capturedAt: "2026-12-26T01:00:00Z",
                windows: []
            )
        ]

        let model = MacModel.preview(
            receivedClaims: [pendingClaim],
            receivedGrants: [activeGrant, blankLabelGrant, pendingValuesGrant],
            receivedProjections: projections
        )
        let items = model.dashboardReceivedShares
        XCTAssertEqual(items.count, 4)

        // 1) Active grant with windows
        XCTAssertEqual(items[0].id, activeKey)
        XCTAssertTrue(items[0].isReadOnly)
        XCTAssertEqual(items[0].sourceName, "Alice Studio")
        XCTAssertEqual(items[0].sourceLabel, L("mac.share.fromSource", "Alice Studio"))
        XCTAssertEqual(items[0].readOnlyLabel, L("mac.share.readOnly"))
        if case let .quota(providerID, windows, capturedAt) = items[0].kind {
            XCTAssertEqual(providerID, "codex")
            XCTAssertEqual(windows.count, 1)
            XCTAssertEqual(capturedAt, "2026-12-26T01:00:00Z")
        } else {
            XCTFail("Expected .quota for active grant")
        }

        // 2) Grant with whitespace label and empty windows falls back to endpoint host
        XCTAssertEqual(items[1].id, blankKey)
        XCTAssertTrue(items[1].isReadOnly)
        XCTAssertEqual(items[1].sourceName, "sync.example.invalid")
        XCTAssertEqual(items[1].sourceLabel, L("mac.share.fromSource", "sync.example.invalid"))
        if case let .waitingForValues(providerID) = items[1].kind {
            XCTAssertEqual(providerID, "claude")
        } else {
            XCTFail("Expected .waitingForValues for empty-window projection")
        }

        // 3) Grant without loaded projection yet
        XCTAssertTrue(items[2].isReadOnly)
        XCTAssertEqual(items[2].sourceName, "sync.example.invalid")
        if case let .waitingForValues(providerID) = items[2].kind {
            XCTAssertNil(providerID)
        } else {
            XCTFail("Expected .waitingForValues for missing projection")
        }

        // 4) Pending claim awaiting writer approval
        XCTAssertTrue(items[3].isReadOnly)
        XCTAssertEqual(items[3].sourceName, "sync.example.invalid")
        XCTAssertEqual(items[3].sourceLabel, L("mac.share.fromSource", "sync.example.invalid"))
        if case let .pendingApproval(code) = items[3].kind {
            XCTAssertEqual(code, "8421-9032")
        } else {
            XCTFail("Expected .pendingApproval for pending claim")
        }
    }

    func testReceivedQuotaSectionAndSheetRenderWithoutCrashing() throws {
        _ = NSApplication.shared
        let endpoint = try XCTUnwrap(URL(string: "https://sync.example.invalid"))
        let grant = ShareGrant(endpoint: endpoint, shareId: "s1", token: "t1")
        let claim = ShareClaim(endpoint: endpoint, shareId: "s2", claimId: "c2", claimToken: "ct2", verificationCode: "1122-3344")
        let key = MacModel.receivedShareKey(endpoint: endpoint, shareID: grant.shareId)
        let window = ShareWindow(
            quotaKey: "balance", unit: "money", currency: "USD", availability: "available",
            remainingBps: nil, amount: "18.50", limit: nil, quality: "reported", fetchOutcome: "ok",
            observedAt: "2026-12-26T01:00:00Z", staleAt: "2026-12-26T02:00:00Z", resetsAt: "2026-12-26T03:00:00Z",
            displayName: "Balance"
        )
        let items = ReceivedShareOverviewItem.build(
            grants: [grant],
            projections: [key: ShareProjection(shareId: "s1", providerId: "openrouter", label: "Team", capturedAt: "2026-12-26T01:00:00Z", windows: [window])],
            claims: [claim]
        )
        let qaDir = ProcessInfo.processInfo.environment["AMMO_SHARE_QA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let qaDir { try FileManager.default.createDirectory(at: qaDir, withIntermediateDirectories: true) }

        for scheme in [ColorScheme.light, .dark] {
            let section = ReceivedQuotaSection(
                shares: items,
                now: Date(timeIntervalSince1970: 1_798_248_600),
                refreshing: false,
                onRefresh: {},
                onManage: {}
            )
            .padding(20)
            .frame(width: 680)
            .background(PaperInk(scheme).canvas)
            .foregroundStyle(PaperInk(scheme).ink)
            .environment(\.colorScheme, scheme)

            let hosting = NSHostingView(rootView: section)
            let size = hosting.fittingSize
            XCTAssertGreaterThan(size.width, 0)
            XCTAssertGreaterThan(size.height, 0)
            if let qaDir {
                hosting.frame = NSRect(origin: .zero, size: size)
                hosting.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                let suffix = scheme == .dark ? "dark" : "light"
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: qaDir.appendingPathComponent("received-section-\(suffix).png"))
            }
        }

        let secret = Base64URL.encode(Data(repeating: 0xEF, count: 32))
        let inviteURL = try ShareInvitation(endpoint: endpoint, shareId: "s-invite", secret: secret).encodedURL()
        let sheetModel = MacModel.preview(
            receivedClaims: [claim],
            receivedGrants: [grant],
            receivedProjections: [key: ShareProjection(shareId: "s1", providerId: "openrouter", label: "Team", capturedAt: "2026-12-26T01:00:00Z", windows: [window])]
        )
        XCTAssertTrue(sheetModel.handleIncomingURL(inviteURL))
        let sheetView = MacReceivedSharesView(model: sheetModel)
            .background(PaperInk(.light).canvas)
            .foregroundStyle(PaperInk(.light).ink)
            .environment(\.colorScheme, .light)
        let sheetHost = NSHostingView(rootView: sheetView)
        let sheetSize = sheetHost.fittingSize
        XCTAssertGreaterThan(sheetSize.width, 0)
        XCTAssertGreaterThan(sheetSize.height, 0)
        if let qaDir {
            sheetHost.frame = NSRect(origin: .zero, size: sheetSize)
            sheetHost.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(sheetHost.bitmapImageRepForCachingDisplay(in: sheetHost.bounds))
            sheetHost.cacheDisplay(in: sheetHost.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: qaDir.appendingPathComponent("received-sheet-light.png"))
        }
    }

    // MARK: - 2. Optional recipient name with hostname fallback

    func testRecipientNameFallsBackToTrimmedHostNameWhenBlank() {
        XCTAssertEqual(ShareRecipientName.resolve("", hostName: "Hekmon MacBook Pro"), "Hekmon MacBook Pro")
        XCTAssertEqual(ShareRecipientName.resolve("   \n\t  ", hostName: "  Studio Mac  "), "Studio Mac")
        XCTAssertEqual(ShareRecipientName.resolve("", hostName: nil), "Mac")
        XCTAssertEqual(ShareRecipientName.resolve("", hostName: "   "), "Mac")
    }

    func testRecipientNameTruncatesOverlongHostNameToLimit() {
        let longHost = String(repeating: "M", count: 72)
        let resolved = ShareRecipientName.resolve("", hostName: longHost)
        XCTAssertEqual(resolved?.count, ShareRecipientName.maxLength)
        XCTAssertEqual(resolved, String(repeating: "M", count: 48))
    }

    func testRecipientNameUsesExplicitInputAndRejectsTooLongInput() {
        XCTAssertEqual(ShareRecipientName.resolve("  Work Mac  ", hostName: "Home Mac"), "Work Mac")
        XCTAssertNil(ShareRecipientName.resolve(String(repeating: "x", count: 49), hostName: "Home Mac"))
    }

    func testCanSubmitAllowsBlankRecipientNameWhenLinkPresent() {
        XCTAssertTrue(ShareRecipientName.canSubmit(link: "quotaisland://share#abc", recipientName: "", busy: false))
        XCTAssertTrue(ShareRecipientName.canSubmit(link: "quotaisland://share#abc", recipientName: "   ", busy: false))
        XCTAssertFalse(ShareRecipientName.canSubmit(link: "   ", recipientName: "", busy: false))
        XCTAssertFalse(ShareRecipientName.canSubmit(link: "quotaisland://share#abc", recipientName: "", busy: true))
        XCTAssertFalse(ShareRecipientName.canSubmit(link: "quotaisland://share#abc", recipientName: String(repeating: "a", count: 49), busy: false))
    }

    // MARK: - 3. quotaisland URL parsing and prefill

    func testValidShareDeepLinkParsesAndPrefillsSheet() throws {
        let endpoint = try XCTUnwrap(URL(string: "https://sync.example.invalid"))
        let secret = Base64URL.encode(Data(repeating: 0xAB, count: 32))
        let invite = ShareInvitation(endpoint: endpoint, shareId: "share-123", secret: secret)
        let url = try invite.encodedURL()

        XCTAssertEqual(
            MacShareDeepLink.parse(url),
            .invitation(link: url.absoluteString, endpoint: endpoint, shareID: "share-123")
        )

        let model = MacModel.preview()
        model.receivingMessage = LocalizedStatus("mac.share.claimFailed")
        XCTAssertTrue(model.handleIncomingURL(url))
        XCTAssertTrue(model.showsReceivedSharesSheet)
        XCTAssertEqual(model.pendingShareInviteLink, url.absoluteString)
        XCTAssertTrue(model.receivingMessage.isEmpty)

        // Receiving a second distinct invite updates prefill and bumps revision.
        let previousRevision = model.pendingShareInviteRevision
        let secondInvite = ShareInvitation(endpoint: endpoint, shareId: "share-456", secret: secret)
        let secondURL = try secondInvite.encodedURL()
        XCTAssertTrue(model.handleIncomingURL(secondURL))
        XCTAssertEqual(model.pendingShareInviteLink, secondURL.absoluteString)
        XCTAssertNotEqual(model.pendingShareInviteRevision, previousRevision)

        model.clearPendingShareInvite()
        XCTAssertEqual(model.pendingShareInviteLink, "")
    }

    func testUppercaseShareDeepLinkNormalizesAndParses() throws {
        let endpoint = try XCTUnwrap(URL(string: "https://sync.example.invalid"))
        let secret = Base64URL.encode(Data(repeating: 0xCD, count: 32))
        let invite = ShareInvitation(endpoint: endpoint, shareId: "share-upper", secret: secret)
        let canonical = try invite.encodedURL()
        let upperString = canonical.absoluteString.replacingOccurrences(of: "quotaisland://share", with: "QUOTAISLAND://SHARE")
        let upperURL = try XCTUnwrap(URL(string: upperString))

        XCTAssertEqual(
            MacShareDeepLink.parse(upperURL),
            .invitation(link: canonical.absoluteString, endpoint: endpoint, shareID: "share-upper")
        )
    }

    func testInvalidShareDeepLinkOpensSheetWithErrorAndPrefill() throws {
        let malformed = try XCTUnwrap(URL(string: "quotaisland://share#not-valid-base64"))
        XCTAssertEqual(MacShareDeepLink.parse(malformed), .invalid(link: malformed.absoluteString))

        let model = MacModel.preview()
        XCTAssertTrue(model.handleIncomingURL(malformed))
        XCTAssertTrue(model.showsReceivedSharesSheet)
        XCTAssertEqual(model.pendingShareInviteLink, malformed.absoluteString)
        XCTAssertEqual(model.receivingMessage.text, L("phone.shares.invalidLink"))
    }

    func testNonShareURLIsIgnored() throws {
        let pairURL = try XCTUnwrap(URL(string: "quotaisland://pair#abc"))
        let webURL = try XCTUnwrap(URL(string: "https://example.com/share"))

        XCTAssertEqual(MacShareDeepLink.parse(pairURL), .ignored)
        XCTAssertEqual(MacShareDeepLink.parse(webURL), .ignored)

        let model = MacModel.preview()
        XCTAssertFalse(model.handleIncomingURL(pairURL))
        XCTAssertFalse(model.handleIncomingURL(webURL))
        XCTAssertFalse(model.showsReceivedSharesSheet)
        XCTAssertEqual(model.pendingShareInviteLink, "")
    }
}
#endif
