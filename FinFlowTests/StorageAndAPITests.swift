import XCTest
import UIKit
@testable import FinFlow

final class StorageAndAPITests: XCTestCase {
    func testStreamingLimitAcceptsExactSizeAndRejectsExcessWithOrWithoutLength() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SmallResponseProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        func request(_ path: String) -> URLRequest { URLRequest(url: URL(string: "https://finflow.example/" + path)!) }
        let (data, _) = try await session.boundedData(for: request("exact"), limit: 8)
        XCTAssertEqual(data.count, 8)
        for path in ["chunked", "declared"] {
            do {
                _ = try await session.boundedData(for: request(path), limit: 8)
                XCTFail("Expected the transfer to exceed the limit")
            } catch HTTPTransferError.tooLarge {}
        }
    }

    func testOnlyOriginalHTTPSOriginCanReceiveRedirectedRequests() throws {
        let origin = URL(string: "https://finflow.example")
        XCTAssertTrue(sameHTTPSOrigin(URL(string: "https://finflow.example:443/next"), as: origin))
        for value in ["http://finflow.example", "https://otro.example", "https://finflow.example:8443",
                      "https://user@finflow.example"] {
            XCTAssertFalse(sameHTTPSOrigin(URL(string: value), as: origin))
        }
        XCTAssertThrowsError(try APIClient.shared.apiURL("//otro.example"))
        XCTAssertThrowsError(try APIClient.shared.apiURL("@otro.example"))
    }

    @MainActor func testReceiptIsDownsampledAndOversizedFilesAreRejected() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 300), format: format)
        try renderer.jpegData(withCompressionQuality: 0.8) { _ in }.write(to: url)
        let thumbnail = try ReceiptReading.thumbnail(at: url)
        XCTAssertEqual(thumbnail.width, 2048)
        XCTAssertEqual(thumbnail.height, 256)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: 10 * 1024 * 1024 + 1)
        try file.close()
        XCTAssertThrowsError(try ReceiptReading.thumbnail(at: url)) { error in
            guard case ReceiptReading.ReadError.tooLarge = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertNil(ReceiptTextParser.parse(Array(repeating: "Tienda", count: 513)))
    }

    func testReceiptUsesAmountDueAndKeepsCents() {
        let draft = ReceiptTextParser.parse([
            "TIENDA", "TOTAL A PAGAR: COP 50.500,13", "TOTAL ARTÍCULOS 4",
            "IVA TOTAL $5.000", "TOTAL PAGO EFECTIVO $60.000"
        ])
        XCTAssertEqual(draft?.title, "TIENDA")
        XCTAssertEqual(draft?.amount, 50_500.13)
        XCTAssertEqual(ReceiptTextParser.parse(["TIENDA", "TOTAL 0,29"])?.amount, 0.29)
    }

    func testReceiptLeavesAmbiguousOrMalformedAmountsBlank() {
        XCTAssertNil(ReceiptTextParser.parse(["TIENDA", "TOTAL ARTÍCULOS 4"])?.amount)
        XCTAssertNil(ReceiptTextParser.parse(["TIENDA", "TOTAL 12.000", "TOTAL 15.000"])?.amount)
        XCTAssertNil(ReceiptTextParser.parse(["TIENDA", "TOTAL $12.34.567"])?.amount)
        XCTAssertNil(ReceiptTextParser.parse(["TIENDA", "TOTAL $-12.000"])?.amount)
    }

    @MainActor func testDrawerHasPriorityOverTheLeftBackEdgeOnly() {
        let bridge = DrawerPanGesture(enabled: true, isOpen: false, drawerWidth: 320,
            changed: { _ in }, ended: { _ in }, cancelled: {})
        let coordinator = DrawerPanGesture.Coordinator(bridge)
        let edge = UIScreenEdgePanGestureRecognizer()
        edge.edges = .left
        XCTAssertTrue(coordinator.gestureRecognizer(coordinator.pan, shouldBeRequiredToFailBy: edge))
        edge.edges = .right
        XCTAssertFalse(coordinator.gestureRecognizer(coordinator.pan, shouldBeRequiredToFailBy: edge))
        coordinator.configuration.enabled = false
        edge.edges = .left
        XCTAssertFalse(coordinator.gestureRecognizer(coordinator.pan, shouldBeRequiredToFailBy: edge))
    }
    func testManualReloadSupersedesAnOlderBackgroundSnapshot() throws {
        var refresh = FinanceRefreshState()
        let oldRead = try XCTUnwrap(refresh.begin(silent: true))
        let afterSave = try XCTUnwrap(refresh.begin(silent: false))
        XCTAssertFalse(refresh.accepts(oldRead))
        XCTAssertFalse(refresh.finish(oldRead))
        XCTAssertTrue(refresh.accepts(afterSave))
        XCTAssertTrue(refresh.finish(afterSave))
    }

    func testBackgroundPollingDoesNotOverlapAnActiveRead() throws {
        var refresh = FinanceRefreshState()
        let first = try XCTUnwrap(refresh.begin(silent: false))
        XCTAssertNil(refresh.begin(silent: true))
        XCTAssertTrue(refresh.accepts(first))
        refresh.finish(first)
        XCTAssertNotNil(refresh.begin(silent: true))
    }

    func testConfirmedMutationRejectsAPreviousSnapshot() throws {
        var refresh = FinanceRefreshState()
        let oldRead = try XCTUnwrap(refresh.begin(silent: true))
        refresh.invalidate()
        XCTAssertFalse(refresh.accepts(oldRead))
        XCTAssertFalse(refresh.finish(oldRead))
        XCTAssertNotNil(refresh.begin(silent: true))
    }

    func testDisplayCurrencyDoesNotChangeOriginalCOP() throws {
        let original = 100_000.0
        XCTAssertEqual(try XCTUnwrap(CurrencyFormatter.convertedAmountFromCOP(original, rate: 0.00025)), 25, accuracy: 0.001)
        XCTAssertEqual(original, 100_000)
        XCTAssertNil(CurrencyFormatter.convertedAmountFromCOP(original, rate: -1))
        XCTAssertNil(CurrencyFormatter.convertedAmountFromCOP(Double.infinity, rate: 0.5))
    }

    func testCalendarDayTransportPreservesLocalDayAtMonthBoundary() throws {
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-01T02:30:00Z"))
        for (zone, expected) in [("America/Bogota", "2026-11-30"), ("Asia/Tokyo", "2026-12-01")] {
            let timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            let day = DateFormatters.calendarDayFormatter(in: timeZone).string(from: instant)
            let request = CreateTransactionRequest(description: "Calendar day", amount: 25000,
                type: "expense", categoryId: 1, date: day, notes: nil)
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
            XCTAssertEqual(wire["date"] as? String, expected, zone)
        }
        XCTAssertEqual(DateFormatters.isoDay.timeZone, TimeZone.current)
        XCTAssertEqual(DateFormatters.isoDay.calendar.identifier, .gregorian)
    }

    func testEncryptedCacheRejectsTampering() throws {
        let clear = Data("private-financial-data".utf8)
        let encrypted = try SecureCache.seal(clear)
        XCTAssertNotEqual(encrypted, clear)
        XCTAssertEqual(try SecureCache.open(encrypted), clear)
        var damaged = encrypted; damaged[damaged.count - 1] ^= 1
        XCTAssertThrowsError(try SecureCache.open(damaged))
    }

    func testOfflineCacheIsolationAndLogoutCleanup() {
        let store = OfflineTransactionStore.shared
        let tx = FinanceTransaction(id: 71, description: "Synthetic", amount: 25000.5, type: "expense", categoryId: 1, date: "2026-11-12", notes: nil, userId: 900001)
        store.saveTransactions([tx], userID: 900001)
        XCTAssertEqual(store.cachedTransactions(userID: 900001).count, 1)
        XCTAssertTrue(store.cachedTransactions(userID: 900002).isEmpty)
        store.clear(userID: 900001)
        XCTAssertTrue(store.cachedTransactions(userID: 900001).isEmpty)
    }

    func testDelayed401CannotDeleteNewSession() {
        let tokenStore = TokenStore.shared
        defer { tokenStore.deleteAll() }
        XCTAssertTrue(tokenStore.save("new-token", account: "token"))
        tokenStore.deleteSession(ifTokenMatches: "old-token")
        XCTAssertEqual(tokenStore.read("token"), "new-token")
        tokenStore.deleteSession(ifTokenMatches: "new-token")
        XCTAssertNil(tokenStore.read("token"))
    }

    func testSharedAPIModelsDecodeForEveryFinancialScreen() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PreviewAPIProtocol.self]
        let client = APIClient(session: URLSession(configuration: configuration))
        let stats: TransactionStats = try await client.request("/transactions/stats")
        XCTAssertEqual(stats.balance, stats.totalIncome - stats.totalExpenses, accuracy: 0.001)
        let transactions: [FinanceTransaction] = try await client.request("/transactions")
        let categories: [FinanceCategory] = try await client.request("/categories")
        let wallets: [FinancialAccount] = try await client.request("/accounts")
        let goals: [FinanceGoal] = try await client.request("/goals")
        let budgets: [BudgetOverview] = try await client.request("/budgets")
        let planned: [PlannedExpense] = try await client.request("/planned-expenses")
        let recurring: [RecurringRule] = try await client.request("/recurring")
        XCTAssertFalse(transactions.isEmpty || categories.isEmpty || wallets.isEmpty || goals.isEmpty || budgets.isEmpty || planned.isEmpty || recurring.isEmpty)
        let response: AdvisorResponse = try await client.request("/ai/chat", method: "POST", body: AdvisorRequest(mensaje: "Consulta de prueba"))
        XCTAssertFalse(response.respuesta.isEmpty)
    }
}

private final class SmallResponseProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let headers = url.lastPathComponent == "declared" ? ["Content-Length": "9"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 1, count: 4))
        client?.urlProtocol(self, didLoad: Data(repeating: 2, count: url.lastPathComponent == "exact" ? 4 : 5))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
