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
final class ShareInviteExpiryTests: XCTestCase {
    func testCreatePublishesDeadlineWhileListIsStillPending() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://quota.example.invalid"))
        let credentials = WriterCredentials(endpoint: endpoint, workspaceID: "fixture", deviceID: "fixture",
            epoch: "fixture", token: "synthetic", keyID: "fixture", signingPrivateKey: Data(), snapshotKey: Data())
        let listStarted = expectation(description: "Post-create GET has started")
        let (releaseList, release) = AsyncStream<Void>.makeStream()
        let transport = try SyncTransport(baseURL: endpoint) { request in
            XCTAssertEqual(request.url?.path, "/v1/shares")
            let data: Data
            if request.httpMethod == "POST" {
                data = Data(#"{"shareId":"share-fixture","expiresAt":"2027-01-01T06:10:00.000Z"}"#.utf8)
            } else {
                XCTAssertEqual(request.httpMethod, "GET")
                listStarted.fulfill()
                for await _ in releaseList { break }
                data = Data("[]".utf8)
            }
            return (data, HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let writer = try ShareWriter(credentials: credentials, transport: transport)
        let connection = ProviderConnectionRecord(id: "fixture", kind: .nativeProvider, providerID: "codex",
            accountID: "fixture", accountAlias: "Synthetic", expectedIdentity: String(repeating: "0", count: 64))
        let model = MacModel.preview(shareWriter: writer, connection: connection)
        let creation = Task { await model.createShare(connectionID: connection.id) }
        defer { release.finish(); creation.cancel() }
        let listed = await XCTWaiter.fulfillment(of: [listStarted], timeout: 5)
        XCTAssertEqual(listed, .completed)

        XCTAssertTrue(model.shareBusy)
        XCTAssertTrue(model.shares.isEmpty)
        let invite = try XCTUnwrap(model.shareInvitation)
        XCTAssertEqual(invite.expiresAt, QuotaRules.date("2027-01-01T06:10:00Z"))
        let link = try ShareInvitation.parse(XCTUnwrap(URL(string: invite.link)))
        XCTAssertEqual(link.endpoint, endpoint)
        XCTAssertEqual(link.shareId, "share-fixture")
        XCTAssertNotNil(pairingQRCode(invite.link))
        let locale = Locale(identifier: "en_GB")
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Singapore"))
        let start = try XCTUnwrap(QuotaRules.date("2027-01-01T06:00:05Z"))
        func text(at now: Date, zone: TimeZone) -> String {
            MacShareInviteView.expiryText(expiresAt: invite.expiresAt, now: now, locale: locale, timeZone: zone)
        }
        XCTAssertEqual(text(at: start, zone: zone), L("mac.share.inviteExpires", "14:10", "9:55"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        XCTAssertEqual(text(at: start, zone: tokyo), L("mac.share.inviteExpires", "15:10", "9:55"))
        XCTAssertEqual(text(at: start.addingTimeInterval(135), zone: zone), L("mac.share.inviteExpires", "14:10", "7:40"))
        XCTAssertEqual(text(at: invite.expiresAt.addingTimeInterval(-0.001), zone: zone), L("mac.share.inviteExpires", "14:10", "0:01"))
        XCTAssertEqual(text(at: invite.expiresAt, zone: zone), L("mac.share.state.expired"))
        XCTAssertEqual(text(at: invite.expiresAt.addingTimeInterval(3600), zone: zone), L("mac.share.state.expired"))

        if let path = ProcessInfo.processInfo.environment["AMMO_INVITE_QA_DIR"] {
            try await renderTimeline(link: invite.link, start: start, expiry: invite.expiresAt,
                                     locale: locale, zone: zone, output: URL(fileURLWithPath: path))
        }
        XCTAssertTrue(model.shareBusy, "The list must remain suspended through expiry")
        release.finish()
        await creation.value
        XCTAssertTrue(model.shares.isEmpty)
        XCTAssertEqual(model.shareInvitation?.expiresAt, invite.expiresAt)
        model.clearShareInvitation()
        XCTAssertNil(model.shareInvitation)
    }

    private func renderTimeline(link: String, start: Date, expiry: Date, locale: Locale, zone: TimeZone, output: URL) async throws {
        _ = NSApplication.shared
        let expiredTick = expectation(description: "Clock reread automatically while the list is suspended")
        expiredTick.assertForOverFulfill = false
        var now = start
        let view = MacShareInviteView(link: link, expiresAt: expiry, now: {
            if now == expiry { expiredTick.fulfill() }
            return now
        })
        .buttonStyle(StudioRaisedButtonStyle())
        .environment(\.locale, locale)
        .environment(\.timeZone, zone)
        .padding(16)
        .frame(width: 592, height: 174, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 592, height: 174)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.appearance = NSAppearance(named: .aqua)
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        func capture(_ name: String) throws {
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(name))
        }
        try capture("140005.png")
        now = expiry
        let ticked = await XCTWaiter.fulfillment(of: [expiredTick], timeout: 5)
        XCTAssertEqual(ticked, .completed)
        try capture("141000.png")
    }
}
#endif
