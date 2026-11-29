import Foundation

enum HTTPBodyLimit {
    static let small = 64 * 1024
    static let json = 8 * 1024 * 1024
    static let report = 24 * 1024 * 1024
}

enum HTTPTransferError: LocalizedError {
    case tooLarge
    case invalidDestination

    var errorDescription: String? {
        switch self {
        case .tooLarge: return "La respuesta supera el tamaño permitido. Prueba con un período más corto."
        case .invalidDestination: return "El servidor indicó una dirección no permitida."
        }
    }
}

func sameHTTPSOrigin(_ url: URL?, as origin: URL?) -> Bool {
    guard let url, let origin, let host = origin.host,
          origin.scheme?.lowercased() == "https", url.scheme?.lowercased() == "https",
          url.host?.lowercased() == host.lowercased(), url.user == nil, url.password == nil else { return false }
    return (url.port ?? 443) == (origin.port ?? 443)
}

/// A delegate per transfer keeps concurrent calls independent and reuses the session's connections.
/// URLSession delivers response, data and completion in order on its serial delegate queue.
private final class BoundedHTTPTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias ResultStream = AsyncThrowingStream<(Data, HTTPURLResponse), Error>
    private let origin: URL
    private var limit: Int
    private let result: ResultStream.Continuation
    private var bytes = Data()
    private var failure: HTTPTransferError?

    init(origin: URL, limit: Int, result: ResultStream.Continuation) {
        self.origin = origin
        self.limit = limit
        self.result = result
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let allowed = sameHTTPSOrigin(request.url, as: origin)
        if !allowed { failure = .invalidDestination }
        completionHandler(allowed ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            limit = min(limit, HTTPBodyLimit.small)
        }
        if !sameHTTPSOrigin(response.url, as: origin) { failure = .invalidDestination }
        if response.expectedContentLength > Int64(limit) { failure = .tooLarge }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        guard data.count <= limit - bytes.count else {
            failure = .tooLarge
            dataTask.cancel()
            return
        }
        bytes.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let failure { result.finish(throwing: failure) }
        else if let error { result.finish(throwing: error) }
        else if let response = task.response as? HTTPURLResponse {
            result.yield((bytes, response))
            result.finish()
        } else { result.finish(throwing: URLError(.badServerResponse)) }
    }
}

extension URLSession {
    func boundedData(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, sameHTTPSOrigin(url, as: url) else { throw HTTPTransferError.invalidDestination }
        let (stream, continuation) = BoundedHTTPTransfer.ResultStream.makeStream()
        let task = dataTask(with: request)
        task.delegate = BoundedHTTPTransfer(origin: url, limit: limit, result: continuation)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            task.resume()
            var iterator = stream.makeAsyncIterator()
            guard let result = try await iterator.next() else { throw CancellationError() }
            return result
        } onCancel: { task.cancel() }
    }
}

extension CurrencyFormatter {
    private struct RemoteExchangeQuote: Decodable {
        let date: String
        let base: String
        let quote: String
        let rate: Double
    }

    static func fetchVerifiedQuote(_ code: String) async throws -> ExchangeQuote {
        guard let url = URL(string: "https://api.frankfurter.dev/v2/rate/cop/" + code.lowercased()) else {
            throw ExchangeError.invalid
        }
        let (data, response) = try await URLSession.shared.boundedData(for: URLRequest(url: url), limit: HTTPBodyLimit.small)
        guard response.statusCode == 200,
              let remote = try? JSONDecoder().decode(RemoteExchangeQuote.self, from: data),
              remote.base.uppercased() == "COP", remote.quote.uppercased() == code,
              remote.rate.isFinite, remote.rate > 0, remote.rate < 1000,
              let effectiveDate = ISO8601DateFormatter().date(from: remote.date + "T00:00:00Z"),
              abs(effectiveDate.timeIntervalSinceNow) < 14 * 86400
        else { throw ExchangeError.invalid }
        return ExchangeQuote(code: code, rate: remote.rate, date: remote.date,
                             fetchedAt: Date().timeIntervalSince1970)
    }
}
