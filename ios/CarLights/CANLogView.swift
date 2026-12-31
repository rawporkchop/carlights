import SwiftUI

/// Raw CAN log, opened from the ⋯ menu. Every frame goes to a CSV file; the
/// screen shows either every frame or, after a learning period, only the bits
/// that change (like canable_safe_sniffer.py).
struct CANLogView: View {
    @EnvironmentObject private var log: CANLogger
    @EnvironmentObject private var ble: BLEManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if log.phase != .idle {
                    session
                } else {
                    setup
                }
            }
            .background(Color.black)
            .navigationTitle("CAN log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onAppear {
            log.refreshSaved()
            if ble.isDemo, ProcessInfo.processInfo.arguments.contains("-canlog"), log.phase == .idle { log.start() }
        }
    }

    // MARK: Before a log

    private var setup: some View {
        List {
            Section {
                options
            } footer: {
                Text("Every frame is saved to a CSV file (same columns as the Python sniffer). "
                     + "The board only listens to the bus; it never sends anything.")
            }
            Section {
                startButton
            }
            savedSection
        }
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder private var options: some View {
        Picker("Learning time", selection: $log.learnSeconds) {
            ForEach(CANLogger.learnChoices, id: \.self) { Text("\($0) s").tag($0) }
        }
        Picker("Show", selection: $log.show) {
            ForEach(CANLogger.Show.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    private var startButton: some View {
        Button {
            log.start()
        } label: {
            Label("Start logging", systemImage: "record.circle")
                .frame(maxWidth: .infinity)
        }
        .disabled(!canStart)
        .overlay(alignment: .trailing) {
            if !canStart { Text(ble.update != nil ? "Updating" : "Board not connected").font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private var canStart: Bool { ble.isDemo || (ble.synced && ble.canLog && ble.update == nil) }

    @ViewBuilder private var savedSection: some View {
        if !log.savedLogs.isEmpty {
            Section("Saved logs") {
                ForEach(log.savedLogs, id: \.self) { url in
                    ShareLink(item: url) {
                        HStack {
                            Image(systemName: "doc.text")
                            Text(url.deletingPathExtension().lastPathComponent)
                            Spacer()
                            Text(CANLogger.size(url)).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { log.delete(url) }
                    }
                }
            }
        }
    }

    // MARK: During and after a log

    private var session: some View {
        VStack(spacing: 0) {
            header
            frames
            footer
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(phaseText)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(phaseColor)
            HStack(spacing: 14) {
                stat(String(format: "%.0f", log.stats.fps), "frames/s")
                stat("\(log.stats.ids)", "IDs")
                stat("\(log.stats.frames)", "total")
                if log.stats.lost > 0 { stat("\(log.stats.lost)", "lost").foregroundStyle(.orange) }
            }
            .font(.footnote.monospacedDigit())
            Picker("Show", selection: $log.show) {
                ForEach(CANLogger.Show.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.top, 4)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stat(_ value: String, _ label: String) -> some View {
        HStack(spacing: 3) {
            Text(value).foregroundStyle(.primary)
            Text(label).foregroundStyle(.secondary)
        }
    }

    private var phaseText: String {
        switch log.phase {
        case .learning(let s): return "Learning background traffic… \(s) s. Don't touch anything."
        case .watching: return log.show == .changes ? "Watching for changes" : "Showing every frame"
        case .stopped(let note): return note ?? "Stopped"
        case .idle: return ""
        }
    }

    private var phaseColor: Color {
        switch log.phase {
        case .learning: return .yellow
        case .watching: return .green
        default: return .secondary
        }
    }

    private var frames: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(log.lines) { line in
                        Text(line.text)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(line.text.hasPrefix("—") ? Color.green : Color.white.opacity(0.85))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .id(line.id)
                    }
                }
                .padding(.horizontal)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.visible)
            .background(Color.white.opacity(0.04))
            .overlay {
                if log.lines.isEmpty {
                    Text(log.show == .changes ? "Changes appear here once learning is done." : "Waiting for frames…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .onChange(of: log.lines.last?.id) { _, id in
                if let id { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 10) {
            if let file = log.file {
                HStack {
                    Image(systemName: "doc.text")
                    Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if !log.running {
                        ShareLink(item: file) { Image(systemName: "square.and.arrow.up") }
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            if log.running {
                Button(role: .destructive) {
                    log.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .tint(.red)
                .controlSize(.large)
            } else {
                HStack {
                    Button {
                        log.clear()
                    } label: {
                        Label("Saved logs", systemImage: "list.bullet").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    Button {
                        log.start()
                    } label: {
                        Label("New log", systemImage: "record.circle").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!canStart)
                }
                .controlSize(.large)
            }
        }
        .padding()
    }
}
