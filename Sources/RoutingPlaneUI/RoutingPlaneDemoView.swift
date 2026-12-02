import RoutingPlane
import SwiftUI

/// The demo's root view: three tabs, each running one scenario automatically the first time it appears.
public struct RoutingPlaneDemoView: View {
    @State private var model: RoutingPlaneDemoModel
    @State private var screen: RoutingPlaneDemoModel.Screen

    /// - Parameters:
    ///   - bakedIn: the routing table compiled into the app (its cold-start, last-known-good copy).
    ///   - context: the app version and install ID that rollout rules see.
    ///   - initialScreen: the tab to open on.
    public init(bakedIn: RoutingTable, context: ClientContext, initialScreen: RoutingPlaneDemoModel.Screen = .replay) {
        _model = State(initialValue: RoutingPlaneDemoModel(bakedIn: bakedIn, context: context))
        _screen = State(initialValue: initialScreen)
    }

    public var body: some View {
        TabView(selection: $screen) {
            ReplayScreen(model: model)
                .tabItem { Label("30 Nov replay", systemImage: "arrow.triangle.branch") }
                .tag(RoutingPlaneDemoModel.Screen.replay)
            LogScreen(
                title: "Signed table",
                caption: "The app trusts only tables signed by the routing service's key, and only moves to a higher version.",
                lines: model.tableLines,
                isRunning: model.isRunning(.table),
                run: { model.start(.table) },
                startIfNeeded: { model.start(.table, onlyIfEmpty: true) }
            )
            .tabItem { Label("Signed table", systemImage: "checkmark.seal") }
            .tag(RoutingPlaneDemoModel.Screen.table)
            LogScreen(
                title: "Session pinning",
                caption: "A conversation stays on its model when the primary changes, so its prompt cache survives. It moves only when its model leaves the table.",
                lines: model.pinningLines,
                isRunning: model.isRunning(.pinning),
                run: { model.start(.pinning) },
                startIfNeeded: { model.start(.pinning, onlyIfEmpty: true) }
            )
            .tabItem { Label("Pinning", systemImage: "pin") }
            .tag(RoutingPlaneDemoModel.Screen.pinning)
        }
    }
}

private struct ReplayScreen: View {
    let model: RoutingPlaneDemoModel

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Anthropic retired Claude Sonnet 4.5 and Opus 4.8 fast mode on 30 Nov. Same October build, simulated API.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if !model.replaySummary.isEmpty {
                            Text(model.replaySummary)
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                }
                Section("Model IDs compiled into the app") {
                    LinesView(lines: model.hardcodedLines, placeholder: "Running…", detailFont: .caption2.monospaced())
                }
                Section("Same app, routing through the control plane") {
                    LinesView(lines: model.routedLines, placeholder: "Running…", detailFont: .caption2.monospaced())
                }
            }
            .navigationTitle("30 Nov replay")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { RunButton(isRunning: model.isRunning(.replay)) { model.start(.replay) } }
            .onAppear { model.start(.replay, onlyIfEmpty: true) }
        }
    }
}

private struct LogScreen: View {
    let title: String
    let caption: String
    let lines: [DemoLine]
    let isRunning: Bool
    let run: @MainActor () -> Void
    let startIfNeeded: @MainActor () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(caption)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section {
                    LinesView(lines: lines, placeholder: "Running…")
                }
            }
            .navigationTitle(title)
            .toolbar { RunButton(isRunning: isRunning, action: run) }
            .onAppear { startIfNeeded() }
        }
    }
}

private struct RunButton: ToolbarContent {
    let isRunning: Bool
    let action: @MainActor () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button("Run again") { action() }
                .disabled(isRunning)
        }
    }
}

private struct LinesView: View {
    let lines: [DemoLine]
    let placeholder: String
    var detailFont: Font = .caption.monospaced()

    var body: some View {
        if lines.isEmpty {
            Text(placeholder).foregroundStyle(.secondary)
        } else {
            ForEach(lines) { line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: line.tone.symbol)
                        .foregroundStyle(line.tone.color)
                        .accessibilityLabel(line.tone.accessibilityLabel)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(line.title).font(.subheadline.weight(.semibold))
                        Text(line.detail)
                            .font(detailFont)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

private extension DemoLine.Tone {
    var symbol: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .failure: return "xmark.octagon.fill"
        case .skipped: return "arrow.uturn.right.circle.fill"
        case .info: return "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .success: return .green
        case .failure: return .red
        case .skipped: return .orange
        case .info: return .blue
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .success: return "Succeeded"
        case .failure: return "Failed"
        case .skipped: return "Fell back"
        case .info: return "Info"
        }
    }
}
