import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct BillingHTTPReply: Sendable {
    let data: Data
    let status: Int
    let retryAfter: String?
}

enum BillingHTTP {
    static let byteLimit = 4 * 1024 * 1024

    #if !os(Linux)
    final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }()

    static func fetch(_ request: URLRequest) async throws -> BillingHTTPReply {
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else {
                throw SourceFailure.unavailable("Billing service returned an invalid response.")
            }
            let retry = http.value(forHTTPHeaderField: "Retry-After")
            guard http.statusCode == 200 else {
                return BillingHTTPReply(data: Data(), status: http.statusCode, retryAfter: retry)
            }
            guard response.expectedContentLength <= byteLimit else { throw tooLarge }
            var data = Data()
            for try await byte in bytes {
                guard data.count < byteLimit else { throw tooLarge }
                data.append(byte)
            }
            return BillingHTTPReply(data: data, status: http.statusCode, retryAfter: retry)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            if error.code == .timedOut { throw SourceFailure.timeout }
            throw SourceFailure.unavailable("Billing service could not be reached.")
        }
    }

    #else
    static func fetch(_ request: URLRequest) async throws -> BillingHTTPReply {
        try await LinuxBillingHTTP.fetch(request)
    }
    #endif

    static var tooLarge: SourceFailure { .unavailable("Billing report exceeded its size limit.") }

    static func retryDate(_ header: String?, received: Date) -> Date? {
        guard let text = header?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if text.utf8.allSatisfy({ (48...57).contains($0) }) {
            let seconds = Double(text) ?? .infinity
            return min(Date.distantFuture, received.addingTimeInterval(seconds))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        return formatter.date(from: text).map { max($0, received) }
    }
}
