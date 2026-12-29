import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var appModel: AppModel

    var body: some View {
        LibraryWindowView(
            library: appModel.library,
            downloads: appModel.downloads,
            playback: appModel.playback,
            openSettings: appModel.showSettings
        )
        .background {
            PlaybackKeyboardShortcutMonitor {
                if appModel.playback.currentSong != nil {
                    appModel.playback.togglePlayback()
                }
            }
            .frame(width: 0, height: 0)
        }
        .tint(YoruneStyle.accent)
        .containerBackground(.clear, for: .window)
    }
}

private struct LibraryWindowView: View {
    let library: AlbumLibraryStore
    let downloads: DownloadStore
    let playback: PlaybackController
    let openSettings: () -> Void

    var body: some View {
        PlaybackQueueInspectorHost(playback: playback) {
            LibraryDetailView(
                library: library,
                downloads: downloads,
                playback: playback,
                openSettings: openSettings
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            WindowLiquidGlassBackground()
                .ignoresSafeArea()
        }
    }
}

/// 播放队列以贴边全高独立分栏呈现，仅监听队列显隐状态，
/// 避免播放进度或切歌更新触发整个左侧专辑视图重建。
private struct PlaybackQueueInspectorHost<Content: View>: View {
    let playback: PlaybackController
    @ViewBuilder let content: Content
    @State private var isPresented = false

    var body: some View {
        content
            .inspector(isPresented: $isPresented) {
                PlaybackQueueColumn(playback: playback)
                    .inspectorColumnWidth(min: 260, ideal: 296, max: 380)
            }
            .onAppear {
                isPresented = playback.isQueuePresented
            }
            .onReceive(playback.$isQueuePresented.removeDuplicates()) { presented in
                guard isPresented != presented else { return }
                withAnimation(.queueSidebar) {
                    isPresented = presented
                }
            }
            .onChange(of: isPresented) { _, newValue in
                if newValue != playback.isQueuePresented {
                    playback.toggleQueueInspector()
                }
            }
    }
}

private struct LibraryDetailView: View {
    @ObservedObject var library: AlbumLibraryStore
    @ObservedObject var downloads: DownloadStore
    @ObservedObject var playback: PlaybackController
    let openSettings: () -> Void
    @State private var selectedAlbum: Album?
    @State private var searchText = ""
    @State private var searchFocusRequestID = 0

    var body: some View {
        ZStack {
            libraryContent
                .opacity(selectedAlbum == nil ? 1 : 0)
                .allowsHitTesting(selectedAlbum == nil)
                .accessibilityHidden(selectedAlbum != nil)

            if let album = selectedAlbum {
                let useOfflineSongs = !library.albums.contains(where: { $0.id == album.id })
                    && downloads.offlineAlbums.contains(where: { $0.id == album.id })
                AlbumDetailView(
                    album: album,
                    downloads: downloads,
                    playback: playback,
                    initialSongs: useOfflineSongs
                        ? downloads.offlineSongs(in: album.id)
                        : library.cachedSongs(in: album),
                    songLoader: { album in
                        if useOfflineSongs {
                            return downloads.offlineSongs(in: album.id)
                        }
                        return try await library.fetchSongs(in: album)
                    },
                    isOfflineLibrary: useOfflineSongs
                )
                .id(album.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if let selectedAlbum {
                // 详情页唯一的封面晕染背景（原先详情视图内部还叠了一层完全相同
                // 的模糊背景，被遮挡却仍然每帧参与渲染）。
                AlbumDetailBackground(
                    reference: selectedAlbum.artworkReference,
                    maxHeight: 480,
                    lightOpacity: 0.24,
                    darkOpacity: 0.42
                )
                .ignoresSafeArea()
            }
        }
        .background {
            if selectedAlbum == nil {
                Button("") {
                    searchFocusRequestID += 1
                }
                .keyboardShortcut("f", modifiers: .command)
                .hidden()
            }
        }
        .navigationTitle(selectedAlbum?.title ?? String(localized: "Albums"))
        .toolbarBackgroundVisibility(.hidden, for: .automatic)
        .toolbar {
            if selectedAlbum != nil {
                ToolbarItem(placement: .navigation) {
                    Button { selectedAlbum = nil } label: {
                        Label("Back", systemImage: "chevron.backward")
                    }
                    .keyboardShortcut("[", modifiers: .command)
                }
            }

            if selectedAlbum == nil {
                if #available(macOS 26.0, *) {
                    ToolbarItem(placement: .primaryAction) {
                        AlbumSearchField(
                            text: $searchText,
                            focusRequestID: searchFocusRequestID
                        )
                        .frame(minWidth: 160, idealWidth: 220, maxWidth: 240)
                    }
                    .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .primaryAction) {
                        AlbumSearchField(
                            text: $searchText,
                            focusRequestID: searchFocusRequestID
                        )
                        .frame(width: 220)
                    }
                }
            } else if #available(macOS 26.0, *) {
                ToolbarSpacer(.flexible)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PlaybackBarInset(playback: playback, openAlbumFromBar: openCurrentPlayingAlbum)
        }
        .alert("Unable to Play", isPresented: failurePresented) {
            Button("Retry") {
                playback.retryPlayback()
            }
            Button("OK", role: .cancel) {
                playback.dismissFailure()
            }
        } message: {
            if let message = playback.failure?.message, !message.isEmpty {
                Text(verbatim: message)
            }
        }
        .alert("Unable to Download", isPresented: downloadFailurePresented) {
            Button("OK", role: .cancel) {
                downloads.dismissFailure()
            }
        } message: {
            if let message = downloads.failure?.message, !message.isEmpty {
                Text(verbatim: message)
            }
        }
    }

