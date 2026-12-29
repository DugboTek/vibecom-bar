import SwiftUI
import VibecomBarCore

struct InsightsView: View {
    private enum Scope: String, CaseIterable {
        case thisMac = "This Mac"
        case linked = "Linked total"
    }

    let model: AppModel
    @State private var scope = Scope.thisMac
    @State private var today = false
    @State private var excludeCache = false
    @State private var dimension = UsageReport.Dimension.project
    @State private var report: UsageReport?
    @State private var expanded: String?
    @State private var limit = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Usage source", selection: $scope) {
                ForEach(Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented)
            if scope == .thisMac { localUsage }
            else { linkedUsage }
        }
        .font(.system(size: 11))
        .onChange(of: dimension) { expanded = nil; limit = 10 }
        .task(id: [today, model.isPopoverShown, scope == .thisMac]) {
            guard scope == .thisMac else { return }
            guard model.isPopoverShown || Snapshot.isRequested else { return }
            report = nil
            expanded = nil
            while !Task.isCancelled {
                let snapshot = await model.ledger.insights(today: today)
                guard !Task.isCancelled else { return }
                report = snapshot
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    @ViewBuilder
    private var localUsage: some View {
        Picker("Period", selection: $today) {
            Text("Today").tag(true)
            Text("Last 7 days").tag(false)
        }.labelsHidden().pickerStyle(.segmented)
        if let report {
            overview(report)
            Picker("Group by", selection: $dimension) {
                ForEach(UsageReport.Dimension.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented)
            let rows = report.rows(dimension, excludeCache: excludeCache)
            let total = report.volume.count(excludeCache)
            if total == 0 {
                Text("No matching tokens in local Claude Code, Codex or Gemini in Pi sessions.")
            } else {
                ForEach(rows.prefix(limit)) { row in
                    breakdown(row, total: total)
                }
                if rows.count > limit {
                    Button("Show more (\(rows.count - limit) remaining)") { limit += 10 }
                }
            }
            Text("Projects combine Git worktrees and subfolders when the repository is available. Other folders stand alone. Unknown means the session omitted that detail.")
                .foregroundStyle(.secondary)
        } else {
            ProgressView("Reading local usage…").controlSize(.small)
        }
    }

    @ViewBuilder
    private var linkedUsage: some View {
        if let standing = model.vibecomStanding {
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    Label("VIBECOM LINKED PROJECTS", systemImage: "icloud")
                        .font(.system(size: 9, weight: .semibold))
                        .tracking(0.3)
                        .foregroundStyle(.secondary)
                    HStack(alignment: .top, spacing: 12) {
                        linkedTotal("LAST 7 DAYS", tokens: standing.weekly.tokens)
                        Divider()
                        linkedTotal("ALL TIME", tokens: standing.allTime.tokens)
                    }
                    .frame(height: 44)
                    Text("Combined telemetry from projects linked to @\(standing.username) across machines. Projects and sessions that were not linked are not included.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Vibecom’s linked summary currently combines machines and doesn’t provide a per-machine split.")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }.padding(10)
            }
        } else {
            Text("Sign in to Vibecom and link projects on each machine to see their combined telemetry here.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func linkedTotal(_ label: String, tokens: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 8, weight: .semibold))
                .tracking(0.25)
                .foregroundStyle(.tertiary)
            Text("\(UsageFormatter.tokens(tokens)) tokens")
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func overview(_ report: UsageReport) -> some View {
        let v = report.volume
        return Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("\(UsageFormatter.tokens(v.count(excludeCache))) tokens")
                        .font(.system(size: 17, weight: .semibold)).monospacedDigit()
                    Spacer()
                    Toggle("Exclude cache reads", isOn: $excludeCache)
                        .toggleStyle(.switch).controlSize(.mini)
                }
                Text("\(UsageFormatter.tokens(v.cached)) cache reads · \(UsageFormatter.tokens(v.fresh - v.output)) other input · \(UsageFormatter.tokens(v.output)) output")
                    .foregroundStyle(.secondary)
                if let tip = report.suggestion {
                    Divider()
                    Label(tip, systemImage: "lightbulb")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.padding(10)
        }
    }

    private func breakdown(_ row: UsageReport.Row, total: Int) -> some View {
        let count = row.volume.count(excludeCache)
        let share = Double(count) / Double(total)
        let open = expanded == row.id
        return VStack(alignment: .leading, spacing: 5) {
            Button {
                expanded = open ? nil : row.id
            } label: {
                VStack(spacing: 4) {
                    HStack(spacing: 5) {
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9)).frame(width: 10)
                        Text(short(row.id)).lineLimit(1).truncationMode(.head).help(row.id)
                        Spacer(minLength: 2)
                        Text(UsageFormatter.tokens(count)).monospacedDigit()
                        Text(UsageFormatter.percent(share)).foregroundStyle(.secondary)
                            .monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                    ProgressView(value: share).progressViewStyle(.linear)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if open {
                Text(row.id).fontWeight(.medium).textSelection(.enabled)
                Text("\(row.volume.total.formatted()) total · \(row.volume.cached.formatted()) cache reads")
                ForEach(row.groups.keys.sorted {
                    row.groups[$0]!.count(excludeCache) > row.groups[$1]!.count(excludeCache)
                }, id: \.self) { group in
                    HStack {
                        Text([UsageReport.Dimension.folder, .model, .effort].filter { $0 != dimension }
                            .map { short(group[$0]) }.joined(separator: " · "))
                        Spacer()
                        Text(UsageFormatter.tokens(row.groups[group]!.count(excludeCache))).monospacedDigit()
                    }.foregroundStyle(.secondary)
                }
                Divider()
            }
        }
    }

    private func short(_ value: String) -> String {
        (value as NSString).abbreviatingWithTildeInPath
    }
}
