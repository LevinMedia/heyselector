import SwiftUI
import UIKit

/// A blur with no gray tint. iOS's materials layer a tint over the blur; this hides those
/// tint layers and keeps only the blur itself. Fade it in with `.mask` for a progressive blur.
struct ClearBlur: UIViewRepresentable {
    var style: UIBlurEffect.Style = .systemUltraThinMaterialDark

    func makeUIView(context: Context) -> TintFreeBlurView {
        TintFreeBlurView(effect: UIBlurEffect(style: style))
    }

    func updateUIView(_ view: TintFreeBlurView, context: Context) {}
}

final class TintFreeBlurView: UIVisualEffectView {
    override func layoutSubviews() {
        super.layoutSubviews()
        removeTint()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        removeTint()
    }

    /// The blur lives in the backdrop subview; the other subviews are tint and vibrancy overlays.
    /// If iOS changes this structure, the worst case is the tint coming back.
    private func removeTint() {
        for subview in subviews where !String(describing: type(of: subview)).contains("Backdrop") {
            subview.isHidden = true
        }
    }
}
