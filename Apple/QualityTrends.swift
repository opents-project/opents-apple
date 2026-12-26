import SwiftUI

@Observable final class QualityMonitor {
    var history = QualityHistory()
    var quality: ConnectionQuality?

    func observe(_ value: ConnectionQuality?, at date: Date) {
        quality = value
        history.observe(.init(ping: value?.pingMs, variation: value?.deviationMs,
                              incoming: value?.incomingLoss, outgoing: value?.outgoingLoss),
                        at: date.timeIntervalSinceReferenceDate)
    }
}

struct QualityTrends: View {
    let history: QualityHistory
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            metric("Latency", \.ping, .blue)
            metric("RTT deviation", \.variation, .purple)
            metric("Incoming packet loss", \.incoming, .orange, loss: true)
            metric("Outgoing packet loss", \.outgoing, .teal, loss: true)
            Text("Last 60 samples · Each chart scales to its peak")
                .font(.caption).foregroundStyle(.secondary)
            Button {
                guard let report = history.diagnostics else { return }
                #if os(macOS)
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(report, forType: .string)
                #else
                UIPasteboard.general.string = report
                copied = true
                #endif
            } label: {
                if copied {
                    Label("Diagnostics copied", systemImage: "checkmark")
                } else {
                    Label("Copy network diagnostics", systemImage: "doc.on.doc")
                }
            }
            .buttonStyle(.bordered)
            .disabled(!history.samples.contains { $0.ping != nil || $0.variation != nil || $0.incoming != nil || $0.outgoing != nil })
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        }
    }

    private func metric(_ title: LocalizedStringKey, _ field: KeyPath<QualityHistory.Sample, Double?>,
                        _ color: Color, loss: Bool = false) -> some View {
        let values = history.samples.map { $0[keyPath: field] }
        let peak = values.compactMap { $0 }.max()
        func label(_ value: Double?) -> String {
            guard let value else { return "—" }
            if loss { return (value / 100).formatted(.percent.precision(.fractionLength(0...2))) }
            return value.formatted(.number.precision(.fractionLength(0...1))) + " ms"
        }
        return VStack(spacing: 3) {
            LabeledContent(title, value: label(values.last ?? nil))
            if let peak {
                Canvas { context, size in
                    let step = size.width / CGFloat(QualityHistory.capacity - 1)
                    let baseline = size.height - 3
                    var path = Path()
                    var previous: CGPoint?
                    for (i, value) in values.enumerated() {
                        guard let value else { previous = nil; continue }
                        let point = CGPoint(x: size.width - CGFloat(values.count - 1 - i) * step,
                                            y: baseline - (baseline - 3) * CGFloat(peak > 0 ? value / peak : 0))
                        if previous != nil { path.addLine(to: point) } else { path.move(to: point) }
                        if previous == nil || i == values.count - 1 {
                            context.fill(Path(ellipseIn: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)),
                                         with: .color(color))
                        }
                        previous = point
                    }
                    context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.7, lineJoin: .round))
                }
                .padding(.horizontal, 4)
                .frame(height: 32)
                .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel(Text("Peak \(label(peak))"))
            }
        }
    }
}
