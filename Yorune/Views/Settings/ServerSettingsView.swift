import SwiftUI

struct ServerSettingsView: View {
    @StateObject private var viewModel: ServerConnectionViewModel

    init(
        configurationStore: ServerConfigurationStore,
        library: AlbumLibraryStore,
        downloads: DownloadStore,
        playback: PlaybackController
    ) {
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
        PreferencesForm {
            PreferencesRow(label: "Server URL") {
                TextField("https://music.example.com", text: $viewModel.serverURL)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
            }

            PreferencesRow(label: "Fallback URL") {
                TextField("Optional (LAN / Tailscale)", text: $viewModel.fallbackURL)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
            }

            PreferencesRow(label: "Username") {
                TextField("Username", text: $viewModel.username)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
            }

            PreferencesRow(label: "Password") {
                SecureField("Password", text: $viewModel.password)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
            }

            PreferencesRow(label: "") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Button("Test Connection") {
                            viewModel.testConnection()
                        }
                        .disabled(viewModel.isBusy || !viewModel.hasInput)

                        Button("Save and Connect") {
                            viewModel.saveAndConnect()
                        }
                        .disabled(viewModel.isBusy || !viewModel.hasInput)

                        if viewModel.isBusy {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }

                    if let probeSummary = viewModel.probeSummary {
                        Text(probeSummary)
                            .font(.caption)
                            .foregroundStyle(viewModel.probeIsError ? Color.red : Color.secondary)
                            .lineLimit(2)
                            .frame(width: 280, alignment: .leading)
                    }
                }
            }

            PreferencesDivider()

            PreferencesRow(label: "Storage", alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    if let usage = viewModel.storageUsage {
                        Text(
                            "Downloads: \(ServerConnectionViewModel.formattedBytes(usage.downloadsBytes)) · Cache: \(ServerConnectionViewModel.formattedBytes(usage.streamCacheBytes + usage.artworkCacheBytes))"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Button("Clear Stream Cache") {
                            viewModel.clearStreamCache()
                        }
                        Button("Clear Artwork Cache") {
                            viewModel.clearArtworkCache()
                        }
                    }
                }
            }
        }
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
}
