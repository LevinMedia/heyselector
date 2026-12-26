import SwiftUI

/// The single-or-list switch at the top of the crate list and the single view: the same control
/// in the same place on both, so moving between them is one obvious tap. The lit segment is
/// where you are.
struct ViewModeSwitch: View {
    enum Mode { case single, list }

    let mode: Mode
    /// False when there's no song playing from here to show on its own.
    var singleAvailable = true
    /// Its own capsule. Off in a navigation bar, which already puts it on glass.
    var chrome = true
    var onSingle: () -> Void = {}
    var onList: () -> Void = {}

    var body: some View {
        HStack(spacing: 2) {
            segment(.single, symbol: "square.fill", label: "Song", enabled: singleAvailable, action: onSingle)
            segment(.list, symbol: "list.bullet", label: "List", enabled: true, action: onList)
        }
        .padding(chrome ? 3 : 0)
        .background(chrome ? Color.white.opacity(0.08) : .clear, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(chrome ? 0.1 : 0), lineWidth: 0.5))
    }

    private func segment(_ segment: Mode, symbol: String, label: String, enabled: Bool,
                         action: @escaping () -> Void) -> some View {
        let selected = segment == mode
        return Button {
            if !selected { action() }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 38, height: 30)
                .background(selected ? Color.white : .clear, in: Capsule())
                .foregroundStyle(selected ? Color.black : .white.opacity(enabled ? 0.75 : 0.25))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled && !selected)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
