import Foundation

@MainActor
class UpdateChecker: ObservableObject {
    @Published var updateAvailable = false
    @Published var latestVersion: String? = nil
    @Published var downloadURL: URL? = nil

    private let repo = "isolson/BatteryBar"
    private let checkInterval: TimeInterval = 6 * 3600
    private let networkFailureBackoff: Duration = .seconds(5 * 60)
    private let serverFailureBackoff: Duration = .seconds(15 * 60)
    private let session: URLSession
    private let defaults: UserDefaults
    private let currentVersion: String
    private let clock: () -> ContinuousClock.Instant
    private let cacheKey = "validatedRelease"
    private var cachedRelease: CachedRelease?
    private var nextAllowedAttempt: ContinuousClock.Instant?
    private var isChecking = false

    private struct CachedRelease: Codable {
        let version: String
        let url: URL
        let checkedAt: TimeInterval
    }

    init(
        session: URLSession = .shared,
        defaults: UserDefaults = .standard,
        currentVersion: String? = nil,
        clock: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.session = session
        self.defaults = defaults
        self.clock = clock
        self.currentVersion = currentVersion
            ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0"
        if let data = defaults.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode(CachedRelease.self, from: data),
           versionComponents(cached.version) != nil, isReleaseURL(cached.url, version: cached.version),
           cached.checkedAt.isFinite {
            cachedRelease = cached
            apply(cached)
        }
    }

    func checkIfNeeded() async {
        if let nextAllowedAttempt, clock() < nextAllowedAttempt {
            return
        }
        if let cached = cachedRelease {
            let age = Date().timeIntervalSince1970 - cached.checkedAt
            if age >= 0 && age < checkInterval { return }
        }
        await checkForUpdates()
    }

    func checkForUpdates() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { return }

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            // Silently fail — update check is best-effort, with cooldown to avoid repeated retries.
            recordFailure(backoff: networkFailureBackoff)
            return
        }

        guard let http = response as? HTTPURLResponse else {
            recordFailure(backoff: networkFailureBackoff)
            return
        }
        guard http.statusCode == 200 else {
            recordFailure(backoff: failureBackoff(for: http))
            return
        }

        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tagName = json["tag_name"] as? String,
              let htmlURL = json["html_url"] as? String else {
            recordFailure(backoff: serverFailureBackoff)
            return
        }

        let remote = tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName
        guard versionComponents(remote) != nil,
              let download = URL(string: htmlURL), isReleaseURL(download, version: remote) else {
            recordFailure(backoff: serverFailureBackoff)
            return
        }
        let cached = CachedRelease(version: remote, url: download, checkedAt: Date().timeIntervalSince1970)
        cachedRelease = cached
        nextAllowedAttempt = nil
        if let encoded = try? JSONEncoder().encode(cached) { defaults.set(encoded, forKey: cacheKey) }
        apply(cached)
    }

    private func recordFailure(backoff: Duration) {
        nextAllowedAttempt = clock().advanced(by: backoff)
    }

    private func failureBackoff(for response: HTTPURLResponse) -> Duration {
        if response.statusCode == 429 || response.statusCode == 403 {
            if let retryAfter = response.value(forHTTPHeaderField: "Retry-After"),
               let seconds = TimeInterval(retryAfter.trimmingCharacters(in: .whitespaces)),
               seconds.isFinite, seconds > 0 {
                let clamped = min(max(seconds, 60), checkInterval)
                return .seconds(clamped)
            }
            if let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset"),
               let resetEpoch = TimeInterval(reset.trimmingCharacters(in: .whitespaces)),
               resetEpoch.isFinite {
                let delta = resetEpoch - Date().timeIntervalSince1970
                if delta > 0 {
                    return .seconds(min(max(delta, 60), checkInterval))
                }
            }
        }
        return serverFailureBackoff
    }

    private func apply(_ release: CachedRelease) {
        updateAvailable = isNewer(remote: release.version, local: currentVersion)
        latestVersion = updateAvailable ? release.version : nil
        downloadURL = updateAvailable ? release.url : nil
    }

    private func isReleaseURL(_ url: URL, version: String) -> Bool {
        let prefix = "https://github.com/\(repo)/releases/tag/"
        return url.absoluteString == prefix + "v" + version || url.absoluteString == prefix + version
    }

    private func versionComponents(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return nil }
        let values = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
            return Int(part)
        }
        return values.count == parts.count ? values : nil
    }

    private func isNewer(remote: String, local: String) -> Bool {
        guard let r = versionComponents(remote), let l = versionComponents(local) else { return false }
        let count = max(r.count, l.count)
        for i in 0..<count {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv > lv { return true }
            if rv < lv { return false }
        }
        return false
    }
}
