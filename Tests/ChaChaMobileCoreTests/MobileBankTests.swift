import Foundation
@testable import ChaChaMobileCore
import XCTest

final class MobileBankTests: XCTestCase {
    private func check(_ use: (Bank, UserDefaults) throws -> Void) rethrows {
        let suite = "ChaCha.Mobile.Tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try use(Bank(defaults: defaults), defaults)
    }

    func testSMSOnlyDebitsAfterCorrectSingleUseProof() throws {
        try check { bank, defaults in
            let original = bank.activeAccount.balance
            let entry = Entry(title: "Перевод на карту", purpose: "Демо", account: bank.activeAccount.id,
                              destination: "DEMO-CARD", amount: 15_000, currency: "BYN")
            let approval = try bank.beginConfirmation(for: entry)
            let code = try XCTUnwrap(approval.code)
            XCTAssertEqual(approval.method, .sms)
            XCTAssertEqual(bank.activeAccount.balance, original)
            XCTAssertThrowsError(try bank.confirm(approval, with: .demoSignature))
            XCTAssertThrowsError(try bank.confirm(approval, with: .sms(code == "000000" ? "999999" : "000000")))
            XCTAssertEqual(bank.activeAccount.balance, original)
            XCTAssertEqual(try bank.confirm(approval, with: .sms(code)), .executed)
            XCTAssertThrowsError(try bank.confirm(approval, with: .sms(code)))
            XCTAssertEqual(bank.activeAccount.balance, original - 15_000)
            let reloaded = Bank(defaults: defaults)
            XCTAssertEqual(reloaded.activeAccount.balance, original - 15_000)
            XCTAssertTrue(reloaded.journal.first?.action.hasSuffix("SMS") == true)
        }
    }

    func testExpiredAndCancelledApprovalsCannotExecute() throws {
        try check { bank, _ in
            let before = bank.activeAccount.balance
            let start = Date()
            let pending = try XCTUnwrap(bank.entries.first { $0.status == .pending && $0.amount != nil })
            let expired = try bank.beginConfirmation(for: pending, now: start)
            XCTAssertThrowsError(try bank.confirm(expired, with: .demoSignature, now: start.addingTimeInterval(121)))
            let cancelled = try bank.beginConfirmation(for: pending, now: start)
            bank.cancel(cancelled)
            XCTAssertThrowsError(try bank.confirm(cancelled, with: .demoSignature, now: start))
            XCTAssertEqual(bank.activeAccount.balance, before)
            let valid = try bank.beginConfirmation(for: pending, now: start)
            XCTAssertEqual(try bank.confirm(valid, with: .demoSignature, now: start), .executed)
        }
    }

    func testInternalTransferWritesBothSidesAndRejectsSameAccount() throws {
        try check { bank, _ in
            let source = bank.activeAccount
            let other = try XCTUnwrap(bank.accounts.first { $0.currency == source.currency && $0.id != source.id })
            var payment = Entry(title: "Между своими счетами", purpose: "Резерв", account: source.id,
                                destination: source.id, amount: 1_500, currency: source.currency)
            XCTAssertThrowsError(try bank.beginConfirmation(for: payment))
            payment.destination = other.id
            let approval = try bank.beginConfirmation(for: payment)
            XCTAssertEqual(try bank.confirm(approval, with: .demoSignature), .executed)
            XCTAssertEqual(bank.activeAccount.balance, source.balance - 1_500)
            XCTAssertEqual(bank.accounts.first { $0.id == other.id }?.balance, other.balance + 1_500)
            XCTAssertEqual(bank.operations(account: other.id, direction: .income).first?.amount, 1_500)
        }
    }

    func testLegacySnapshotAndRecoveryFromEmptyAccounts() {
        check { _, defaults in
            let raw = #"{"accounts":[{"id":"legacy","name":"Старый счёт","currency":"BYN","balance":300}],"entries":[],"journal":[],"messages":[]}"#
            defaults.set(Data(raw.utf8), forKey: "ChaCha.iOS.bank.v1")
            XCTAssertEqual(Bank(defaults: defaults).activeAccount.id, "legacy")
            defaults.set(Data(raw.replacingOccurrences(of: #"\[\{"id":"legacy"[^\]]*\]"#, with: "[]", options: .regularExpression).utf8),
                         forKey: "ChaCha.iOS.bank.v1")
            XCTAssertEqual(Bank(defaults: defaults).activeAccount.id, "DEMO-BYN-01")
        }
    }

    func testAmountGroupingAndStatementLocalDate() throws {
        XCTAssertNil(cents("1 2"))
        XCTAssertNil(cents("1 50,00"))
        XCTAssertEqual(cents("1 250,5"), 125_050)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 10_800))
        let utc = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-01T22:30:00Z"))
        let entry = Entry(date: utc, title: "Тест", party: "Демо", purpose: "- обычный текст", amount: 123_400, currency: "BYN")
        let csv = StatementCSV.render([entry], calendar: calendar)
        XCTAssertTrue(csv.contains("\"2026-12-02\""))
        XCTAssertTrue(csv.contains("\"-1234,00\""))
        XCTAssertTrue(csv.contains("\"'- обычный текст\""))
    }
}
