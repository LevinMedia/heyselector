import SwiftUI

/// A "Hey Selector" request that needs the selector: the same hands-free screen as voice mode,
/// slid up over the song. Swipe it down (or tap the X) to end the request and get back to the
/// song; the keyboard ends it and opens the conversation.
struct SelectorPanel: View {
    let session: VoiceSession
    var onDismiss: () -> Void
    var onOpenChat: () -> Void
    @State private var drag: CGFloat = 0

    var body: some View {
        HandsFreeView(state: session.handsFreeState, spectrum: { session.spectrum() },
                      onTapMeter: { session.interrupt() },
                      onToggleMute: { session.toggleMute() },
                      onType: {
                          onDismiss()
                          onOpenChat()
                      },
                      onEnd: onDismiss)
            .offset(y: max(0, drag))
            .gesture(DragGesture(minimumDistance: 12)
                .onChanged { drag = $0.translation.height }
                .onEnded { value in
                    if value.translation.height > 120 || value.predictedEndTranslation.height > 260 {
                        onDismiss()
                    } else {
                        withAnimation(.snappy(duration: 0.25)) { drag = 0 }
                    }
                })
            .accessibilityAction(named: "End request", onDismiss)
    }
}

