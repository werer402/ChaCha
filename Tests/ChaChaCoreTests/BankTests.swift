import ChaChaCore
import Foundation
import XCTest

final class BankTests: XCTestCase {
    func testSMSValidatesAndDebitsOnlyOnce() throws {
        let start = Date()
        var bank = Bank(now: start)
        let available = bank.active.accounts[0].available
        let draft = try bank.prepare(.cardTransfer, accountID: "a1", targetID: "c1", amount: 15_000, purpose: "", now: start)
        XCTAssertEqual(bank.active.accounts[0].available, available)
        XCTAssertThrowsError(try bank.challenge(for: draft, method: .signature, now: start))
        let approval = try bank.challenge(for: draft, method: .sms, now: start)
        let code = try XCTUnwrap(approval.demoCode)
        let incorrect = code == "123456" ? "654321" : "123456"
        XCTAssertThrowsError(try bank.confirm(approval, with: .sms(incorrect), now: start))
        XCTAssertEqual(bank.active.accounts[0].available, available)
        XCTAssertEqual(try bank.confirm(approval, with: .sms(code), now: start).status, .accepted)
        XCTAssertEqual(try bank.confirm(approval, with: .sms(code), now: start).status, .accepted)
        XCTAssertEqual(bank.active.accounts[0].available, available - 15_000)
        XCTAssertEqual(bank.audit.map(\.event), ["Подтверждено", "Принято симулятором"])
        bank.refresh(now: start.addingTimeInterval(5))
        XCTAssertEqual(bank.document(draft.id)?.status, .executed)
    }

    func testEditingInvalidatesSignatureAndSwitchClearsApprovals() throws {
        var bank = Bank()
        let draft = try bank.prepare(.payment, accountID: "a1", targetID: "p1", amount: 10_000, purpose: "Упаковка")
        let stale = try bank.challenge(for: draft, method: .signature)
        let edited = try bank.save(draft, amount: 12_500)
        XCTAssertThrowsError(try bank.confirm(stale, with: .demoSignature))
        let correct = try bank.challenge(for: edited, method: .signature)
        try bank.select("sokol")
        XCTAssertNil(bank.document(draft.id))
        XCTAssertThrowsError(try bank.confirm(correct, with: .demoSignature))
        try bank.select("vector")
        XCTAssertThrowsError(try bank.confirm(correct, with: .demoSignature))
        let next = try bank.challenge(for: edited, method: .signature)
        XCTAssertEqual(try bank.confirm(next, with: .demoSignature).amount, 12_500)
    }

    func testFallbackChainsAndDoesNotInterpretCardDigitsAsAmount() throws {
        var bank = Bank()
        let question = "Переведи на бизнес-карту 4242"
        let first = try Agent.respond(Agent.ruleIntent(question, org: bank.active), query: question, bank: &bank, permitsSearch: false)
        XCTAssertTrue(first.clarify)
        XCTAssertNil(first.documentID)
        let clarified = question + " — уточнение: 150,50 BYN"
        let second = try Agent.respond(Agent.ruleIntent(clarified, org: bank.active), query: clarified, bank: &bank, permitsSearch: false)
        let id = try XCTUnwrap(second.documentID)
        XCTAssertEqual(bank.document(id)?.amount, 15_050)
        XCTAssertEqual(bank.document(id)?.status, .draft)
        let yes = try Agent.respond(Agent.ruleIntent("да", org: bank.active), query: "да", bank: &bank, permitsSearch: false)
        XCTAssertNil(yes.documentID)
        XCTAssertTrue(bank.audit.isEmpty)
        let repeatText = "Повтори последний платёж ПакПром"
        let repeated = try Agent.respond(Agent.ruleIntent(repeatText, org: bank.active), query: repeatText, bank: &bank, permitsSearch: false)
        XCTAssertEqual(bank.document(try XCTUnwrap(repeated.documentID))?.amount, 48_000)
    }

    func testModelsRejectExternalEndpoints() throws {
        XCTAssertEqual(try LocalModels.endpoint("http://127.0.0.1:11434/", path: "/api/chat").absoluteString,
                       "http://127.0.0.1:11434/api/chat")
        for invalid in ["https://ollama.com", "http://localhost:11434", "http://127.0.0.1:0",
                        "http://127.0.0.1:11434?proxy=true", "http://127.0.0.1:11434@ollama.com:80"] {
            XCTAssertThrowsError(try LocalModels.endpoint(invalid, path: "/api/chat"), invalid)
        }
    }

    func testInvalidAmountAndInsufficientFunds() throws {
        for amount in ["0", "-1", "2.999", "1.0,2", "10000000.01"] {
            XCTAssertThrowsError(try parseAmount(amount), amount)
        }
        var bank = Bank()
        XCTAssertThrowsError(try bank.prepare(.payment, accountID: "a1", targetID: "p1", amount: 300_000, purpose: "Упаковка")) {
            XCTAssertEqual($0 as? BankError, .insufficient(265_000))
        }
    }

    func testGroupedAmountsAndCardReferencesAreReadWithoutTruncation() throws {
        var bank = Bank()
        let input = "Переведи 1 500,50 BYN на бизнес-карту 4242"
        let loaded = try Agent.respond(Agent.ruleIntent(input, org: bank.active), query: input, bank: &bank, permitsSearch: false)
        XCTAssertEqual(bank.document(try XCTUnwrap(loaded.documentID))?.amount, 150_050)
        for ambiguous in ["Переведи 1 50 BYN на карту 4242", "Переведи 150 BYN на карту 12344242",
                          "Переведи 150 BYN на карту 4242 или 7210"] {
            let rule = try Agent.respond(Agent.ruleIntent(ambiguous, org: bank.active), query: ambiguous, bank: &bank, permitsSearch: false)
            XCTAssertNil(rule.documentID)
        }
        let query = "Переведи 150 BYN на карту 1234 4242"
        let model = try Agent.respond(Intent(op: .card, target: "4242", amount: "150"),
                                      query: query, bank: &bank, permitsSearch: false)
        XCTAssertNil(model.documentID)
    }

    func testNewCommandReplacesPendingClarification() {
        let bank = Bank()
        let pending = "Повтори последний платёж"
        XCTAssertEqual(Agent.mergedQuery("Покажи баланс", pending: pending, org: bank.active), "Покажи баланс")
        XCTAssertTrue(Agent.mergedQuery("ПакПром", pending: pending, org: bank.active).contains(pending))
    }
}
