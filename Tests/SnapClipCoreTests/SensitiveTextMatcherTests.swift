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

    @Test("Thai ID numbers, bank accounts, and Thai password labels are found")
    func findsThaiData() {
        #expect(kinds("1-1017-00230-70-8") == [.nationalID])
        #expect(kinds("1 1017 00230 70 8") == [.nationalID])
        #expect(kinds("เลขบัตรประชาชน 1101700230708") == [.nationalID])
        #expect(kinds("National ID: 1101700230708") == [.nationalID])
        #expect(kinds("เลขประจำตัวประชาชน", "1101700230708") == [.nationalID])
        #expect(kinds("123-4-56789-0") == [.bankAccount])
        #expect(kinds("เลขที่บัญชี 1234567890") == [.bankAccount])
        #expect(kinds("บัญชีธนาคาร", " 123 456 7890 ") == [.bankAccount])
        #expect(kinds("รหัสผ่าน: Hunter22x") == [.secret])
        #expect(kinds("รหัสผ่านคือ Sunny2569!") == [.secret])
        #expect(kinds("พาสเวิร์ด 849201") == [.secret])
    }

    @Test("A labelled number is matched without its label")
    func matchesLabelledRange() throws {
        let line = "เลขที่บัญชี 1234567890 ธนาคาร"
        let match = try #require(SensitiveTextMatcher.matches(in: [line]).first)
        #expect(line[match.range] == "1234567890")
    }

    @Test("A number under an unrelated line needs its own label")
    func labelReachesOnlyTheNextLine() {
        #expect(kinds("เลขที่บัญชี", "ธนาคาร", "1234567890").isEmpty)
        #expect(kinds("บัญชี", "1234567890 คำสั่งซื้อ").isEmpty)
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
        "/usr/local/share/applications/preferences/window.json",
        // Passes the ID check digit, but nothing says it is an ID.
        "1101700230708",
        "timestamp 1735689600000",
        "Order 1234567890123",
        "คำสั่งซื้อ 1234567890",
        "1-1017-00230-70-9",
        "เลขบัตรประชาชน 1101700230709",
        "บัญชีผู้ใช้ 1234567890",
        "ลืมรหัสผ่าน?",
        "รหัสผ่านต้องมีอย่างน้อย 8 ตัวอักษร",
        "2026-12-28 14:35:07"
    ])
    func ignoresOrdinaryText(_ line: String) {
        #expect(kinds(line).isEmpty)
    }
}
