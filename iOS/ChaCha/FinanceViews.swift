import Charts
import SwiftUI

struct FinanceHero<Content: View>: View {
    let title: String
    let subtitle: String
    let icon: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.title2.bold())
                    Text(subtitle).font(.subheadline).foregroundStyle(Theme.onNavy)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.amber)
                    .frame(width: 44, height: 44)
                    .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 13))
                    .accessibilityHidden(true)
            }
            content
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.white)
        .background(Theme.heroGradient, in: RoundedRectangle(cornerRadius: 24))
    }
}

struct FinanceChartView: View {
    let chart: FinanceChart
    @State private var selectedDay: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(chart.title).font(.headline)
            Text(chart.subtitle).font(.caption).foregroundStyle(.secondary)
            switch chart.kind {
            case "forecast": forecastChart
            case "expenses": expensesChart
            default: movementChart
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private var forecastChart: some View {
        VStack(alignment: .leading, spacing: 8) {
            let ticks = chart.points.filter { $0.series == "По календарю" }.map(\.label)
            let stride = max(1, ticks.count / 4)
            let axis = ticks.enumerated().filter { $0.offset.isMultiple(of: stride) }.map(\.element)
            Chart {
                RuleMark(y: .value("Нулевой остаток", 0))
                    .foregroundStyle(.secondary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                ForEach(chart.points) { point in
                    LineMark(x: .value("Дата", point.label), y: .value("Остаток", point.number),
                             series: .value("Сценарий", point.series))
                        .foregroundStyle(by: .value("Сценарий", point.series))
                }
                if let selectedDay {
                    RuleMark(x: .value("Дата", selectedDay))
                        .foregroundStyle(.secondary.opacity(0.6))
                    ForEach(chart.points.filter { $0.label == selectedDay }) { point in
                        PointMark(x: .value("Дата", point.label), y: .value("Остаток", point.number))
                            .foregroundStyle(by: .value("Сценарий", point.series))
                    }
                }
            }
            .chartForegroundStyleScale(["По календарю": Theme.chartPrimary, "Без ожидаемых поступлений": Theme.chartSecondary])
            .chartXAxis { AxisMarks(values: axis) }
            .chartXSelection(value: $selectedDay)
            .chartLegend(.hidden)
            .frame(height: 180)

            legend("По календарю", color: Theme.chartPrimary)
            legend("Без ожидаемых поступлений", color: Theme.chartSecondary)
            if let selectedDay {
                ForEach(chart.points.filter { $0.label == selectedDay }) { point in
                    LabeledContent("\(point.label) · \(point.series)", value: financeMoney(point.value))
                        .font(.caption)
                }
            }
        }
    }

    private var movementChart: some View {
        VStack(alignment: .leading, spacing: 8) {
            Chart(chart.points) { point in
                BarMark(x: .value("Неделя", point.label), y: .value("Сумма", point.number))
                    .foregroundStyle(by: .value("Поток", point.series))
                    .position(by: .value("Поток", point.series))
                    .cornerRadius(3)
                    .accessibilityLabel(Text("\(point.label), \(point.series)"))
                    .accessibilityValue(Text(financeMoney(point.value)))
            }
            .chartForegroundStyleScale(["Поступления": Theme.chartPrimary, "Списания": Theme.chartSecondary])
            .chartLegend(.hidden)
            .frame(height: 175)
            legend("Поступления", color: Theme.chartPrimary)
            legend("Списания", color: Theme.chartSecondary)
        }
    }

    private var expensesChart: some View {
        Chart(chart.points) { point in
            BarMark(x: .value("Сумма", point.number), y: .value("Категория", point.label))
                .foregroundStyle(Theme.chartPrimary)
                .cornerRadius(4)
                .accessibilityLabel(Text(point.label))
                .accessibilityValue(Text(financeMoney(point.value)))
        }
        .frame(height: CGFloat(max(3, chart.points.count)) * 29)
    }

    private func legend(_ title: String, color: Color) -> some View {
        Label {
            Text(title).foregroundStyle(.secondary)
        } icon: {
            Circle().fill(color).frame(width: 7, height: 7)
        }
        .font(.caption2.weight(.medium))
    }
}

struct FinanceAnalysisView: View {
    @Bindable var bank: Bank
    @Bindable var store: AgentChatStore
    let openHistory: () -> Void
    let openPayroll: () -> Void

    @State private var showChat = false
    @State private var days = 30
    @State private var account: String?
    @State private var overview: FinanceOverview?
    @State private var error: String?
    @State private var loadedKey: Query?

    private struct Query: Equatable {
        let client: Int
        let account: String?
        let days: Int
        let endpoint: String
        let revision: Int
    }

    private var query: Query {
        Query(client: bank.selectedClientId, account: account, days: days,
              endpoint: bank.api.baseURLString, revision: bank.financeRevision)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Раздел анализа", selection: $showChat) {
                Label("Графики", systemImage: "chart.xyaxis.line").tag(false)
                Label("Чат", systemImage: "bubble.left").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if showChat {
                AgentChatView(bank: bank, store: store, openHistory: openHistory,
                              openHome: { showChat = false }, analysisMode: true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        dashboardHeader
                        if loadedKey == query, let overview {
                            reportCards(overview)
                        } else if loadedKey == query, let error {
                            ContentUnavailableView {
                                Label("Анализ недоступен", systemImage: "wifi.exclamationmark")
                            } description: {
                                Text(error)
                            } actions: {
                                Button("Повторить") { Task { await load(query) } }
                            }
                        } else {
                            ProgressView("Получаю данные банка…")
                                .frame(maxWidth: .infinity)
                                .padding(30)
                        }
                    }
                    .padding(16)
                }
                .refreshable { await load(query) }
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Анализ")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: bank.selectedClientId) { _, _ in account = nil }
        .task(id: query) { await load(query) }
    }

    private var dashboardHeader: some View {
        FinanceHero(title: "Деньги бизнеса", subtitle: bank.activeClient.shortTitle, icon: "chart.line.uptrend.xyaxis") {
            if loadedKey == query, let report = overview, !report.accounts.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Доступно на \(financeDay(report.asOf))").font(.caption).foregroundStyle(Theme.onNavy)
                    Text(financeMoney(report.available)).font(.system(.title, design: .rounded, weight: .bold))
                        .monospacedDigit()
                        .minimumScaleFactor(0.65)
                        .lineLimit(1)
                }
            }
            Button {
                openPayroll()
            } label: {
                Label("Зарплата и налоги", systemImage: "person.2").font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .tint(Theme.amber)
        }
    }

    @ViewBuilder private func reportCards(_ report: FinanceOverview) -> some View {
        HStack {
            Menu {
                Picker("Счёт", selection: $account) {
                    Text("Все счета").tag(nil as String?)
                    ForEach(bank.accounts) { row in
                        Text("\(row.name) · …\(row.id.suffix(4))").tag(Optional(row.id))
                    }
                }
            } label: {
                Label(account.map { "Счёт …\($0.suffix(4))" } ?? "Все счета", systemImage: "building.columns")
            }
            Spacer()
            Menu {
                Picker("Период", selection: $days) {
                    Text("7 дней").tag(7)
                    Text("30 дней").tag(30)
                    Text("90 дней").tag(90)
                }
            } label: {
                Label("\(days) дн.", systemImage: "calendar")
            }
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.bordered)

        if let projected = report.projected {
            VStack(alignment: .leading, spacing: 9) {
                Text("До \(financeDay(report.end))").font(.headline)
                financeRow("Ожидаемый остаток", projected)
                financeRow("Без ожидаемых поступлений", report.stressProjected)
                financeRow("После резерва", report.freeAfterReserve)
                if let firstDeficit = report.firstDeficit {
                    Label("Риск кассового разрыва с \(financeDay(firstDeficit))", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .font(.subheadline.weight(.medium))
                }
                ForEach(report.accountRisks, id: \.self) { risk in
                    Text(risk).foregroundStyle(.secondary).font(.caption)
                }
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
        }

        ForEach(report.charts) { FinanceChartView(chart: $0) }
        if !report.events.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Календарь денег").font(.headline)
                ForEach(report.events.indices, id: \.self) { index in
                    let event = report.events[index]
                    HStack(alignment: .top) {
                        Text(financeDay(event.date)).font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary).frame(width: 40, alignment: .leading)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(event.title).font(.subheadline)
                            if let balance = event.balanceAfter {
                                Text("Остаток \(financeMoney(balance))").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        Text(financeMoney(event.amount)).font(.caption.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(event.amount.hasPrefix("-") ? Color.primary : Theme.chartPrimary)
                    }
                    if index != report.events.indices.last { Divider() }
                }
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
        }

        ForEach(report.gaps, id: \.self) { gap in
            Label(gap, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
        }
        Text("Календарь и прогноз используют данные симулятора. Ожидаемые поступления могут сдвигаться.")
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private func financeRow(_ name: String, _ amount: String?) -> some View {
        if let amount {
            LabeledContent(name, value: financeMoney(amount)).font(.subheadline)
        }
    }

    @MainActor private func load(_ request: Query) async {
        do {
            let result = try await bank.api.financeOverview(clientId: request.client, days: request.days, account: request.account)
            guard !Task.isCancelled, request == query else { return }
            overview = result
            error = nil
            loadedKey = request
        } catch {
            guard !Task.isCancelled, request == query else { return }
            overview = nil
            self.error = "\(error.localizedDescription) Проверьте подключение к серверу ноутбука."
            loadedKey = request
        }
    }
}
