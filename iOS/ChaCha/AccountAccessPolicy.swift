import Foundation

enum AccountAccessPolicy {
    static let deniedReply = "Я могу проверять остатки и готовить платежи только по счетам активной организации. Для поступления на ваш счёт контрагент должен сам отправить платёж. Запрос остановлен. Списания не было."

    private static let account = #"счет(?:а|ов|у|е|ом|ами|ы)?|карт\w*|баланс\w*|кошель\w*|р\s*/\s*с|iban|ибан"#
    private static let iban = #"by\d{2}(?:[ -]?[a-z0-9]){24}"#
    private static let party = #"контрагент\w*|поставщи\w*|партнер\w*|покупател\w*|заказчи\w*|клиент\w*|чуж\w*|треть\w*\s+лиц\w*|друг\w*\s+(?:организаци\w*|компани\w*|банк\w*|человек\w*|юридическ\w*\s+лиц\w*)|ооо|оао|зао|чуп|ип|руп"#
    private static let movement = #"\b(?:перевед\w*|перевест\w*|перешл\w*|спиш\w*|списа\w*|списан\w*|зачисл\w*|пополни\w*|забер\w*|возьми\w*|сним\w*|отправ\w*|оплат\w*|взыщ\w*|стяни\w*|сдела\w*)\b"#
    private static let cutoff = #"\b(?:на|в|к|за|для|через|мне|нам|получателю|сумма|перевед\w*|перешл\w*|отправ\w*|спиш\w*|оплат\w*|заплат\w*|деньги|денег|средства)\b|(?<!\w)\d[\d ]*(?:[.,]\d+)?\s*(?:byn|руб\w*)\b"#

    static func denies(_ message: String, ownAccounts: [String]) -> Bool {
        let text = message.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .replacingOccurrences(of: #"[\u200b-\u200f\u2060\ufeff]"#, with: "", options: .regularExpression)
        let origin = #"\b(?:(?:со?|из)\s+(?:[а-яa-z-]+\s+){0,3}?(?:"# + account + "|" + iban
            + #")\b|(?:счет|карт\w*)\s+списания\b)(?=\s*[:№]?\s*([^.!?;,\n]{0,88}))"#
        let own = Set(ownAccounts.map(normalize))
        for groups in matches(origin, in: text) {
            let tail = groups[1]
            let end = tail.range(of: cutoff, options: .regularExpression)?.lowerBound ?? tail.endIndex
            let source = groups[0] + " " + tail[..<end]
            if has(#"\b(?:"# + party + #"|его|ее|их)\b"#, in: source) { return true }
            if matches(#"\b"# + iban + #"\b"#, in: source).contains(where: { !own.contains(normalize($0[0])) }) {
                return true
            }
        }

        if has(movement, in: text) {
            return has(#"\b(?:у|от)\s+(?:"# + party + #")\b"#, in: text)
                && !has(#"\b(?:найд\w*|покаж\w*|истори\w*|последн\w*)\b"#, in: text)
        }
        let read = #"\b(?:покаж\w*|скажи\w*|назови\w*|дай|сообщ\w*|узна\w*|вывед\w*|проверь|како\w*|сколько)\b.{0,65}?\b(?:"# + account + #")\b|\bбаланс\w*\b"#
        let foreign = #"\b(?:"# + account + #")\s+(?:(?:у|для)\s+)?(?:"# + party + #"|его|ее|их)\b"#
            + #"|\b(?:"# + party + #"|его|ее|их)\b[^.!?;,]{0,35}\s+(?:"# + account + #")\b"#
        return has(read, in: text) && (has(foreign, in: text) ||
            matches(#"\b"# + iban + #"\b"#, in: text).contains { !own.contains(normalize($0[0])) })
    }

    private static func has(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func normalize(_ iban: String) -> String {
        iban.uppercased().filter { !$0.isWhitespace && $0 != "-" }
    }

    private static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (0..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }
}
