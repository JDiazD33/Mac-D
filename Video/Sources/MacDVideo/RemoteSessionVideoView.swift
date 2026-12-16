#if os(iOS)
import SwiftUI

public enum RemoteVideoTouchPhase {
    case began, moved, ended, cancelled
}

/// Displays the remote video and the presentation state reported by its session owner.
@MainActor
public struct RemoteSessionVideoView: View {
    private let presentation: RemoteVideoPresentation
    private let deviceName: String?
    private let fillsScreen: Bool
    private let isTyping: Bool
    private let hidesChrome: Bool
    private let onDisconnect: (() -> Void)?
    private let onVideoTap: ((CGPoint) -> Void)?
    private let onVideoTouch: ((RemoteVideoTouchPhase, CGPoint) -> Void)?
    private let onReconnect: () -> Void

    public init(
        presentation: RemoteVideoPresentation,
        deviceName: String? = nil,
        fillsScreen: Bool = false,
        isTyping: Bool = false,
        hidesChrome: Bool = false,
        onDisconnect: (() -> Void)? = nil,
        onVideoTap: ((CGPoint) -> Void)? = nil,
        onVideoTouch: ((RemoteVideoTouchPhase, CGPoint) -> Void)? = nil,
        onReconnect: @escaping () -> Void
    ) {
        self.presentation = presentation
        self.deviceName = deviceName
        self.fillsScreen = fillsScreen
        self.isTyping = isTyping
        self.hidesChrome = hidesChrome
        self.onDisconnect = onDisconnect
        self.onVideoTap = onVideoTap
        self.onVideoTouch = onVideoTouch
        self.onReconnect = onReconnect
    }

    private var compactVideo: Bool { fillsScreen || isTyping }

    public var body: some View {
        let phase = presentation.state.phase
        Group {
            switch phase {
            case .waitingForFirstFrame, .live:
                video(isLive: phase == .live)
            case .idle:
                ContentUnavailableView("Sin conexión", systemImage: "macbook")
            case .interrupted:
                ContentUnavailableView {
                    Label("Conexión interrumpida", systemImage: "wifi.slash")
                } actions: {
                    Button("Volver a conectar", systemImage: "arrow.clockwise", action: onReconnect)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle(deviceName.map { Text(verbatim: $0) } ?? Text("Sesión remota"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(compactVideo ? .hidden : .automatic, for: .navigationBar)
        .toolbar {
            if !compactVideo, let onDisconnect, presentation.state.sessionID != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Desconectar", systemImage: "xmark", action: onDisconnect)
                        .labelStyle(.iconOnly)
                }
            }
        }
    }

    private func video(isLive: Bool) -> some View {
        VStack(alignment: .leading, spacing: compactVideo ? 0 : 8) {
            if !compactVideo {
                status(isLive: isLive)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
            }

            ZStack {
                // Keep the same surface mounted while waiting and after the first presentation.
                SurfaceRepresentable(surface: presentation.surface, onVideoTap: isLive ? onVideoTap : nil,
                                     onVideoTouch: isLive ? onVideoTouch : nil)
                    .id(ObjectIdentifier(presentation))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Pantalla de la Mac")
                    .accessibilityAddTraits(.isImage)
                    .accessibilityHidden(!isLive)
                    .transition(.identity)

                if !isLive {
                    Image(systemName: "macbook")
                        .font(.system(size: 40, weight: .ultraLight))
                        .foregroundStyle(.white.opacity(0.45))
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
            .padding(compactVideo ? 0 : 8)
            .background {
                if !isTyping { RoundedRectangle(cornerRadius: fillsScreen ? 0 : 24).fill(.black) }
            }
        }
        .padding(.horizontal, compactVideo ? 0 : 16)
        .padding(.vertical, compactVideo ? 0 : 12)
        .ignoresSafeArea(.container, edges: fillsScreen && !isTyping ? .all : [])
        .overlay(alignment: .topLeading) {
            if compactVideo && !hidesChrome {
                status(isLive: isLive)
                    .foregroundStyle(.white)
                    .tint(.white)
                    .padding(.horizontal, isLive ? 0 : 10)
                    .padding(.vertical, isLive ? 0 : 6)
                    .background(isLive ? .clear : .black.opacity(0.7), in: .capsule)
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
    }

    private func status(isLive: Bool) -> some View {
        HStack(spacing: 8) {
            if isLive {
                Circle()
                    .fill(.green)
                    .frame(width: 8, height: 8)
                    .frame(width: 18, height: 18)
                    .accessibilityLabel("Conectado")
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
                Text("Esperando imagen…")
                    .font(.subheadline.weight(.medium))
            }
        }
    }
}

private struct SurfaceRepresentable: UIViewRepresentable {
    final class Coordinator {
        let id = UUID()
        var onVideoTap: ((CGPoint) -> Void)?
        var onVideoTouch: ((RemoteVideoTouchPhase, CGPoint) -> Void)?
    }

    let surface: RemoteVideoSurface
    let onVideoTap: ((CGPoint) -> Void)?
    let onVideoTouch: ((RemoteVideoTouchPhase, CGPoint) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> RemoteVideoSurface {
        surface.mountRepresentable(context.coordinator.id)
        return surface
    }

    func updateUIView(_ uiView: RemoteVideoSurface, context: Context) {
        let coordinator = context.coordinator
        let tap: ((CGPoint) -> Void)? = onVideoTap == nil ? nil : { [weak coordinator] location in
            coordinator?.onVideoTap?(location)
        }
        let touch: ((RemoteVideoTouchPhase, CGPoint) -> Void)? = onVideoTouch == nil ? nil : { [weak coordinator] phase, location in
            coordinator?.onVideoTouch?(phase, location)
        }
        uiView.setInputHandlers(tap: tap, touch: touch, for: coordinator.id)
        coordinator.onVideoTap = onVideoTap
        coordinator.onVideoTouch = onVideoTouch
    }

    static func dismantleUIView(_ uiView: RemoteVideoSurface, coordinator: Coordinator) {
        uiView.dismantleRepresentable(coordinator.id)
    }
}
#endif
