#if DEBUG && os(iOS)
import SwiftUI

struct PointerPreview: View {
    @State private var position = PointerPosition(x: 0.5, y: 0.5)
    @State private var feedback: String?
    private let videoSize = CGSize(width: 1_280, height: 800)

    var body: some View {
        GeometryReader { container in
            let videoBounds = CGRect(
                x: 0,
                y: 0,
                width: container.size.width,
                height: min(container.size.width * 0.66, 280)
            )
            if let viewport = PointerViewport(videoSize: videoSize, availableRect: videoBounds) {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Prueba del puntero")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)

                    ZStack(alignment: .topLeading) {
                        Color(uiColor: .tertiarySystemFill)
                        HStack(spacing: 0) {
                            Color(white: 0.96)
                            Color(white: 0.12)
                        }
                        .frame(width: viewport.videoRect.width, height: viewport.videoRect.height)
                        .position(x: viewport.videoRect.midX, y: viewport.videoRect.midY)
                        PointerOverlay(position: position, videoSize: videoSize)
                    }
                    .frame(width: videoBounds.width, height: videoBounds.height)
                    .clipShape(.rect(cornerRadius: 16))
                    .accessibilityHidden(true)

                    RemoteTrackpad { event in
                        handle(event, in: viewport.videoRect.size)
                    }

                    if let feedback {
                        Text(feedback)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(24)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
    }

    private func handle(_ event: TrackpadEvent, in viewportSize: CGSize) {
        switch event {
        case .move(let dx, let dy):
            guard let position else { return }
            self.position = PointerPosition(
                x: min(max(position.x + dx / Double(viewportSize.width), 0), 1),
                y: min(max(position.y + dy / Double(viewportSize.height), 0), 1)
            )
        case .click:
            feedback = "Clic simple"
        case .doubleClick:
            feedback = "Doble clic"
        }
    }
}

#Preview("Trackpad y puntero") {
    PointerPreview()
}
#endif