    private var libraryContent: some View {
        AlbumGridView(
            library: library,
            downloads: downloads,
            playback: playback,
            isVisible: selectedAlbum == nil,
            openSettings: openSettings,
            searchText: $searchText,
            openAlbum: { selectedAlbum = $0 }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openCurrentPlayingAlbum() {
        guard let song = playback.currentSong else { return }
        if selectedAlbum?.id == song.albumID {
            return
        }
        let resolvedAlbum = library.albums.first(where: { $0.id == song.albumID })
            ?? downloads.offlineAlbums.first(where: { $0.id == song.albumID })
            ?? Album(
                id: song.albumID,
                title: song.albumTitle,
                artist: song.artist,
                coverArtID: song.coverArtID,
                localArtworkURL: song.localArtworkURL,
                lastPlayed: nil
            )
        selectedAlbum = resolvedAlbum
    }

    private var failurePresented: Binding<Bool> {
        Binding(
            get: { playback.failure != nil },
            set: { isPresented in
                if !isPresented {
                    playback.dismissFailure()
                }
            }
        )
    }

    private var downloadFailurePresented: Binding<Bool> {
        Binding(
            get: { downloads.failure != nil },
            set: { isPresented in
                if !isPresented {
                    downloads.dismissFailure()
                }
            }
        )
    }
}

private struct PlaybackBarInset: View {
    @ObservedObject var playback: PlaybackController
    let openAlbumFromBar: () -> Void

    @ViewBuilder
    var body: some View {
        if playback.currentSong != nil {
            PlayerBar(
                playback: playback,
                openNowPlaying: openAlbumFromBar
            )
        }
    }
}

private struct AlbumSearchField: View {
    @Binding var text: String
    let focusRequestID: Int
    @State private var localFocusRequestID = 0

    var body: some View {
        let field = HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .onTapGesture {
                    localFocusRequestID += 1
                }

            NativeToolbarTextField(
                text: $text,
                placeholder: String(localized: "Search Albums"),
                focusRequestID: focusRequestID + localFocusRequestID
            )
            .frame(maxWidth: .infinity)
            .frame(height: 18)

            if !text.isEmpty {
                Button {
                    text = ""
                    localFocusRequestID += 1
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Clear"))
            }
        }
        .padding(.horizontal, 11)
        .frame(height: 30)

        if #available(macOS 26.0, *) {
            field
                .glassEffect(.regular.interactive(), in: Capsule())
        } else {
            field
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
    }
}

private struct NativeToolbarTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusRequestID: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> ToolbarTextField {
        let field = ToolbarTextField()
        field.placeholderString = placeholder
        field.stringValue = text
        field.font = .systemFont(ofSize: 13)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.sendsActionOnEndEditing = false
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.lastFocusRequestID = focusRequestID
        return field
    }

    func updateNSView(_ nsView: ToolbarTextField, context: Context) {
        context.coordinator.text = $text
        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
        }
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastFocusRequestID != focusRequestID {
            context.coordinator.lastFocusRequestID = focusRequestID
            nsView.window?.makeFirstResponder(nsView)
        }
    }

