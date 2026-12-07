import Foundation
#if os(Linux)
import CGLib
#else
import CryptoKit
#endif

public enum PromptFuelDigest {
    public static func sha256(_ data: Data) -> String {
#if os(Linux)
        let checksum = data.withUnsafeBytes { bytes in
            g_compute_checksum_for_data(G_CHECKSUM_SHA256, bytes.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count))
        }
        defer { g_free(checksum) }
        return String(cString: checksum!)
#else
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
#endif
    }
}
