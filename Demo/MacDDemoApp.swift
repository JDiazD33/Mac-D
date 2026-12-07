import MacDPointer
import MacDVideo
import SwiftUI

@main
struct MacDDemoApp: App {
    var body: some Scene {
        WindowGroup {
            DemoView()
        }
    }
}

private struct DemoView: View {
    private enum Preview: Hashable {
        case local
        case waiting
        case interrupted
    }

    @State private var preview = Preview.local
    @State private var presentation = RemoteVideoPresentation()

    var body: some View {
        NavigationStack {
            Group {
                if preview == .local {
                    LocalPointerDemo()
                        .navigationTitle("Prueba local")
                        .navigationBarTitleDisplayMode(.inline)
                } else {
                    RemoteSessionVideoView(
                        presentation: presentation,
                        deviceName: "Prueba local",
                        onDisconnect: { select(.local) },
                        onReconnect: { select(.waiting) }
                    )
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu("Escenarios de prueba", systemImage: "ellipsis.circle") {
                        Picker("Escenario", selection: Binding(get: { preview }, set: select)) {
                            Label("Probar el trackpad", systemImage: "cursorarrow")
                                .tag(Preview.local)
                            Label("Esperar imagen", systemImage: "hourglass")
                                .tag(Preview.waiting)
                            Label("Interrumpir conexión", systemImage: "wifi.slash")
                                .tag(Preview.interrupted)
                        }
                        .pickerStyle(.inline)
                    }
                    .labelStyle(.iconOnly)
                }
            }
        }
        .task {
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("--interrupted-preview") {
                select(.interrupted)
            } else if arguments.contains("--waiting-preview") {
                select(.waiting)
            }
        }
    }

    private func select(_ next: Preview) {
        guard next != preview else { return }

        switch next {
        case .local:
            if let sessionID = presentation.state.sessionID {
                presentation.end(sessionID, interrupted: false)
            }
        case .waiting:
            presentation.begin(UUID())
        case .interrupted:
            let sessionID = presentation.state.sessionID ?? UUID()
            presentation.begin(sessionID)
            presentation.end(sessionID, interrupted: true)
        }
        preview = next
    }
}

private struct LocalPointerDemo: View {
    private enum FolderState {
        case closed
        case selected
        case open
    }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var position = PointerPosition(x: 0.36, y: 0.50)
    @State private var folderState = FolderState.closed
    private let desktopRatio: CGFloat = 1.6

    var body: some View {
        GeometryReader { container in
            let size = container.size
            let horizontal = size.width >= 620 && size.width > size.height && !dynamicTypeSize.isAccessibilitySize
            let width = min(max(1, size.width - 32), horizontal ? 900 : 520)
            let desktopWidth = horizontal ? min(width * 0.58, max(240, (size.height - 32) * desktopRatio)) : width
            let desktopSize = CGSize(width: desktopWidth, height: desktopWidth / desktopRatio)
            let layout = horizontal
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                : AnyLayout(VStackLayout(spacing: 16))

            ScrollView {
                layout {
                    desktop(size: desktopSize)
                    controls(for: desktopSize)
                }
                .frame(width: width)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, minHeight: size.height, alignment: horizontal ? .center : .top)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
    }

    private func desktop(size: CGSize) -> some View {
        let folder = folderFrame(in: size)
        return ZStack {
            LinearGradient(
                colors: [Color(red: 0.06, green: 0.23, blue: 0.28), Color(red: 0.04, green: 0.11, blue: 0.20)],
                startPoint: .topTrailing,
                endPoint: .bottomLeading
            )
            RadialGradient(
                colors: [Color.teal.opacity(0.42), .clear],
                center: .topTrailing,
                startRadius: 12,
                endRadius: size.width * 0.75
            )

            if folderState == .open {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Carpeta de prueba", systemImage: "folder")
                        .font(.subheadline.weight(.semibold))
                    Label("Archivo de muestra", systemImage: "doc.text")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .background(.regularMaterial, in: .rect(cornerRadius: 16))
                .padding(.horizontal, 16)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: min(folder.height * 0.42, 38)))
                        .foregroundStyle(Color(red: 0.60, green: 0.94, blue: 0.97))
                    Text("Carpeta de prueba")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                }
                .frame(width: folder.width, height: folder.height)
                .background(.white.opacity(folderState == .selected ? 0.2 : 0.07), in: .rect(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(.white.opacity(folderState == .selected ? 0.65 : 0.13))
                }
                .position(x: folder.midX, y: folder.midY)
            }

            PointerOverlay(position: position, videoSize: size)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(.rect(cornerRadius: 24))
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityHidden(true)
    }

    private func controls(for desktopSize: CGSize) -> some View {
        let isOverFolder = pointsAtFolder(in: desktopSize)

        return VStack(spacing: 10) {
            RemoteTrackpad { event in
                handle(event, in: desktopSize)
            }

            switch folderState {
            case .closed:
                Text(isOverFolder
                     ? "Puntero sobre la carpeta. Toca dos veces para abrirla."
                     : "Lleva el puntero a la carpeta y toca dos veces para abrirla.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .selected:
                Text(isOverFolder
                     ? "Carpeta seleccionada. Toca dos veces para abrirla."
                     : "Carpeta seleccionada. Vuelve a situar el puntero sobre ella.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .open:
                Button("Cerrar carpeta", systemImage: "xmark") {
                    folderState = .closed
                }
                .buttonStyle(.bordered)
                .accessibilityHint("La carpeta de prueba está abierta y contiene un archivo de muestra.")
            }
        }
        .multilineTextAlignment(.center)
    }

    private func folderFrame(in size: CGSize) -> CGRect {
        let width = min(size.width * 0.46, 156)
        let height = min(size.height * 0.70, 94)
        return CGRect(
            x: size.width * 0.68 - width / 2,
            y: size.height * 0.48 - height / 2,
            width: width,
            height: height
        )
    }

    private func handle(_ event: TrackpadEvent, in size: CGSize) {
        switch event {
        case .move(let dx, let dy):
            guard let position else { return }
            self.position = PointerPosition(
                x: min(max(position.x + dx / size.width, 0), 1),
                y: min(max(position.y + dy / size.height, 0), 1)
            )
        case .click:
            guard folderState != .open else { return }
            folderState = pointsAtFolder(in: size) ? .selected : .closed
        case .doubleClick:
            guard pointsAtFolder(in: size) else { return }
            folderState = .open
        }
    }

    private func pointsAtFolder(in size: CGSize) -> Bool {
        guard let position else { return false }
        let location = CGPoint(x: position.x * size.width, y: position.y * size.height)
        return folderFrame(in: size).contains(location)
    }
}