    final class ToolbarTextField: NSTextField {
        private var didSuppressInitialFocus = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !didSuppressInitialFocus, window != nil else { return }
            didSuppressInitialFocus = true
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                if let editor = self.currentEditor(), window.firstResponder === editor {
                    window.makeFirstResponder(nil)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var lastFocusRequestID = 0

        init(text: Binding<String>) {
            self.text = text
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if text.wrappedValue != field.stringValue {
                text.wrappedValue = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                guard let field = control as? NSTextField else { return false }
                if !field.stringValue.isEmpty {
                    field.stringValue = ""
                    text.wrappedValue = ""
                } else {
                    field.window?.makeFirstResponder(nil)
                }
                return true
            }
            return false
        }
    }
}

private struct PlaybackKeyboardShortcutMonitor: NSViewRepresentable {
    let performPlayPause: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(performPlayPause: performPlayPause)
    }

    func makeNSView(context: Context) -> WindowTrackingView {
        let view = WindowTrackingView()
        view.coordinator = context.coordinator
        context.coordinator.start()
        return view
    }

    func updateNSView(_ nsView: WindowTrackingView, context: Context) {
        context.coordinator.performPlayPause = performPlayPause
    }

    static func dismantleNSView(_ nsView: WindowTrackingView, coordinator: Coordinator) {
        coordinator.stop()
        nsView.coordinator = nil
    }

    final class WindowTrackingView: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.window = window
        }
    }

    final class Coordinator {
        weak var window: NSWindow?
        var performPlayPause: () -> Void

        private var monitor: Any?

        init(performPlayPause: @escaping () -> Void) {
            self.performPlayPause = performPlayPause
        }

        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .keyUp]
            ) { [weak self] event in
                self?.handle(event) ?? event
            }
        }

        func stop() {
            guard let monitor else { return }
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            let eventWindow = event.window ?? NSApp.keyWindow
            let firstResponder = eventWindow?.firstResponder ?? window?.firstResponder
            guard eventWindow === window || eventWindow?.parent === window,
                  event.keyCode == 49,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  !(firstResponder is NSTextView) else {
                return event
            }
            guard event.type == .keyDown,
                  !event.isARepeat else { return nil }
            performPlayPause()
            return nil
        }

        deinit {
            stop()
        }
    }
}

private struct PlaybackQueueColumn: View {
    @ObservedObject var playback: PlaybackController
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHistoryExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            hairline

            if playback.queue.isEmpty {
                emptyState
            } else {
                queueList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            columnSurface
                .ignoresSafeArea()
        }
        .toolbar {
            if playback.isQueuePresented {
                if #available(macOS 26.0, *) {
                    ToolbarItem(placement: .automatic) {
                        Text("Queue")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                            .padding(.leading, 4)
                    }
                    .sharedBackgroundVisibility(.hidden)

                    ToolbarSpacer(.flexible)

                    ToolbarItem(placement: .automatic) {
                        QueueCloseButton {
                            withAnimation(.queueSidebar) {
                                playback.toggleQueueInspector()
                            }
                        }
                    }
                    .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .automatic) {
                        Text("Queue")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                    }
                    ToolbarItem(placement: .automatic) {
                        QueueCloseButton {
                            withAnimation(.queueSidebar) {
                                playback.toggleQueueInspector()
                            }
                        }
                    }
                }
            }
        }
    }

    private var columnSurface: some View {
        Color.primary.opacity(colorScheme == .dark ? 0.03 : 0.02)
    }

    private var hairline: some View {
        Rectangle()
            .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07))
            .frame(height: 0.5)
    }

    private var queueList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let song = playback.currentSong {
                    sectionHeader("Now Playing")
                        .padding(.top, 12)

                    QueueSongRow(
                        song: song,
                        isCurrent: true,
                        isPlaying: playback.isPlaying,
                        play: { playback.togglePlayback() },
                        remove: nil
                    )

                    if !upcoming.isEmpty || !history.isEmpty {
                        sectionDivider
                    }
                }

                if !upcoming.isEmpty {
                    sectionHeader("Up Next", trailing: Text("\(upcoming.count) songs"))
                        .padding(.top, playback.currentSong == nil ? 12 : 4)

                    ForEach(Array(upcoming.enumerated()), id: \.element.id) { index, song in
                        row(song)

                        if index < upcoming.count - 1 {
                            rowDivider
                        }
                    }
                }

                if !history.isEmpty {
                    if !upcoming.isEmpty {
                        sectionDivider
                    }

                    historyToggle
                        .padding(.top, playback.currentSong == nil && upcoming.isEmpty ? 12 : 4)

                    if isHistoryExpanded {
                        ForEach(Array(history.enumerated()), id: \.element.id) { index, song in
                            row(song)
                                .opacity(0.55)

                            if index < history.count - 1 {
                                rowDivider
                            }
                        }
                    }
                }
            }
            .padding(.bottom, 16)
        }
        .scrollIndicators(.automatic)
    }

    private func sectionHeader(_ title: LocalizedStringKey, trailing: Text? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            if let trailing {
                trailing
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private var sectionDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07))
            .frame(height: 0.5)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.055))
            .frame(height: 0.5)
            .padding(.leading, 62)
            .padding(.trailing, 16)
    }

    private var historyToggle: some View {
        Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                isHistoryExpanded.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Text("Played")
                    .font(.system(size: 11, weight: .medium))
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(isHistoryExpanded ? 90 : 0))
                Spacer()
                Text("\(history.count) songs")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func row(_ song: Song) -> some View {
        QueueSongRow(
            song: song,
            isCurrent: false,
            isPlaying: false,
            play: { playback.playQueuedSong(song) },
            remove: {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                    playback.removeFromQueue(song)
                }
            }
        )
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "music.note.list")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
            Text("No Queue")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            Text("Play songs from an album to build your queue")
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var currentIndex: Int? {
        guard let currentSong = playback.currentSong else { return nil }
        return playback.queue.firstIndex(where: { $0.id == currentSong.id })
    }

    private var upcoming: [Song] {
        guard let currentIndex else { return playback.queue }
        return Array(playback.queue[(currentIndex + 1)...])
    }

    private var history: [Song] {
        guard let currentIndex else { return [] }
        return Array(playback.queue[..<currentIndex])
    }
}

