import SwiftUI

struct WatchStorageSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: WatchSyncStore

  /*  private let storageOptions: [Int64] = [
        128, 256, 512, 1024, 2048
    ].map { Int64($0) * 1_024 * 1_024 }
   */
    private let storageOptions: [Int64] = [
        100000000, 200000000, 500000000, 1000000000, 2000000000
    ]

    var body: some View {
        Form {
            Section("Playback") {
                Text("Open Now Playing to choose Apple Watch or iPhone. Each source keeps its own playback state and controls.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Storage") {
                Picker(
                    "Limit",
                    selection: Binding(
                        get: { store.storageSettings.maxStorageBytes },
                        set: { store.setMaxStorageBytes($0) }
                    )
                ) {
                    ForEach(storageOptions, id: \.self) { option in
                        Text(ByteCountFormatter.string(fromByteCount: option, countStyle: .file))
                            .tag(option)
                    }
                }

                Text("Currently using \(store.usedStorageDescription).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Text("When the limit is full, Up Next still shows the episode but asks before downloading it.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Keep Offline") {
                Picker(
                    "Episodes",
                    selection: Binding(
                        get: { store.keepAheadCount },
                        set: { store.setKeepAheadCount($0) }
                    )
                ) {
                    Text("Whole playlist").tag(0)
                    ForEach([1, 3, 5, 10], id: \.self) { count in
                        Text("Next \(count)").tag(count)
                    }
                }

                Text("Keeps the first episodes of the selected playlist on the watch, within the storage limit. Episodes you download yourself stay until you remove them.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if WatchCellularSupport.canUseCellularDownloads {
                Section("Network") {
                    Toggle(
                        "Allow Cellular Downloads",
                        isOn: Binding(
                            get: { store.storageSettings.allowCellularDownloads },
                            set: { store.setAllowCellularDownloads($0) }
                        )
                    )
                }
            }
        }
        .navigationTitle("Settings")
        .tint(.upNextAccent)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    dismiss()
                }
            }
        }
    }
}

#if DEBUG
#Preview("Watch Storage Settings") {
    NavigationStack {
        WatchStorageSettingsView()
            .environmentObject(WatchSyncStore.preview())
    }
}
#endif
