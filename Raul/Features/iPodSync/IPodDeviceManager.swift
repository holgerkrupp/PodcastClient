//
//  IPodDeviceManager.swift
//
//  Pairing, detecting and ejecting iPods inside the sandbox: the user picks the
//  iPod once, and a security-scoped bookmark keeps access to it.
//

#if os(macOS)
import AppKit
import IOKit
import Observation

struct IPodDevice: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var root: URL
    var model: IPodModel?
    var firewireID: [UInt8]?
    var capacity: Int
    var available: Int
}

@MainActor
@Observable
final class IPodDeviceManager {
    static let shared = IPodDeviceManager()

    private(set) var devices: [IPodDevice] = []
    private(set) var pairingError: String?

    private static let bookmarksKey = "iPodSync.bookmarks"
    private static let modelKey = "iPodSync.model."
    private var accessed: [String: URL] = [:]
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        refresh()
    }

    private var bookmarks: [String: Data] {
        get { UserDefaults.standard.dictionary(forKey: Self.bookmarksKey) as? [String: Data] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.bookmarksKey) }
    }

    /// Resolves the bookmarks of the paired iPods that are mounted.
    func refresh() {
        var found: [IPodDevice] = []
        for (id, bookmark) in bookmarks {
            var stale = false
            guard let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope, .withoutMounting, .withoutUI],
                bookmarkDataIsStale: &stale
            ) else {
                release(id)
                continue
            }
            if accessed[id] != url {
                release(id)
                if url.startAccessingSecurityScopedResource() { accessed[id] = url }
            }
            guard let device = describe(url), device.id == id else {
                release(id)
                continue
            }
            if stale, let renewed = try? url.bookmarkData(options: .withSecurityScope) {
                bookmarks[id] = renewed
            }
            found.append(device)
        }
        devices = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func release(_ id: String) {
        accessed.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
    }

    func connect() {
        let panel = NSOpenPanel()
        panel.message = String(localized: "Choose your iPod")
        panel.prompt = String(localized: "Connect")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(filePath: "/Volumes", directoryHint: .isDirectory)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pairingError = nil
        guard let device = describe(url),
              let bookmark = try? url.bookmarkData(options: .withSecurityScope) else {
            pairingError = IPodSyncError.notAnIPod.errorDescription
            return
        }
        bookmarks[device.id] = bookmark
        refresh()
    }

    func forget(_ device: IPodDevice) {
        release(device.id)
        bookmarks[device.id] = nil
        refresh()
    }

    func setModel(_ model: IPodModel, for device: IPodDevice) {
        UserDefaults.standard.set(model.rawValue, forKey: Self.modelKey + device.id)
        refresh()
    }

    func eject(_ device: IPodDevice) async throws {
        release(device.id)
        let root = device.root
        // Unmounting can take seconds while the iPod flushes its cache.
        do {
            try await Task.detached { try NSWorkspace.shared.unmountAndEjectDevice(at: root) }.value
        } catch {
            refresh()
            throw error
        }
        refresh()
    }

    private func describe(_ root: URL) -> IPodDevice? {
        let control = root.appending(path: "iPod_Control", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: control.path),
              let values = try? root.resourceValues(forKeys: [
                .volumeUUIDStringKey, .volumeNameKey, .volumeTotalCapacityKey,
                .volumeAvailableCapacityKey, .isVolumeKey
              ]),
              values.isVolume == true else { return nil }

        let sysInfo = (try? String(contentsOf: control.appending(path: "Device/SysInfo"), encoding: .utf8))
            .map(IPodModel.sysInfoValues) ?? [:]
        let usb = Self.usbInfo(for: root)
        let firewire = usb?.serial.flatMap(IPodHash58.firewireID)
            ?? sysInfo["FirewireGuid"].flatMap(IPodHash58.firewireID)
        let id = values.volumeUUIDString ?? usb?.serial ?? values.volumeName ?? root.lastPathComponent
        let chosen = UserDefaults.standard.string(forKey: Self.modelKey + id).flatMap(IPodModel.init)
        return IPodDevice(
            id: id,
            name: values.volumeName ?? "iPod",
            root: root,
            model: usb.flatMap { IPodModel.usbProductID($0.productID) } ?? chosen,
            firewireID: firewire,
            capacity: values.volumeTotalCapacity ?? 0,
            available: values.volumeAvailableCapacity ?? 0
        )
    }

    /// Walks from the volume's disk up to its USB device in the I/O registry.
    private static func usbInfo(for volume: URL) -> (productID: Int, serial: String?)? {
        var status = statfs()
        guard statfs(volume.path, &status) == 0 else { return nil }
        let source = withUnsafeBytes(of: status.f_mntfromname) { buffer in
            String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard source.hasPrefix("/dev/"),
              let matching = IOBSDNameMatching(kIOMainPortDefault, 0, String(source.dropFirst(5))) else { return nil }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }

        func search(_ key: String) -> Any? {
            IORegistryEntrySearchCFProperty(
                media, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
            )
        }
        guard search("idVendor") as? Int == 0x05AC, let product = search("idProduct") as? Int else { return nil }
        return (product, search("USB Serial Number") as? String)
    }
}
#endif
