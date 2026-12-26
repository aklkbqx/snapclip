import Foundation
import Testing
@testable import SnapClipCore

@Suite("SensitiveTextMatcher")
struct SensitiveTextMatcherTests {
    private func kinds(_ lines: String...) -> [SensitiveTextKind] {
        SensitiveTextMatcher.matches(in: lines).map(\.kind)
    }

    // Assembled at run time so secret scanners do not flag this file.
    private static let githubToken = "ghp_" + "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8"
    private static let awsKey = "AKIA" + "Q3EXAMPLE7Z9K2MP"

    @Test("Known tokens and credentials are found")
    func findsSecrets() {
        #expect(kinds("token \(Self.githubToken)") == [.secret])
        #expect(kinds(Self.awsKey) == [.secret])
        #expect(kinds("DATABASE_URL=postgres://admin:" + "hunter2pass@db.internal/app") == [.secret])
        #expect(kinds("password: " + "Tr0ub4dor&3x") == [.secret])
        #expect(kinds("-----BEGIN PRIVATE KEY-----", "MIIEvQIBADANBgkqhkiG9w0", "-----END PRIVATE KEY-----").count == 3)
    }

    @Test("Emails, cards, and phone numbers are found")
    func findsPersonalData() {
        #expect(kinds("Contact jane.doe@example.com today") == [.email])
        #expect(kinds("4242 4242 4242 4242") == [.card])
        #expect(kinds("Tel 081-234-5678") == [.phone])
        #expect(kinds("+66 81 234 5678") == [.phone])
    }

    @Test("The matched range covers the value and not its neighbours")
    func matchesExactRange() throws {
        let line = "Contact jane.doe@example.com today"
        let match = try #require(SensitiveTextMatcher.matches(in: [line]).first)
        #expect(line[match.range] == "jane.doe@example.com")
    }

    @Test("Everyday screen text raises no warning", arguments: [
        "Forgot your password?",
        "password: required",
        "4242 4242 4242 4243",
        "Saturday 26 December 2026 14:35",
        "git@github.com:owner/repo.git",
        "icon@2x.png",
        "155530b feat(deploy): harden static-nginx drain",
        "let token = try await session.token()",
        "192.168.100.200",
        "Total 1,234,567.89",
        "/usr/local/share/applications/preferences/window.json"
    ])
    func ignoresOrdinaryText(_ line: String) {
        #expect(kinds(line).isEmpty)
    }
}
