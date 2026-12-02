import Foundation

struct FinancePoint: Codable, Identifiable {
    let label: String
    let series: String
    let value: String
    let date: String?

    var id: String { "\(series)-\(date ?? label)" }
    var number: Double { Double(value) ?? 0 }

    var calendarDate: Date? {
        guard let date else { return nil }
        return try? Date.ISO8601FormatStyle().year().month().day().dateSeparator(.dash).parse(date)
    }
}

struct FinanceChart: Codable, Identifiable {
    let kind: String
    let title: String
    let subtitle: String
    let points: [FinancePoint]

    var id: String { kind }
}

struct FinanceAccount: Decodable, Identifiable {
    let account: String
    let balance: String
    let currency: String
    var id: String { account }
}

struct FinanceEvent: Decodable {
    let date: String
    let title: String
    let category: String
    let account: String
    let amount: String
    let kind: String
    let balanceAfter: String?
}

struct FinanceOverview: Decodable {
    let asOf: String
    let end: String
    let historyStart: String
    let historyEnd: String
    let accounts: [FinanceAccount]
    let available: String
    let projected: String?
    let stressProjected: String?
    let expectedIn: String?
    let expectedOut: String?
    let minimum: String?
    let minimumDate: String?
    let firstDeficit: String?
    let reserve: String?
    let freeAfterReserve: String?
    let historicIn: String
    let historicOut: String
    let events: [FinanceEvent]
    let charts: [FinanceChart]
    let gaps: [String]
    let accountRisks: [String]
}

struct PayrollEmployee: Codable, Identifiable {
    let id: Int
    let name: String
    let role: String
    let account: String
    let bank: String
    let bic: String
    let gross: String
    let incomeTax: String
    let employeeContribution: String
    let employerContribution: String
    let net: String
    let status: String?
}

struct PayrollPreview: Codable {
    let period: String
    let account: String
    let currency: String
    let paymentDate: String
    let taxDate: String
    let purpose: String
    let employees: [PayrollEmployee]
    let rates: [String: String]
    let available: String
    let gross: String
    let incomeTax: String
    let employeeContribution: String
    let employerContribution: String
    let net: String
    let taxes: String
    let employerCost: String
    var documentId: Int?
    var paidDocumentId: Int?
}

func financeMoney(_ value: String) -> String {
    guard let decimal = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) else { return "—" }
    return decimal.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "ru_BY"))) + " BYN"
}

func financeDay(_ value: String) -> String {
    let parts = value.split(separator: "-")
    guard parts.count == 3 else { return value }
    return "\(parts[2]).\(parts[1])"
}
