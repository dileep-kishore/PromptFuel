#if os(Linux)
import Foundation
import FoundationNetworking
import CProviderLinux

enum LinuxBillingHTTP {
    private static let endpoints: [String: Set<String>] = [
        "openrouter.ai": ["/api/v1/credits", "/api/v1/key", "/api/v1/activity"],
        "api.openai.com": ["/v1/organization/costs"],
        "api.anthropic.com": ["/api/oauth/profile", "/api/oauth/usage", "/v1/organizations/analytics/cost"],
        "api2.cursor.sh": ["/aiserver.v1.DashboardService/GetMe", "/aiserver.v1.DashboardService/GetSandUsageStatus"]
    ]
    private static let unavailable = SourceFailure.unavailable("Billing service could not be reached.")

    private final class Transfer: @unchecked Sendable {
        let handle: OpaquePointer
        init() throws {
            guard let handle = pf_http_create() else { throw unavailable }
            self.handle = handle
        }
        deinit { pf_http_free(handle) }
    }

    static func fetch(_ request: URLRequest) async throws -> BillingHTTPReply {
        try Task.checkCancellation()
        guard let url = request.url, let host = url.host, url.scheme == "https",
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
              endpoints[host]?.contains(url.path) == true else { throw unavailable }
        let post = host == "api2.cursor.sh"
        guard post ? request.httpMethod == "POST" && request.httpBody == Data("{}".utf8)
                   : request.httpMethod == "GET" && request.httpBody == nil else { throw unavailable }
        let transfer = try Transfer()
        for (key, value) in request.allHTTPHeaderFields ?? [:] {
            guard pf_http_header(transfer.handle, key + ": " + value) != 0 else { throw unavailable }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let code = pf_http_send(transfer.handle, url.absoluteString, post ? "{}" : nil, BillingHTTP.byteLimit)
                    switch code {
                    case PF_HTTP_OK:
                        var length = 0
                        let bytes = pf_http_data(transfer.handle, &length)
                        let data = bytes.map { Data(bytes: $0, count: length) } ?? Data()
                        let retry = String(cString: pf_http_retry(transfer.handle))
                        continuation.resume(returning: .init(data: data, status: pf_http_code(transfer.handle),
                                                              retryAfter: retry.isEmpty ? nil : retry))
                    case PF_HTTP_CANCELLED: continuation.resume(throwing: CancellationError())
                    case PF_HTTP_TIMEOUT: continuation.resume(throwing: SourceFailure.timeout)
                    case PF_HTTP_LIMIT: continuation.resume(throwing: BillingHTTP.tooLarge)
                    default: continuation.resume(throwing: unavailable)
                    }
                }
            }
        } onCancel: { pf_http_cancel(transfer.handle) }
    }
}
#endif
