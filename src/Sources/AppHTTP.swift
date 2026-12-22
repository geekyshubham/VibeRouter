import Foundation

/// The session for every request the app makes. `URLSession.shared` keeps a disk cache, which
/// stored Authorization headers and token responses in plain text under ~/Library/Caches.
enum AppHTTP {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        return URLSession(configuration: configuration)
    }()

    /// Removes what older versions left on disk.
    static func removeOldCache() {
        URLCache.shared.removeAllCachedResponses()
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let bundleID = Bundle.main.bundleIdentifier else { return }
        let folder = caches.appendingPathComponent(bundleID, isDirectory: true)
        for name in ["Cache.db", "Cache.db-wal", "Cache.db-shm", "fsCachedData"] {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}
