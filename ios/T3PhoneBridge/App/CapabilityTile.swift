import SwiftUI

/// Control Center style module. The filled badge carries the state; text appears only for a live
/// value or something to do.
struct CapabilityTile: View {
    enum Level {
        case off, pending, good, bad

        var tint: Color {
            switch self {
            case .off: return Color.white.opacity(0.10)
            case .pending: return T3Palette.amber
            case .good: return T3Palette.emerald
            case .bad: return T3Palette.coral
            }
        }
    }

    let symbol: String
    let title: String
    let level: Level
    var value: String?
    var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                ZStack {
                    Circle().fill(level.tint)
                    if busy {
                        ProgressView().tint(.black)
                    } else {
                        Image(systemName: symbol)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(level == .off ? Color.white.opacity(0.55) : .black.opacity(0.85))
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: 38, height: 38)
                Spacer(minLength: 0)
                if let value {
                    Text(value)
                        .font(.system(.footnote, design: .rounded).weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.top, 2)
                }
            }
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(level == .off ? Color.secondary : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T3Surface.card, in: T3Surface.tile)
        .animation(.smooth(duration: 0.3), value: level)
    }
}

enum T3Surface {
    static let background = Color(red: 0.035, green: 0.04, blue: 0.055)
    static let card = Color.white.opacity(0.07)
    static let control = Color.white.opacity(0.11)
    static let tile = RoundedRectangle(cornerRadius: 24, style: .continuous)
}

/// Full-width pill. Filled white invites; tinted stays quiet until wanted.
struct PrimaryPill: View {
    let title: String
    let symbol: String
    var quiet = false
    var busy = false

    var body: some View {
        HStack(spacing: 9) {
            if busy {
                ProgressView().tint(quiet ? .white : .black)
            } else {
                Image(systemName: symbol)
            }
            Text(title)
        }
        .font(.headline)
        .foregroundStyle(quiet ? T3Palette.coral : .black)
        .frame(maxWidth: .infinity)
        .frame(height: 58)
        .background(quiet ? AnyShapeStyle(T3Palette.coral.opacity(0.16)) : AnyShapeStyle(.white), in: Capsule())
        .contentShape(Capsule())
    }
}
