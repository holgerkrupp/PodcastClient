//
//  IPodSyncView.swift
//

#if os(macOS)
import SwiftData
import SwiftUI

struct IPodSyncView: View {
    @State private var manager = IPodDeviceManager.shared

    var body: some View {
        Form {
            ForEach(manager.devices) { device in
                IPodDeviceSections(device: device)
            }
            Section {
                Button("Connect iPod…", systemImage: "cable.connector") { manager.connect() }
                if let error = manager.pairingError {
                    Text(error).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Connect the iPod with its cable and choose it once. Works with iPod classic, mini, photo, video, shuffle and nano up to the 4th generation. iPod touch and nano 5th–7th generation are not supported.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("iPod Sync")
        .onAppear { manager.refresh() }
    }
}

private struct IPodDeviceSections: View {
    let device: IPodDevice

    @State private var controller = IPodSyncController.shared
    @State private var configuration: IPodSyncConfiguration
    @State private var sources = IPodLibrary.Source()
    @State private var ejectError: String?

    init(device: IPodDevice) {
        self.device = device
        _configuration = State(initialValue: .load(volumeID: device.id))
    }

    private var isSyncingThis: Bool { controller.syncingDeviceID == device.id }

    var body: some View {
        Section(device.name) {
            if device.capacity > 0 {
                ProgressView(value: Double(device.capacity - device.available), total: Double(device.capacity)) {
                    Text("\(Int64(device.available).formatted(.byteCount(style: .file))) free of \(Int64(device.capacity).formatted(.byteCount(style: .file)))")
                }
            }
            Picker("Model", selection: Binding(
                get: { device.model },
                set: { if let model = $0 { IPodDeviceManager.shared.setModel(model, for: device) } }
            )) {
                if device.model == nil { Text("Choose…").tag(IPodModel?.none) }
                ForEach(IPodModel.allCases) { model in
                    Text(model.displayName).tag(IPodModel?.some(model))
                }
            }
            .disabled(controller.isSyncing)
            if device.model?.isSupported == false, let model = device.model {
                Text(IPodSyncError.unsupportedModel(model).localizedDescription)
                    .foregroundStyle(.secondary)
            }

            if isSyncingThis {
                if let progress = controller.progress, progress.total > 0 {
                    ProgressView(value: Double(progress.completed), total: Double(progress.total)) {
                        Text(progress.title).lineLimit(1)
                    }
                }
                Button("Cancel Sync", role: .cancel) { controller.cancel() }
            } else {
                HStack {
                    Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
                        controller.sync(device, configuration: configuration)
                    }
                    .disabled(controller.isSyncing || device.model?.isSupported != true)
                    Button("Eject", systemImage: "eject") {
                        Task {
                            do { try await IPodDeviceManager.shared.eject(device) }
                            catch { ejectError = error.localizedDescription }
                        }
                    }
                    .disabled(controller.isSyncing)
                    Spacer()
                    Button("Forget", role: .destructive) { IPodDeviceManager.shared.forget(device) }
                        .disabled(controller.isSyncing)
                }
            }
            if let status = controller.status { Text(status).font(.callout) }
            if let ejectError { Text(ejectError).foregroundStyle(.secondary) }
            if controller.failures.isEmpty == false {
                Text("Couldn’t prepare: \(controller.failures.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Section("Playlists") {
            ForEach(sources.playlists, id: \.id) { playlist in
                Toggle(playlist.title, isOn: contains(\.playlistIDs, playlist.id))
            }
        }
        Section("Podcasts") {
            DisclosureGroup("\(configuration.podcastFeeds.count) selected") {
                ForEach(sources.podcasts, id: \.feed) { podcast in
                    Toggle(podcast.title, isOn: contains(\.podcastFeeds, podcast.feed))
                }
            }
        }
        Section {
            Picker("Unplayed episodes per show", selection: $configuration.episodesPerPodcast) {
                Text("All").tag(0)
                ForEach([1, 3, 5, 10, 20], id: \.self) { Text("\($0)").tag($0) }
            }
            Picker("Storage limit", selection: $configuration.maximumGigabytes) {
                Text("No limit").tag(0)
                ForEach([1, 2, 4, 8, 16, 32, 64], id: \.self) { Text("\($0) GB").tag($0) }
            }
            Toggle("Take over playback from the iPod", isOn: $configuration.importPlayback)
        } header: {
            Text("Options")
        } footer: {
            Text("Syncing removes episodes from the iPod that are played or no longer selected. Music and other content that Up Next did not copy stays on the iPod.")
        }
        .onChange(of: configuration) { configuration.save(volumeID: device.id) }
        .task {
            guard let container = ModelContainerManager.shared.preparedContainer else { return }
            let library = await ModelActorBootstrap.makeOffMain(label: "IPodLibrary") {
                IPodLibrary(modelContainer: container)
            }
            sources = (try? await library.sources()) ?? IPodLibrary.Source()
        }
    }

    private func contains<Value: Hashable>(
        _ keyPath: WritableKeyPath<IPodSyncConfiguration, Set<Value>>,
        _ value: Value
    ) -> Binding<Bool> {
        Binding(
            get: { configuration[keyPath: keyPath].contains(value) },
            set: { isOn in
                if isOn {
                    configuration[keyPath: keyPath].insert(value)
                } else {
                    configuration[keyPath: keyPath].remove(value)
                }
            }
        )
    }
}
#endif
