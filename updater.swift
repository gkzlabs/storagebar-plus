// StorageBar+ updater: a lightweight GitHub Releases check (no Sparkle, no third-party code).
// Network is touched only when the user presses "Check for Updates" or runs `--check-update`.
import Foundation

struct UpdateInfo: Equatable {
    let current: String
    let latest: String
    let releaseURL: URL
    let isBrewInstall: Bool

    var hasUpdate: Bool { compareSemver(latest, current) > 0 }
    var brewCommand: String { "brew upgrade --cask storagebar-plus" }
}

enum UpdateCheckError: LocalizedError, Equatable {
    case http(Int)
    case malformed
    case network(String)

    var errorDescription: String? {
        switch self {
        case .http(let code):
            return code == 403 || code == 429 ? "GitHub rate limit (HTTP \(code)) — try again later"
                                               : "GitHub returned HTTP \(code)"
        case .malformed:
            return "Unexpected response from GitHub"
        case .network(let message):
            return message
        }
    }
}

/// Numeric semver compare: `1.10.0` > `1.9.3`, missing components count as 0.
func compareSemver(_ a: String, _ b: String) -> Int {
    let pa = a.split(separator: ".").map { Int($0) ?? 0 }
    let pb = b.split(separator: ".").map { Int($0) ?? 0 }
    for i in 0..<max(pa.count, pb.count) {
        let va = i < pa.count ? pa[i] : 0
        let vb = i < pb.count ? pb[i] : 0
        if va != vb { return va > vb ? 1 : -1 }
    }
    return 0
}

/// True when the running bundle lives in /Applications and a Homebrew Caskroom receipt for the
/// cask exists (so `brew upgrade --cask storagebar-plus` is the right advice).
func isBrewInstall() -> Bool {
    let receipts = ["/opt/homebrew/Caskroom/storagebar-plus", "/usr/local/Caskroom/storagebar-plus"]
    let hasReceipt = receipts.contains { FileManager.default.fileExists(atPath: $0) }
    return hasReceipt && Bundle.main.bundlePath.hasPrefix("/Applications/")
}

/// GitHub "latest release" endpoint. `STORAGEBAR_UPDATE_ENDPOINT` overrides it (offline tests).
func updateEndpoint() -> URL {
    if let override = ProcessInfo.processInfo.environment["STORAGEBAR_UPDATE_ENDPOINT"],
       let url = URL(string: override) {
        return url
    }
    return URL(string: "https://api.github.com/repos/gkzlabs/storagebar-plus/releases/latest")!
}

func currentAppVersion() -> String {
    Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0"
}

/// Asynchronous check. Completion is called on a background queue.
func checkForUpdates(timeout: TimeInterval = 8,
                     completion: @escaping (Result<UpdateInfo, UpdateCheckError>) -> Void) {
    let current = currentAppVersion()
    var request = URLRequest(url: updateEndpoint(), timeoutInterval: timeout)
    request.setValue("StorageBarPlus/\(current)", forHTTPHeaderField: "User-Agent")
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

    URLSession.shared.dataTask(with: request) { data, response, error in
        if let error {
            completion(.failure(.network(error.localizedDescription)))
            return
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            completion(.failure(.http(status)))
            return
        }
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let html = json["html_url"] as? String,
              let releaseURL = URL(string: html) else {
            completion(.failure(.malformed))
            return
        }
        let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        completion(.success(UpdateInfo(current: current, latest: latest,
                                       releaseURL: releaseURL, isBrewInstall: isBrewInstall())))
    }.resume()
}

/// Synchronous wrapper for `--check-update`. Fails after `timeout + 2` seconds.
func checkForUpdatesSync(timeout: TimeInterval = 8) -> Result<UpdateInfo, UpdateCheckError> {
    let semaphore = DispatchSemaphore(value: 0)
    var result: Result<UpdateInfo, UpdateCheckError> = .failure(.network("timed out"))
    checkForUpdates(timeout: timeout) { r in
        result = r
        semaphore.signal()
    }
    if semaphore.wait(timeout: .now() + timeout + 2) == .timedOut {
        return .failure(.network("timed out after \(Int(timeout))s"))
    }
    return result
}

/// `1.4|1.4|up-to-date` (append `|brew` when the install came from the Homebrew cask).
func updateCLILine(_ info: UpdateInfo) -> String {
    let status = info.hasUpdate ? "update-available" : "up-to-date"
    return info.isBrewInstall
        ? "\(info.current)|\(info.latest)|\(status)|brew"
        : "\(info.current)|\(info.latest)|\(status)"
}
