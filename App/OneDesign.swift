import SwiftUI

// +ONE design tokens v2.
// Namespaced to avoid collisions with existing player.
enum OneDesign {
    enum Palette {
        static let background = Color(red: 22/255.0, green: 14/255.0, blue: 19/255.0)
        static let surface = Color(red: 37/255.0, green: 19/255.0, blue: 28/255.0)
        static let surfaceRaised = Color(red: 53/255.0, green: 25/255.0, blue: 35/255.0)
        static let surfaceWine = Color(red: 65/255.0, green: 22/255.0, blue: 34/255.0)
        static let burgundy = Color(red: 121/255.0, green: 30/255.0, blue: 48/255.0)
        static let redAmbient = Color(red: 178/255.0, green: 59/255.0, blue: 50/255.0)
        static let border = Color(red: 105/255.0, green: 64/255.0, blue: 74/255.0)
        static let borderStrong = Color(red: 146/255.0, green: 99/255.0, blue: 106/255.0)
        static let brandOrange = Color(red: 244/255.0, green: 123/255.0, blue: 50/255.0)
        static let accent = Color(red: 255/255.0, green: 181/255.0, blue: 109/255.0)
        static let brandCream = Color(red: 244/255.0, green: 202/255.0, blue: 162/255.0)
        static let textPrimary = Color(red: 252/255.0, green: 232/255.0, blue: 212/255.0)
        static let textSecondary = Color(red: 194/255.0, green: 163/255.0, blue: 155/255.0)
        static let textMuted = Color(red: 167/255.0, green: 138/255.0, blue: 135/255.0)
        static let onAccent = Color(red: 22/255.0, green: 14/255.0, blue: 19/255.0)
        static let success = Color(red: 184/255.0, green: 211/255.0, blue: 166/255.0)
        static let error = Color(red: 242/255.0, green: 139/255.0, blue: 134/255.0)
    }
    enum Metrics {
        static let spaceXS: CGFloat = 4
        static let spaceS: CGFloat = 8
        static let spaceM: CGFloat = 12
        static let spaceL: CGFloat = 16
        static let spaceXL: CGFloat = 24
        static let spaceXXL: CGFloat = 32
        static let screenInset: CGFloat = 24
        static let topBarHeight: CGFloat = 64
        static let tabHeight: CGFloat = 64
        static let hitTarget: CGFloat = 44
        static let playButton: CGFloat = 64
        static let secondaryButton: CGFloat = 48
        static let avatar: CGFloat = 40
        static let radiusS: CGFloat = 10
        static let radiusM: CGFloat = 16
        static let radiusL: CGFloat = 24
        static let trackHeight: CGFloat = 5
        static let thumbDiameter: CGFloat = 18
        static let stroke: CGFloat = 1
        static let focusStroke: CGFloat = 2
    }
    enum Effects {
        static let glowOpacity: Double = 0.24
        static let glowRadius: Double = 14
        static let ambientOpacity: Double = 0.18
        static let ambientRadius: Double = 120
        static let pressScale: Double = 0.97
        static let pressDuration: Double = 0.12
        static let transitionDuration: Double = 0.22
        static let lyricScrollDuration: Double = 0.3
    }
    enum TypeRole: Equatable {
        case display
         case screenTitle
         case trackTitle
         case lyricsCurrent
         case lyricsAdjacent
         case lyricsTranslation
         case body
         case control
         case metadata
         case caption
         case time

        var size: CGFloat {
            switch self {
            case .display: return 40
            case .screenTitle: return 32
            case .trackTitle: return 34
            case .lyricsCurrent: return 42
            case .lyricsAdjacent: return 28
            case .lyricsTranslation: return 23
            case .body: return 19
            case .control: return 18
            case .metadata: return 16
            case .caption: return 14
            case .time: return 15
            }
        }
        var weight: Font.Weight {
            switch self {
            case .display: return .bold
            case .screenTitle: return .bold
            case .trackTitle: return .bold
            case .lyricsCurrent: return .bold
            case .lyricsAdjacent: return .medium
            case .lyricsTranslation: return .regular
            case .body: return .regular
            case .control: return .semibold
            case .metadata: return .regular
            case .caption: return .medium
            case .time: return .medium
            }
        }
        var relativeStyle: Font.TextStyle {
            switch self {
            case .display: return .largeTitle
            case .screenTitle: return .title
            case .trackTitle: return .title
            case .lyricsCurrent: return .largeTitle
            case .lyricsAdjacent: return .title2
            case .lyricsTranslation: return .title3
            case .body: return .body
            case .control: return .headline
            case .metadata: return .subheadline
            case .caption: return .caption
            case .time: return .caption
            }
        }
    }
}

private struct OneTypeModifier: ViewModifier {
    let role: OneDesign.TypeRole

    func body(content: Content) -> some View {
        let font = Font.custom("GoogleSans-Regular", size: role.size, relativeTo: role.relativeStyle).weight(role.weight)
        content.font(role == .time ? font.monospacedDigit() : font)
    }
}

extension View {
    func oneType(_ role: OneDesign.TypeRole) -> some View {
        modifier(OneTypeModifier(role: role))
    }
}
