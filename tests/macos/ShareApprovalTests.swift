import AppKit
import SwiftUI
import XCTest
import QuotaCore
import QuotaDesign
import QuotaProviders
@testable import AmmoMac
@testable import QuotaSync

#if DEBUG
@MainActor
final class ShareApprovalTests: XCTestCase {
    private let endpoint = URL(string: "https://sync.example.invalid")!

    func testPendingThenApprovedPersistsBeforeShowingQuotaAndDoesNotRefetchOtherGrants() async throws {
        let claim = ShareClaim(endpoint: endpoint, shareId: "new", claimId: "c", claimToken: "secret", verificationCode: "1234")
        let other = ShareGrant(endpoint: endpoint, shareId: "old", token: "old")
        let grant = ShareGrant(endpoint: endpoint, shareId: "new", token: "token")
        let model = MacModel.preview(receivedClaims: [claim], receivedGrants: [other])
        await model.refreshReceivedShares(approvalsOnly: true, result: { _ in nil },
            projection: { _ in XCTFail(); throw SyncError.unavailable }, persist: { _ in XCTFail() })
        XCTAssertEqual(model.receivedClaims.count, 1)
        await model.refreshReceivedShares(approvalsOnly: true, result: { _ in grant },
            projection: { _ in XCTFail(); throw SyncError.unavailable }, persist: { _ in throw VaultError.locked })
        XCTAssertEqual(model.receivedClaims.count, 1)
        XCTAssertEqual(model.receivedGrants.count, 1)

        var saved = false
        await model.refreshReceivedShares(approvalsOnly: true, result: { _ in grant }, projection: { requested in
            XCTAssertTrue(saved)
            XCTAssertEqual(requested.shareId, "new")
            let window = ShareWindow(quotaKey: "primary", unit: "percent", currency: nil, availability: "available",
                remainingBps: 5000, amount: nil, limit: nil, quality: "reported", fetchOutcome: "ok",
                observedAt: "2026-12-26T01:00:00Z", staleAt: nil, resetsAt: "2026-12-26T02:00:00Z", displayName: "Team limit")
            return ShareProjection(shareId: "new", providerId: "codex", label: "Team",
                capturedAt: "2026-12-26T01:00:00Z", windows: [window])
        }, persist: { data in
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual((record["claims"] as? [Any])?.count, 0)
            XCTAssertEqual((record["grants"] as? [Any])?.count, 2)
            XCTAssertEqual(model.receivedClaims.count, 1)
            saved = true
        })
        XCTAssertTrue(model.receivedClaims.isEmpty)
        XCTAssertEqual(model.receivedGrants.count, 2)
        _ = NSApplication.shared
        let menu = IslandDelegate.receivedMenu(model.dashboardReceivedShares,
            now: try XCTUnwrap(QuotaRules.date("2026-12-26T02:00:00Z")))
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains(L("mac.share.fromSource", "Team") + " · " + L("mac.share.readOnly")))
        XCTAssertTrue(titles.contains { $0.contains("Team limit") && $0.contains(L("quota.reset.waitingForRefresh")) })
        XCTAssertTrue(titles.contains(L("mac.share.waitingValues")))
        XCTAssertTrue(menu.items.allSatisfy { $0.action == nil })
    }

    func testGrantRetriesFirstProjectionWithoutClaimingAgain() async {
        let claim = ShareClaim(endpoint: endpoint, shareId: "s", claimId: "c", claimToken: "secret", verificationCode: "1234")
        let model = MacModel.preview(receivedClaims: [claim])
        let grant = ShareGrant(endpoint: endpoint, shareId: "s", token: "viewer")
        await model.refreshReceivedShares(approvalsOnly: true, result: { _ in grant },
            projection: { _ in throw SyncError.unavailable }, persist: { _ in })
        XCTAssertTrue(model.receivedClaims.isEmpty)
        XCTAssertNil(model.receivedProjection(for: grant))
        await model.refreshReceivedShares(approvalsOnly: true, result: { _ in XCTFail(); return nil },
            projection: { _ in
                ShareProjection(shareId: "s", providerId: "codex", label: "Team",
                    capturedAt: "2026-12-26T01:00:00Z", windows: [])
            }, persist: { _ in XCTFail() })
        XCTAssertEqual(model.receivedProjection(for: grant)?.label, "Team")
        XCTAssertEqual(model.receivingMessage.text, L("mac.share.grantReady"))
    }

    func testPendingMenuDoesNotExposeVerificationCodeOrToken() {
        _ = NSApplication.shared
        let claim = ShareClaim(endpoint: endpoint, shareId: "s", claimId: "c", claimToken: "secret", verificationCode: "1234")
        let model = MacModel.preview(receivedClaims: [claim])
        let titles = IslandDelegate.receivedMenu(model.dashboardReceivedShares, now: Date()).items.map(\.title)
        XCTAssertTrue(titles.contains(L("mac.share.awaitingApproval")))
        XCTAssertFalse(titles.joined().contains("1234"))
        XCTAssertFalse(titles.joined().contains("secret"))
        XCTAssertTrue(IslandDelegate.receivedMenu([], now: Date()).items.isEmpty)
    }

    func testWriterPollApprovalAndRevoke() async throws {
        let credentials = WriterCredentials(endpoint: endpoint, workspaceID: "fixture", deviceID: "fixture",
            epoch: "fixture", token: "synthetic", keyID: "fixture", signingPrivateKey: Data(), snapshotKey: Data())
        let replies = ShareReplies()
        let transport = try SyncTransport(baseURL: endpoint) { request in
            let data = await replies.handle(request)
            return (data, HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let writer = try ShareWriter(credentials: credentials, transport: transport)
        let connection = ProviderConnectionRecord(id: "fixture", kind: .nativeProvider, providerID: "codex",
            accountID: "fixture", accountAlias: "Synthetic", expectedIdentity: String(repeating: "0", count: 64))
        let model = MacModel.preview(shareWriter: writer, connection: connection)
        await model.refreshShares()
        XCTAssertTrue(model.awaitingClaim)
        await model.checkShareApprovals()
        XCTAssertFalse(model.awaitingClaim)
        let claimed = try XCTUnwrap(model.outgoingShares.first)
        XCTAssertEqual(claimed.state, "claimed")
        XCTAssertEqual(claimed.verificationCode, "1234")
        _ = NSApplication.shared
        let host = NSHostingView(rootView: SentShareRow(model: model, share: claimed)
            .buttonStyle(StudioRaisedButtonStyle()).frame(width: 550).padding(16)
            .background(Color(nsColor: .windowBackgroundColor)))
        XCTAssertGreaterThan(host.fittingSize.height, 0)
        if let path = ProcessInfo.processInfo.environment["AMMO_SHARE_QA_DIR"] {
            let directory = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("sent-share.png"))
        }
        await model.approveShare(claimed)
        XCTAssertEqual(model.outgoingShares.first?.state, "approved")
        await model.approveShare(claimed)
        await model.revokeShare(try XCTUnwrap(model.outgoingShares.first))
        XCTAssertTrue(model.outgoingShares.isEmpty)
        let requests = await replies.requests
        XCTAssertEqual(requests, ["GET /v1/shares", "GET /v1/shares", "POST /v1/shares/s/approve",
                                  "GET /v1/shares", "DELETE /v1/shares/s", "GET /v1/shares"])
    }
}

private actor ShareReplies {
    var requests: [String] = []

    func handle(_ request: URLRequest) -> Data {
        requests.append((request.httpMethod ?? "") + " " + (request.url?.path ?? ""))
        let state: String
        switch requests.count {
        case 1: state = "pending"
        case 2: state = "claimed"
        case 3: return Data(#"{"state":"approved"}"#.utf8)
        case 4: state = "approved"
        case 5: return Data(#"{"state":"revoked"}"#.utf8)
        default: state = "revoked"
        }
        return Data("""
        [{"shareId":"s","connectionId":"fixture","providerId":"codex","accountId":"fixture","label":"Synthetic",
          "state":"\(state)","recipientName":"Studio","claimId":"claim","verificationCode":"1234","expiresAt":"2027-01-01T00:00:00Z"}]
        """.utf8)
    }
}
#endif
