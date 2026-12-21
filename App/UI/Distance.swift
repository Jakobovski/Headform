import Foundation

/// Distances shown in both metric and US units, e.g. "30 cm · 12 in".
enum Distance {
    static func label(_ meters: Float) -> String {
        let cm = Int((meters * 100).rounded())
        let inches = Int((meters / 0.0254).rounded())
        return "\(cm) cm · \(inches) in"
    }
}
