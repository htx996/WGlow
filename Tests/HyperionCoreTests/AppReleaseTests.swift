import Testing
import Foundation
@testable import HyperionCore

@Suite("About and release checks")
struct AppReleaseTests {
    private func status(_ tag: String, installed: String = "0.1.34",
                        draft: Bool = false, preview: Bool = false) throws -> AppRelease.Status {
        let response = try JSONSerialization.data(withJSONObject: [
            "tag_name": tag, "draft": draft, "prerelease": preview,
            "html_url": "https://example.org/other"
        ])
        return try AppRelease.evaluate(data: response, status: 200, installed: installed)
    }

    @Test func noDowngrade() throws {
        #expect(try status("v0.1.0") == .ahead(latest: "0.1.0"))
        #expect(try status("v0.1.34") == .current)
        #expect(try status("0.1.34") == .current)
        #expect(try status("v0.10.1", installed: "1.0.0") == .ahead(latest: "0.10.1"))
    }

    @Test func numericComparisonAndTrustedDestination() throws {
        let page = try #require(URL(string: "https://github.com/htx996/WGlow/releases/tag/v0.1.10"))
        #expect(try status("v0.1.10", installed: "0.1.9") == .available(version: "0.1.10", page: page))
        #expect(try status("1.0.0") == .available(version: "1.0.0",
            page: AppRelease.releases.appendingPathComponent("tag/1.0.0")))
    }

    @Test func ignoreUnpublishedAndMalformedReleases() {
        #expect(throws: AppRelease.Failure.invalidResponse) { try status("v1.0.0", draft: true) }
        #expect(throws: AppRelease.Failure.invalidResponse) { try status("v1.0.0", preview: true) }
        for tag in ["", "v1", "v1.2.3-rc.1", "v1..2", "1.2.-1", "v1.2.3/../other", "v1.2.3.4", "v0001.2.3"] {
            #expect(throws: AppRelease.Failure.invalidResponse) { try status(tag) }
        }
        #expect(throws: AppRelease.Failure.missingVersion) { try status("1.2.3", installed: "dev") }
    }

    @Test func failuresAreNotReportedAsCurrent() {
        for (code, failure) in [(429, AppRelease.Failure.rateLimited), (403, .rateLimited),
                                (404, .unavailable), (502, .unavailable), (200, .invalidResponse)] {
            #expect(throws: failure) {
                try AppRelease.evaluate(data: Data(), status: code, installed: "0.1.34")
            }
        }
    }
}
