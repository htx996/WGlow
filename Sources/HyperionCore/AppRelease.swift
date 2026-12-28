import Foundation

public enum AppRelease {
    public static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    public static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    public static let project = URL(string: "https://github.com/htx996/WGlow")!
    public static let releases = project.appendingPathComponent("releases")
    public static let issues = project.appendingPathComponent("issues")
    private static let endpoint = URL(string: "https://api.github.com/repos/htx996/WGlow/releases/latest")!

    public enum Status: Equatable, Sendable {
        case current
        case ahead(latest: String)
        case available(version: String, page: URL)
    }

    public enum Failure: LocalizedError {
        case missingVersion, unavailable, rateLimited, invalidResponse

        public var errorDescription: String? {
            switch self {
            case .missingVersion: return "无法读取本机版本，请使用安装包中的 WGlow。"
            case .unavailable: return "暂时无法获取正式版，请稍后再试。"
            case .rateLimited: return "GitHub 暂时限制了请求次数，请稍后再试。"
            case .invalidResponse: return "无法识别版本信息，请查看版本记录。"
            }
        }
    }

    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
    }

    // Only stable major.minor.patch tags qualify. Compare integers, not text.
    private static func components(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers = [Int]()
        for part in parts {
            guard let n = Int(part), n >= 0, String(n) == part else { return nil }
            numbers.append(n)
        }
        return numbers
    }

    static func evaluate(data: Data, status: Int, installed: String) throws -> Status {
        guard let local = components(installed) else { throw Failure.missingVersion }
        switch status {
        case 200: break
        case 403, 429: throw Failure.rateLimited
        case 404, 500...599: throw Failure.unavailable
        default: throw Failure.invalidResponse
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: data),
              !release.draft, !release.prerelease else { throw Failure.invalidResponse }
        let tag = release.tag_name
        let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard let remote = components(latest) else { throw Failure.invalidResponse }
        if local == remote { return .current }
        if remote.lexicographicallyPrecedes(local) { return .ahead(latest: latest) }
        // Only open a release page under this repository. Never follow asset URLs from JSON.
        let page = releases.appendingPathComponent("tag").appendingPathComponent(tag)
        return .available(version: latest, page: page)
    }

    public static func check() async throws -> Status {
        guard let version, components(version) != nil else { throw Failure.missingVersion }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("WGlow/\(version)", forHTTPHeaderField: "User-Agent")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 16
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw Failure.invalidResponse }
        return try evaluate(data: data, status: http.statusCode, installed: version)
    }
}
