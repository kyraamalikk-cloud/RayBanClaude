import SwiftUI

/// Demo mode for screenshots (simulator without camera, PC and glasses).
/// Start with the arguments `-demo`, optionally `-demoConfirm` or `-demoSettings`.
enum DemoMode {
    private static let arguments = ProcessInfo.processInfo.arguments

    static var isActive: Bool { arguments.contains("-demo") }
    static var showSettings: Bool { isActive && arguments.contains("-demoSettings") }
    static var showConfirmation: Bool { isActive && arguments.contains("-demoConfirm") }
}

/// Mocked-up camera image for the small preview: rating plate of a gas boiler with an error code
struct DemoSceneView: View {
    var body: some View {
        ZStack {
            Color(white: 0.2)
            VStack(alignment: .leading, spacing: 3) {
                Text("THERMAVIA")
                    .font(.system(.caption2, design: .rounded, weight: .heavy))
                Rectangle()
                    .fill(Color.black.opacity(0.3))
                    .frame(height: 1)
                Text("2014")
                    .font(.system(.caption2, design: .monospaced))
                Text("F28")
                    .font(.system(.caption2, design: .monospaced, weight: .bold))
                    .foregroundStyle(Color.red)
            }
            .foregroundStyle(Color(white: 0.12))
            .padding(6)
            .background(Color(white: 0.78), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .padding(6)
        }
        .accessibilityHidden(true)
    }
}
