import SwiftUI

/// Settings → Integrations → External Services → gpodder.net Sync.
struct GPodderSettingsView: View {
    private let service = GPodderSyncService.shared

    var body: some View {
        Form {
            if service.isConnected {
                GPodderConnectedSections(service: service)
            } else {
                GPodderSignInSections(service: service)
            }
        }
        .navigationTitle("gpodder.net Sync")
    }
}

private struct GPodderSignInSections: View {
    let service: GPodderSyncService

    @State private var server = GPodderSyncService.defaultServer
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        Section {
            Text("Optionally sync your subscriptions and listening progress with other podcast apps, such as AntennaPod or gPodder, through a gpodder.net-compatible server. iCloud sync between your Apple devices is unaffected.")
                .font(.callout)
        }

        Section {
            TextField("Server", text: $server)
                .textContentType(.URL)
                .autocorrectionDisabled()
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
            TextField("Username", text: $username)
                .textContentType(.username)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            SecureField("Password", text: $password)
                .textContentType(.password)
        } header: {
            Text("Account")
        } footer: {
            Text("Only HTTPS servers are supported. The password is stored in this device's Keychain.")
        }

        Section {
            Button {
                Task {
                    if await service.connect(server: server, username: username, password: password) {
                        password = ""
                    }
                }
            } label: {
                if service.isWorking {
                    ProgressView()
                } else {
                    Text("Sign In and Enable Sync")
                }
            }
            .disabled(service.isWorking || username.isEmpty || password.isEmpty)

            if let message = service.statusMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } footer: {
            Text("When enabled, the feed addresses of your public subscriptions and your playback positions for their episodes are sent to the server you choose. Private, premium, and password-protected feeds are never shared. Up Next registers this device with a random identifier, not your device name.")
        }
    }
}

private struct GPodderConnectedSections: View {
    let service: GPodderSyncService

    @State private var confirmDisconnect = false
    @State private var removalToConfirm: String?

    var body: some View {
        if let account = service.state.account {
            Section("Account") {
                LabeledContent("Server", value: account.serverURL.host() ?? account.serverURL.absoluteString)
                LabeledContent("Username", value: account.username)
                LabeledContent("Device", value: account.deviceID)
            }
        }

        if let plan = service.mergePlan {
            GPodderMergeReviewSection(service: service, plan: plan)
        } else if service.needsInitialReview {
            Section {
                Button("Review Subscription Merge") {
                    Task { await service.prepareInitialMerge() }
                }
                .disabled(service.isWorking)
            } footer: {
                Text("Subscriptions start syncing after you review what will be added on each side.")
            }
        }

        Section {
            Toggle("Sync Subscriptions", isOn: Binding(
                get: { service.state.syncSubscriptions },
                set: { service.setSyncSubscriptions($0) }
            ))
            Toggle("Sync Playback Progress", isOn: Binding(
                get: { service.state.syncPlayback },
                set: { service.setSyncPlayback($0) }
            ))
        } footer: {
            Text("Playback sync shares positions from listening after you turn it on. It doesn't download, delete, or queue episodes.")
        }

        Section("Status") {
            Button {
                service.syncNow()
            } label: {
                HStack {
                    Text("Sync Now")
                    Spacer()
                    if service.isWorking { ProgressView() }
                }
            }
            .disabled(service.isWorking)

            LabeledContent("Last Sync") {
                if let date = service.state.lastSuccessfulSync {
                    Text(date, style: .relative)
                } else {
                    Text("Never")
                }
            }
            if service.pendingCount > 0 {
                LabeledContent("Waiting to Upload", value: service.pendingCount.formatted())
            }
            if let message = service.statusMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }

        if service.state.pendingRemoteRemovals.isEmpty == false {
            Section {
                ForEach(service.state.pendingRemoteRemovals, id: \.self) { key in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(key)
                            .font(.footnote)
                            .lineLimit(2)
                        HStack {
                            Button("Keep") {
                                Task { await service.resolveRemoteRemoval(feedKey: key, removeLocally: false) }
                            }
                            .buttonStyle(.bordered)
                            Button("Remove", role: .destructive) {
                                removalToConfirm = key
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            } header: {
                Text("Removed on Server")
            } footer: {
                Text("Another app unsubscribed from these podcasts. Up Next never removes podcasts on its own. Keep adds them back on the server.")
            }
        }

        Section {
            Button("Disconnect", role: .destructive) {
                confirmDisconnect = true
            }
        } footer: {
            Text("Disconnecting removes the password and sync records from this device. Your library, playback progress, and the server account are not changed.")
        }
        .confirmationDialog("Disconnect from gpodder.net?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { service.disconnect() }
        }
        .confirmationDialog(
            "Remove this podcast from your library?",
            isPresented: Binding(
                get: { removalToConfirm != nil },
                set: { if $0 == false { removalToConfirm = nil } }
            ),
            titleVisibility: .visible,
            presenting: removalToConfirm
        ) { key in
            Button("Remove Podcast", role: .destructive) {
                Task { await service.resolveRemoteRemoval(feedKey: key, removeLocally: true) }
            }
        } message: { _ in
            Text("This is the same as deleting the podcast from your Library, including its downloaded episodes. Listening history is kept.")
        }
    }
}

private struct GPodderMergeReviewSection: View {
    let service: GPodderSyncService
    let plan: GPodderMergePlan

    var body: some View {
        Section {
            if plan.isEmpty {
                Text("Your subscriptions already match the server.")
            } else {
                GPodderFeedList(
                    title: String(localized: "Add to Up Next: \(plan.toAddLocally.count)"),
                    urls: plan.toAddLocally
                )
                GPodderFeedList(
                    title: String(localized: "Add to server: \(plan.toAddRemotely.count)"),
                    urls: plan.toAddRemotely
                )
            }
            Button(plan.isEmpty ? "Start Syncing" : "Merge Subscriptions") {
                Task { await service.confirmInitialMerge() }
            }
            .disabled(service.isWorking)
            Button("Not Now", role: .cancel) {
                service.cancelInitialMerge()
            }
        } header: {
            Text("First Sync")
        } footer: {
            Text("Nothing is removed on either side. Private feeds stay on this device.")
        }
    }
}

private struct GPodderFeedList: View {
    let title: String
    let urls: [String]

    var body: some View {
        DisclosureGroup(title) {
            ForEach(urls, id: \.self) { url in
                Text(url)
                    .font(.footnote)
                    .lineLimit(2)
            }
        }
        .disabled(urls.isEmpty)
    }
}
