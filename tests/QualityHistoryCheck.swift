import Foundation

@main
struct QualityHistoryCheck {
    static func main() {
        var history = QualityHistory()
        let gap = QualityHistory.Sample(ping: .nan, variation: -1, incoming: .infinity, outgoing: 2)
        history.observe(gap, at: 0)
        precondition(history.diagnostics == nil)
        for second in 1...61 {
            let sample = QualityHistory.Sample(ping: Double(62 - second), variation: 1.25, incoming: 0.125, outgoing: nil)
            history.observe(sample, at: Double(second))
            history.observe(gap, at: Double(second))
        }
        precondition(history.samples.count == 60)
        precondition(history.diagnostics == """
        OpenTS · latest / peak
        Ping (ms)  1.00 / 60.00  (n=60)
        RTT deviation (ms)  1.25 / 1.25  (n=60)
        Incoming loss (%)  12.50 / 12.50  (n=60)
        """)
        history.observe(gap, at: 62)
        precondition(history.diagnostics?.contains("— / 59.00") == true)
        history.observe(gap, at: 70)
        precondition(history.samples.count == 1 && history.diagnostics == nil)
    }
}
