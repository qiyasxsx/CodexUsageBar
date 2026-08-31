import CryptoKit
import Foundation

/// Stable, non-plaintext owner identity for Desktop-managed ChatGPT accounts.
/// API-key/Bedrock account variants do not expose an equivalent Desktop owner
/// and are intentionally ineligible for automatic management.
enum AccountIdentity {
    static func fingerprint(fromAccount account: [String: Any]) -> String? {
        guard let type = normalized(account["type"] as? String),
              type == "chatgpt",
              let email = normalized(account["email"] as? String),
              email.contains("@"),
              let planType = normalized(account["planType"] as? String)
        else {
            return nil
        }
        let material = Data("account-v2\u{0}\(type)\u{0}\(email)\u{0}\(planType)".utf8)
        let digest = SHA256.hash(data: material).map { String(format: "%02x", $0) }.joined()
        return "account:v2:sha256-\(digest)"
    }

    static func fingerprint(fromAccountRead response: [String: Any]) -> String? {
        guard let account = response["account"] as? [String: Any] else { return nil }
        return fingerprint(fromAccount: account)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
        return normalized.isEmpty ? nil : normalized
    }
}
