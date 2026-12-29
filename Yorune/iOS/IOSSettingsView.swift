import SwiftUI

struct IOSSettingsView: View {
    @ObservedObject var settings: AppSettings
    @StateObject private var viewModel: ServerConnectionViewModel

    init(
        settings: AppSettings,
        configurationStore: ServerConfigurationStore,
        library: AlbumLibraryStore,
        downloads: DownloadStore,
        playback: PlaybackController
    ) {
        self.settings = settings
        _viewModel = StateObject(
            wrappedValue: ServerConnectionViewModel(
                configurationStore: configurationStore,
                library: library,
                downloads: downloads,
                playback: playback
            )
        )
    }

    var body: some View {
        Form {
            Section("Server") {
                TextField("Server URL", text: $viewModel.serverURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Fallback URL (Optional)", text: $viewModel.fallbackURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Username", text: $viewModel.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Password", text: $viewModel.password)

                Button {
                    viewModel.testConnection()
                } label: {
                    HStack {
                        Text("Test Connection")
                        Spacer()
                        if viewModel.isTesting {
                            ProgressView()
                        }
                    }
                }
                .disabled(viewModel.isBusy || !viewModel.hasInput)

                Button {
                    viewModel.saveAndConnect()
                } label: {
                    HStack {
                        Text("Save and Connect")
                        Spacer()
                        if viewModel.isConnecting {
                            ProgressView()
                        }
                    }
                }
                .disabled(viewModel.isBusy || !viewModel.hasInput)

                if let probeSummary = viewModel.probeSummary {
                    Text(probeSummary)
                        .font(.footnote)
                        .foregroundStyle(viewModel.probeIsError ? .red : .secondary)
                }
            }

            Section("Streaming & Downloads") {
                Picker("Wi-Fi Quality", selection: $settings.wifiStreamQuality) {
                    ForEach(StreamQuality.allCases) { quality in
                        Text(quality.title).tag(quality)
                    }
                }
                Picker("Cellular Quality", selection: $settings.cellularStreamQuality) {
                    ForEach(StreamQuality.allCases) { quality in
                        Text(quality.title).tag(quality)
                    }
                }
                Toggle("Download Over Cellular", isOn: $settings.downloadOverCellular)
            }

            Section("Storage") {
                if let usage = viewModel.storageUsage {
                    LabeledContent(
                        "Downloads",
                        value: ServerConnectionViewModel.formattedBytes(usage.downloadsBytes)
                    )
                    LabeledContent(
                        "Stream Cache",
                        value: ServerConnectionViewModel.formattedBytes(usage.streamCacheBytes)
                    )
                    LabeledContent(
                        "Artwork Cache",
                        value: ServerConnectionViewModel.formattedBytes(usage.artworkCacheBytes)
                    )
                }
                Button("Clear Stream Cache") {
                    viewModel.clearStreamCache()
                }
                Button("Clear Artwork Cache") {
                    viewModel.clearArtworkCache()
                }
            }

            Section("Language") {
                Picker("Application Language", selection: $settings.language) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(LocalizedStringKey(language.title)).tag(language)
                    }
                }
            }

            Section("Appearance") {
                Picker("Appearance", selection: $settings.appearance) {
                    ForEach(AppAppearance.allCases) { appearance in
                        Text(LocalizedStringKey(appearance.title)).tag(appearance)
                    }
                }
            }

            Section("About") {
                LabeledContent("Yorune", value: version)
            }
        }
        .navigationTitle("Settings")
        .onAppear {
            viewModel.loadConfiguration()
            viewModel.refreshStorageUsage()
        }
        .onDisappear {
            viewModel.cancelActiveTask()
        }
        .alert(
            viewModel.alert?.title ?? "",
            isPresented: Binding(
                get: { viewModel.alert != nil },
                set: { if !$0 { viewModel.alert = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                viewModel.alert = nil
            }
        } message: {
            if let message = viewModel.alert?.message, !message.isEmpty {
                Text(verbatim: message)
            }
        }
    }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
}
