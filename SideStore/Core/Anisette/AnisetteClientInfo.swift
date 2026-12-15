import Foundation

enum AnisetteClientInfo {
    /// Normalize only the OS label at the request boundary. Keep saved customizations intact.
    static func forRequest(_ configured: String, fallback: String) -> String {
        let value = configured.isEmpty ? fallback : configured
        return value.components(separatedBy: "<macOS;").joined(separator: "<Mac OS X;")
    }
}
