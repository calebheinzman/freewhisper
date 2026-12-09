import Foundation

/// A published release, reduced to what the updater needs.
public struct AvailableRelease: Equatable, Sendable {
    public let version: ReleaseVersion
    /// The notarized, stapled `.app` zipped by `make dist`.
    public let zipURL: URL
    public let zipSize: Int?
    /// The GitHub release page, for "see what changed" and as the manual
    /// fallback when an in-place install is not possible.
    public let pageURL: URL
}

public enum UpdateCheckError: LocalizedError, Equatable {
    case badResponse(Int)
    case malformed
    case noZip(ReleaseVersion)

    public var errorDescription: String? {
        switch self {
        case .badResponse(403), .badResponse(429):
            "GitHub is rate-limiting update checks. Try again in a few minutes."
        case .badResponse(let code):
            "GitHub returned HTTP \(code)."
        case .malformed:
            "GitHub's answer didn't look like a FreeWhisper release."
        case .noZip(let v):
            "Release \(v) has no app archive attached."
        }
    }
}

/// Asks GitHub which release is newest. Only ever called because someone
/// pressed a button — there is no background check, see SECURITY.md.
public enum UpdateChecker {
    public static let repository = "calebheinzman/freewhisper"

    static var latestReleaseURL: URL {
        URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    }

    public static func fetchLatest(session: URLSession = UpdateSession.shared) async throws -> AvailableRelease {
        var request = URLRequest(url: latestReleaseURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw UpdateCheckError.badResponse(status) }
        return try parse(data)
    }

    /// `/releases/latest` already excludes drafts and prereleases.
    static func parse(_ data: Data) throws -> AvailableRelease {
        struct Asset: Decodable {
            let name: String
            let size: Int?
            let browser_download_url: URL
        }
        struct Release: Decodable {
            let tag_name: String
            let html_url: URL
            let assets: [Asset]
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: data),
              let version = ReleaseVersion(release.tag_name)
        else { throw UpdateCheckError.malformed }

        // Matched by exact name rather than "the first .zip": the archive name is
        // fixed by the Makefile, and anything else attached later is not the app.
        let expected = "FreeWhisper-\(version).zip"
        guard let zip = release.assets.first(where: { $0.name == expected }),
              zip.browser_download_url.scheme == "https"
        else { throw UpdateCheckError.noZip(version) }

        return AvailableRelease(
            version: version,
            zipURL: zip.browser_download_url,
            zipSize: zip.size,
            pageURL: release.html_url
        )
    }
}

/// The session the updater uses — not ``EgressSession``.
///
/// EgressSession refuses cross-host redirects because it carries recordings and
/// API keys. A release download carries neither, and GitHub serves every asset
/// through a redirect to a different host, so that policy would make updating
/// impossible. What makes a download trustworthy here is the code signature
/// check in ``UpdateInstaller``, not the host it came from. Ephemeral, so no
/// cookies or cache end up on disk.
public enum UpdateSession {
    public static let shared: URLSession = URLSession(configuration: .ephemeral)
}
