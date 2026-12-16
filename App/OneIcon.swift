import SwiftUI

// Proposed design component. Integrate only after owner approval.
// Add the supplied one-* imagesets to the app's asset catalog.
// Palette namespace supplied by design/02_Design_System/OneDesign.swift v2.
struct OneIcon: View {
    enum State {
        case normal, active, off, disabled

        var color: Color {
            switch self {
            case .normal: return OneDesign.Palette.brandCream
            case .active: return OneDesign.Palette.accent
            case .off: return OneDesign.Palette.textSecondary
            case .disabled: return OneDesign.Palette.textMuted
            }
        }
        var glowOpacity: Double {
            switch self {
            case .normal: return 0.16
            case .active: return 0.48
            case .off, .disabled: return 0
            }
        }
        var glowRadius: CGFloat {
            switch self {
            case .normal: return 3
            case .active: return 6
            case .off, .disabled: return 0
            }
        }
        var opacity: Double { self == .disabled ? 0.55 : 1 }
    }

    let name: String
    var size: CGFloat = 24
    var state: State = .normal
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Image("one-\(name)")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(state.color)
            .shadow(color: OneDesign.Palette.brandOrange.opacity(reduceTransparency ? 0 : state.glowOpacity),
                    radius: state.glowRadius, x: 0, y: 0)
            .opacity(state.opacity)
            .accessibilityHidden(true)
    }
}

// Example integration:
// Button(action: togglePlayback) {
//     OneIcon(name: isPlaying ? "pause" : "play", size: 28, state: .active)
//         .frame(minWidth: 44, minHeight: 44)
// }
// .accessibilityLabel(isPlaying ? "Пауза" : "Воспроизвести")
// Use the true recording state, never a cosmetic fake active microphone.