private struct QueueCloseButton: View {
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(isHovering ? .primary : .secondary)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(isHovering ? 0.08 : 0))
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(Text("Hide Queue"))
        .accessibilityLabel(Text("Hide Queue"))
    }
}

private struct QueueSongRow: View {
    let song: Song
    let isCurrent: Bool
    let isPlaying: Bool
    let play: () -> Void
    let remove: (() -> Void)?

    var body: some View {
        Button(action: play) {
            HStack(spacing: 10) {
                AlbumArtworkView(reference: song.artworkReference, tier: .thumbnail, cornerRadius: 5)
                    .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.system(size: 13, weight: isCurrent ? .semibold : .regular))
                        .foregroundStyle(isCurrent ? YoruneStyle.accent : Color.primary)
                        .lineLimit(1)
                    Text(song.artist)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if isCurrent {
                    Image(systemName: isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(
                            isPlaying ? AnyShapeStyle(YoruneStyle.accent) : AnyShapeStyle(.tertiary)
                        )
                        .accessibilityLabel(isPlaying ? "Now Playing" : "Paused")
                } else {
                    Text(formatDuration(song.duration))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(QueueRowButtonStyle())
        .contextMenu {
            if isCurrent {
                Button(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.fill" : "play.fill", action: play)
            } else {
                Button("Play Now", systemImage: "play.fill", action: play)
                if let remove {
                    Divider()
                    Button(role: .destructive, action: remove) {
                        Label("Remove from Queue", systemImage: "minus.circle")
                    }
                }
            }
        }
    }

    private func formatDuration(_ seconds: Double) -> String {
        let totalSeconds = max(0, Int(seconds.rounded(.down)))
        return "\(totalSeconds / 60):\(String(format: "%02d", totalSeconds % 60))"
    }
}

private struct QueueRowButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                Rectangle()
                    .fill(
                        configuration.isPressed
                            ? Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08)
                            : Color.clear
                    )
            }
    }
}

/// 复刻 Kit 主面板的 Liquid Glass + 颜色蒙版背景：
/// 底层使用降低填充层不透明度的 behindWindow 模糊蒙版保证可读性，上层叠加常规 Liquid Glass。
private struct WindowLiquidGlassBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> ContainerView {
        ContainerView()
    }

    func updateNSView(_ nsView: ContainerView, context: Context) {}

    final class ContainerView: NSView {
        private let backdrop = DimmedBackdropView()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.clear.cgColor

            backdrop.frame = bounds
            backdrop.autoresizingMask = [.width, .height]
            backdrop.material = .headerView
            backdrop.blendingMode = .behindWindow
            backdrop.state = .active
            addSubview(backdrop)

            if #available(macOS 26.0, *) {
                let glass = NSGlassEffectView(frame: bounds)
                glass.autoresizingMask = [.width, .height]
                glass.style = .regular
                glass.cornerRadius = 0
                addSubview(glass)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.isOpaque = false
            window.backgroundColor = .clear
            window.titlebarAppearsTransparent = true
        }
    }

    private final class DimmedBackdropView: NSVisualEffectView {
        override func updateLayer() {
            super.updateLayer()
            for variant in layer?.sublayers ?? [] {
                for sublayer in variant.sublayers ?? [] where sublayer.name == "fill" {
                    sublayer.opacity = 0.38
                }
            }
        }
    }
}
