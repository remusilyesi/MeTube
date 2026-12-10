import Foundation
import os
import SwiftData
#if os(macOS) || os(iOS)
import Security
#endif

/// A channel the user follows. Stored locally and synced through the user's private iCloud database;
/// no YouTube account involved. CloudKit can't enforce uniqueness or required values, so every
/// attribute has a default and `LibraryStore.mergeDuplicates` folds together copies from other devices.
/// Synced with its personal fields end-to-end encrypted in iCloud (see `Legacy` for the records
/// from before, which are moved into these).
typealias Subscription = SealedSubscription

@Model
final class SealedSubscription: LibraryCopy {
    /// This copy's own ID, the same on every device: picks which of two identical copies stays (see
    /// `LibraryStore.mergeDuplicates`).
    var copyId: String = UUID().uuidString
    @Attribute(.allowsCloudEncryption) var channelId: String = ""
    @Attribute(.allowsCloudEncryption) var name: String = ""
    @Attribute(.allowsCloudEncryption) var avatarURL: String?
    var subscribedAt: Date = Date.now
    /// Whose (see `Profiles`).
    var profileId: String = ""
    /// Where it came from when it wasn't followed in KoTube: `takeout` or `freetube` (see `ImportOrigin`).
    /// Nil for a channel followed here, and for anything from before this was recorded.
    var origin: String?

    init(channelId: String, name: String, avatarURL: String? = nil, subscribedAt: Date = .now) {
        profileId = Profiles.currentId
        self.channelId = channelId
        self.name = name
        self.avatarURL = avatarURL
        self.subscribedAt = subscribedAt
    }
}

/// Where something in the library came from when it wasn't done in KoTube itself. Recap counts only
/// what happened here as yours this year (a subscription imported today isn't a new find).
enum ImportOrigin {
    static let takeout = "takeout"
    static let freeTube = "freetube"
}

/// One entry per watched video: powers History and "resume where you left off".
/// Synced with its personal fields end-to-end encrypted in iCloud (see `Legacy` for the records
/// from before, which are moved into these).
typealias WatchRecord = SealedWatchRecord

@Model
final class SealedWatchRecord: LibraryCopy {
    /// This copy's own ID, the same on every device: picks which of two identical copies stays (see
    /// `LibraryStore.mergeDuplicates`).
    var copyId: String = UUID().uuidString
    @Attribute(.allowsCloudEncryption) var videoId: String = ""
    @Attribute(.allowsCloudEncryption) var title: String = ""
    @Attribute(.allowsCloudEncryption) var author: String?
    @Attribute(.allowsCloudEncryption) var channelId: String?
    var lengthSeconds: Int?
    /// Playback position in seconds.
    var position: Double = 0
    var lastWatched: Date = Date.now
    var profileId: String = ""

    init(videoId: String, title: String, author: String?, channelId: String?, lengthSeconds: Int?,
         position: Double = 0, lastWatched: Date = .now) {
        profileId = Profiles.currentId
        self.videoId = videoId
        self.title = title
        self.author = author
        self.channelId = channelId
        self.lengthSeconds = lengthSeconds
        self.position = position
        self.lastWatched = lastWatched
    }

    /// 0...1, or nil when the length is unknown.
    var progress: Double? {
        guard let length = lengthSeconds, length > 0 else { return nil }
        return min(max(position / Double(length), 0), 1)
    }

    var summary: VideoSummary {
        VideoSummary(id: videoId, title: title, author: author, channelId: channelId,
                     duration: lengthSeconds.map(formatDuration), thumbnail: thumbnailURL(for: videoId),
                     views: nil, published: nil, publishedDate: nil)
    }
}

/// Per-channel playback preferences (currently the speed you last chose for that channel).
/// Synced with its personal fields end-to-end encrypted in iCloud (see `Legacy` for the records
/// from before, which are moved into these).
typealias ChannelSettings = SealedChannelSettings

@Model
final class SealedChannelSettings: LibraryCopy {
    /// This copy's own ID, the same on every device: picks which of two identical copies stays (see
    /// `LibraryStore.mergeDuplicates`).
    var copyId: String = UUID().uuidString
    @Attribute(.allowsCloudEncryption) var channelId: String = ""
    var speed: Double = 1
    /// Notify about this channel's new videos.
    var notifies: Bool = false
    var profileId: String = ""

    init(channelId: String, speed: Double = 1) {
        profileId = Profiles.currentId
        self.channelId = channelId
        self.speed = speed
    }
}

extension ModelContext {
    /// Saves, and says so in the sync log when the save is refused (nothing is lost: what's unsaved
    /// stays in the context and goes with the next save). Where `saveOrLog()` was used, a refusal
    /// left no trace at all.
    @discardableResult
    func saveOrLog(file: StaticString = #fileID, line: UInt = #line) -> Bool {
        guard hasChanges else { return true }
        do {
            try save()
            return true
        } catch {
            Log.sync.error("save refused at \(file, privacy: .public):\(line, privacy: .public): \(String(describing: error), privacy: .public)")
            return false
        }
    }
}

enum LibraryStore {
    /// Everything the library stores. Each one is `Backupable`, so a backup always holds all of it:
    /// a model added here without saying how it's backed up doesn't build.
    static let models: [any Backupable.Type] = [Subscription.self, WatchRecord.self, ChannelSettings.self,
                                               Playlist.self, PlaylistItem.self, ChannelGroup.self, Profile.self,
                                               WatchSession.self, RecapNote.self]

    /// The models, and their records from before encryption (moved across when found; see `Legacy`).
    static var schema: Schema { Schema(allModels) }
    static var allModels: [any PersistentModel.Type] {
        // (A group's member records are backed up as the group's list of channels.)
        models.map { $0 as any PersistentModel.Type } + [GroupMember.self] + Legacy.models.map { $0 as any PersistentModel.Type }
    }

    static let cloudContainer = "iCloud.dev.metube.app"

    /// The one library for the app, its windows and its Siri/Shortcuts actions.
    @MainActor static let shared = makeContainer()

    static func makeContainer() -> ModelContainer {
        #if os(tvOS)
        // tvOS only allows caches for local storage; iCloud restores the library if the system purges it.
        let base = URL.cachesDirectory
        #else
        let base = URL.applicationSupportDirectory
        #endif
        let directory = base.appending(path: "MeTube", directoryHint: .isDirectory)
        #if os(macOS)
        // One-time move from the app's earlier name.
        let legacy = base.appending(path: "NativeTube", directoryHint: .isDirectory)
        if !FileManager.default.fileExists(atPath: directory.path), FileManager.default.fileExists(atPath: legacy.path) {
            try? FileManager.default.moveItem(at: legacy, to: directory)
        }
        #endif
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "Library.store")
        // Unsigned builds (simulators with signing off, `swift run`) have no iCloud entitlement: stay local.
        let wantsCloud = hasCloudEntitlement && !CommandLine.arguments.contains("--no-cloud")

        func open(at url: URL, cloud: Bool) throws -> ModelContainer {
            let database: ModelConfiguration.CloudKitDatabase = cloud ? .private(cloudContainer) : .none
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url, cloudKitDatabase: database))
            // Once, after the update that encrypted the library: before anything shows it.
            Legacy.seal(in: ModelContext(container))
            return container
        }
        // In order: with iCloud; the same file without it; then, if the file itself can't be opened
        // (damaged, or left by a newer version), it's set aside and a new one started, which iCloud
        // fills again. The app always opens: stopping here would stop it at every launch.
        if wantsCloud {
            do {
                let container = try open(at: url, cloud: true)
                isSyncing = true
                return container
            } catch {
                Log.library.error("iCloud store failed (\(error.localizedDescription, privacy: .public)); opening locally")
            }
        }
        do {
            return try open(at: url, cloud: false)
        } catch {
            Log.library.error("Library store failed to open (\(error.localizedDescription, privacy: .public)); setting it aside")
        }
        let kept = setAside(url, in: directory)
        if wantsCloud, let container = try? open(at: url, cloud: true) {
            isSyncing = true
            openProblem = .startedFresh(kept: kept, syncing: true)
            return container
        }
        if let container = try? open(at: url, cloud: false) {
            openProblem = .startedFresh(kept: kept, syncing: false)
            return container
        }
        // Nowhere to write at all (no space, no permission): a library in memory for this run.
        openProblem = .temporary
        do {
            return try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        } catch {
            // The schema itself is invalid: a programming error no user data can cause.
            fatalError("The library schema is invalid: \(error)")
        }
    }

    /// What went wrong opening the library, for telling the user once (nil when it opened normally).
    enum OpenProblem: Equatable {
        /// The library file couldn't be read; it was moved to `kept` and a new one started.
        case startedFresh(kept: URL?, syncing: Bool)
        /// Nothing could be saved to disk; this run's library is in memory only.
        case temporary

        var title: String {
            switch self {
            case .startedFresh: "Your Library Was Reset"
            case .temporary: "Changes Won't Be Saved"
            }
        }

        var message: String {
            switch self {
            case .startedFresh(_, let syncing):
                "KoTube couldn't read its library on this device, so it started a new one. "
                    + (syncing ? "Your subscriptions, history and playlists will return from iCloud." : "Restore a backup in Settings to bring it back.")
                    + " The old file was kept."
            case .temporary:
                "KoTube couldn't open or create its library on this device (the storage may be full). You can keep watching, but nothing will be remembered until this is fixed."
            }
        }
    }

    /// (The library opens on whichever thread asks first.)
    private struct Opening { var problem: OpenProblem?; var isSyncing = false }
    private static let opening = OSAllocatedUnfairLock(initialState: Opening())

    private(set) static var openProblem: OpenProblem? {
        get { opening.withLock { $0.problem } }
        set { opening.withLock { $0.problem = newValue } }
    }

    /// Moves the store and its companion files into a dated folder beside it; returns the folder.
    private static func setAside(_ store: URL, in directory: URL) -> URL? {
        let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted))
        let folder = directory.appending(path: "Unreadable Library \(stamp)", directoryHint: .isDirectory)
        let files = FileManager.default
        guard (try? files.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return nil }
        var moved = false
        for suffix in ["", "-wal", "-shm"] {
            let source = URL(fileURLWithPath: store.path + suffix)
            guard files.fileExists(atPath: source.path) else { continue }
            if (try? files.moveItem(at: source, to: folder.appending(path: source.lastPathComponent))) != nil { moved = true }
            else { try? files.removeItem(at: source) }  // can't be moved: it must still get out of the way
        }
        return moved ? folder : nil
    }

    private(set) static var isSyncing: Bool {
        get { opening.withLock { $0.isSyncing } }
        set { opening.withLock { $0.isSyncing = newValue } }
    }

    /// True when the running binary was signed with our iCloud container.
    static var hasCloudEntitlement: Bool {
        #if os(macOS)
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let entitlements = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              let containers = entitlements["com.apple.developer.icloud-container-identifiers"] as? [String]
        else { return false }
        return containers.contains(cloudContainer)
        #elseif targetEnvironment(simulator)
        // A simulator build signed without iCloud (signing off) would otherwise trap inside CloudKit at
        // launch.
        return signedEntitlements()?.contains("<string>\(cloudContainer)</string>") ?? false
        #elseif os(iOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let containers = SecTaskCopyValueForEntitlement(
                task, "com.apple.developer.icloud-container-identifiers" as CFString, nil
              ) as? [String]
        else { return false }
        return containers.contains(cloudContainer)
        #else
        return true
        #endif
    }

    #if targetEnvironment(simulator)
    /// The entitlements in this executable's own code signature, as plist text (nil when it has none).
    /// Reads the Mach-O load commands and the signature's blob index; the file is mapped, not read.
    private static func signedEntitlements() -> String? {
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        func word(_ offset: Int, bigEndian: Bool = false) -> UInt32? {
            guard offset >= 0, offset + 4 <= data.count else { return nil }
            let raw = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            return bigEndian ? UInt32(bigEndian: raw) : UInt32(littleEndian: raw)
        }
        // A universal binary: the slice for this Mac's architecture.
        var base = 0
        if word(0, bigEndian: true) == 0xcafebabe, let count = word(4, bigEndian: true) {
            #if arch(arm64)
            let wanted: UInt32 = 0x0100000c
            #else
            let wanted: UInt32 = 0x01000007
            #endif
            for index in 0..<Int(count) where word(8 + index * 20, bigEndian: true) == wanted {
                base = Int(word(8 + index * 20 + 8, bigEndian: true) ?? 0)
            }
        }
        guard word(base) == 0xfeedfacf, let commands = word(base + 16) else { return nil }
        var offset = base + 32
        for _ in 0..<commands {
            guard let command = word(offset), let size = word(offset + 4), size > 0 else { return nil }
            if command == 0x1d {  // LC_CODE_SIGNATURE
                guard let signatureOffset = word(offset + 8) else { return nil }
                let signature = base + Int(signatureOffset)
                guard let blobs = word(signature + 8, bigEndian: true) else { return nil }
                for index in 0..<Int(blobs) {
                    guard let type = word(signature + 12 + index * 8, bigEndian: true),
                          let blobOffset = word(signature + 16 + index * 8, bigEndian: true) else { return nil }
                    let start = signature + Int(blobOffset)
                    // Slot 5 holds the entitlements (magic 0xfade7171, then the plist).
                    guard type == 5, word(start, bigEndian: true) == 0xfade7171,
                          let length = word(start + 4, bigEndian: true), start + Int(length) <= data.count else { continue }
                    return String(data: data.subdata(in: (start + 8)..<(start + Int(length))), encoding: .utf8)
                }
                return nil
            }
            offset += Int(size)
        }
        return nil
    }
    #endif

    /// CloudKit can deliver the same channel or video from two devices. One of each is kept.
    /// Runs on `LibraryMaintenance`'s background context, never on the main thread.
    ///
    /// Which copy stays is decided by the copies' own IDs alone, which never change: two devices looking
    /// at the same copies always keep the same one, whatever each has heard of the others' edits so far.
    /// (Chosen by anything that changes, such as when a video was last watched, one device could keep the
    /// copy the other deletes: both deletions sync, and the record is gone everywhere.) What the copies
    /// that go knew is folded into the one that stays.
    ///
    /// Only what tells copies apart is read at first; whole records only where there are duplicates.
    private static func duplicates<M: LibraryCopy>(_: M.Type, in context: ModelContext, reading properties: [PartialKeyPath<M>],
                                                   key: (M) -> String) -> [(keeper: M, others: [M])] {
        var descriptor = FetchDescriptor<M>()
        descriptor.propertiesToFetch = properties
        guard let all = try? context.fetch(descriptor) else { return [] }
        var groups: [String: [M]] = [:]
        var doubled = Set<String>()
        for copy in all {
            let id = key(copy)
            if groups[id] != nil { doubled.insert(id) }
            groups[id, default: []].append(copy)
        }
        return doubled.sorted().compactMap { id in
            guard let copies = groups[id]?.sorted(by: { $0.copyId < $1.copyId }), let keeper = copies.first else { return nil }
            return (keeper, Array(copies.dropFirst()))
        }
    }

    /// A group without its marker (made, or last changed, before its channels had records of their own,
    /// or restored from a backup): its list becomes records. Once only; true when something was added.
    @discardableResult
    static func moveMembers(of group: ChannelGroup, in context: ModelContext) -> Bool {
        let records = context.memberRecords(of: group)
        guard !records.contains(where: \.isMarker) else { return false }
        context.insert(GroupMember(groupId: group.groupId, channelId: "", profileId: group.profileId))
        let present = Set(records.map(\.channelId))
        for id in Set(group.channelIds).subtracting(present) where !id.isEmpty {
            context.insert(GroupMember(groupId: group.groupId, channelId: id, profileId: group.profileId))
        }
        return true
    }

    static func mergeDuplicates(in context: ModelContext) {
        var changed = false
        func fold<M: LibraryCopy>(_ type: M.Type, reading properties: [PartialKeyPath<M>], key: (M) -> String, into merge: (M, M) -> Void = { _, _ in }) {
            for group in duplicates(type, in: context, reading: properties, key: key) {
                for other in group.others {
                    merge(group.keeper, other)
                    context.delete(other)
                }
                changed = true
            }
        }
        fold(Subscription.self, reading: [\.copyId, \.profileId, \.channelId], key: { $0.profileId + "/" + $0.channelId }) { keeper, other in
            if keeper.avatarURL == nil { keeper.avatarURL = other.avatarURL }
            if other.subscribedAt < keeper.subscribedAt { keeper.subscribedAt = other.subscribedAt }
            if keeper.origin == nil { keeper.origin = other.origin }
        }
        // History: the latest watching of the two, and where it was left.
        fold(WatchRecord.self, reading: [\.copyId, \.profileId, \.videoId], key: { $0.profileId + "/" + $0.videoId }) { keeper, other in
            if other.lastWatched > keeper.lastWatched {
                keeper.lastWatched = other.lastWatched
                keeper.position = other.position
            }
            if keeper.title.isEmpty { keeper.title = other.title }
            if keeper.author == nil { keeper.author = other.author }
            if keeper.channelId == nil { keeper.channelId = other.channelId }
            if keeper.lengthSeconds == nil { keeper.lengthSeconds = other.lengthSeconds }
        }
        // A bell rung on either device stays rung; a speed chosen on either stays chosen.
        fold(ChannelSettings.self, reading: [\.copyId, \.profileId, \.channelId], key: { $0.profileId + "/" + $0.channelId }) { keeper, other in
            if other.notifies { keeper.notifies = true }
            if keeper.speed == 1, other.speed != 1 { keeper.speed = other.speed }
        }
        fold(Playlist.self, reading: [\.copyId, \.profileId, \.playlistId], key: { $0.profileId + "/" + $0.playlistId }) { keeper, other in
            if other.createdAt < keeper.createdAt { keeper.createdAt = other.createdAt }
            if other.updatedAt > keeper.updatedAt {
                keeper.updatedAt = other.updatedAt
                keeper.name = other.name
                keeper.details = other.details
            }
        }
        fold(PlaylistItem.self, reading: [\.copyId, \.profileId, \.playlistId, \.videoId], key: { $0.profileId + "/" + $0.playlistId + "/" + $0.videoId }) { keeper, other in
            if other.addedAt < keeper.addedAt { keeper.addedAt = other.addedAt }
            if keeper.title.isEmpty { keeper.title = other.title }
            if keeper.author == nil { keeper.author = other.author }
            if keeper.channelId == nil { keeper.channelId = other.channelId }
            if keeper.lengthSeconds == nil { keeper.lengthSeconds = other.lengthSeconds }
            if keeper.origin == nil { keeper.origin = other.origin }
        }
        // Groups: channels in either copy stay in the group.
        // Groups made or changed by a version from before their channels had records of their own: moved
        // into records first (a channel in either copy stays).
        if let groups = try? context.fetch(FetchDescriptor<ChannelGroup>()) {
            for group in groups where moveMembers(of: group, in: context) { changed = true }
        }
        fold(ChannelGroup.self, reading: [\.copyId, \.groupId], key: \.groupId)
        // A channel put in a group on two devices: one record of it.
        fold(GroupMember.self, reading: [\.copyId, \.profileId, \.groupId, \.channelId],
             key: { $0.profileId + "/" + $0.groupId + "/" + $0.channelId }) { keeper, other in
            if other.addedAt < keeper.addedAt { keeper.addedAt = other.addedAt }
        }
        // Each group's list, from its records: two devices' edits both count, whichever saved the list last.
        if let groups = try? context.fetch(FetchDescriptor<ChannelGroup>()) {
            var members: [String: Set<String>] = [:]
            for record in (try? context.fetch(FetchDescriptor<GroupMember>())) ?? [] where !record.isMarker && !record.isDeleted {
                members[record.profileId + "/" + record.groupId, default: []].insert(record.channelId)
            }
            for group in groups where !group.isDeleted {
                let list = (members[group.profileId + "/" + group.groupId] ?? []).sorted()
                if group.channelIds != list { group.channelIds = list; changed = true }
            }
        }
        // The watch log: one of each sitting, as long as its longest copy.
        fold(WatchSession.self, reading: [\.copyId, \.sessionId], key: \.sessionId) { keeper, other in
            if other.seconds > keeper.seconds { keeper.seconds = other.seconds }
            if other.skippedSeconds > keeper.skippedSeconds { keeper.skippedSeconds = other.skippedSeconds }
            if keeper.kind == nil { keeper.kind = other.kind }
            if keeper.lengthSeconds == nil { keeper.lengthSeconds = other.lengthSeconds }
        }
        // Recap captions and what's been learned: the newest of each.
        fold(RecapNote.self, reading: [\.copyId, \.noteId], key: \.noteId) { keeper, other in
            if other.writtenAt > keeper.writtenAt {
                keeper.writtenAt = other.writtenAt
                keeper.fingerprint = other.fingerprint
                keeper.payload = other.payload
            }
        }
        // Profiles: one of each (the main one can arrive from two devices that each created it). Whichever
        // copy stays, it ends up with the name, colour and picture of the one someone set up.
        fold(Profile.self, reading: [\.copyId, \.profileId], key: \.profileId) { keeper, other in
            if keeper.photo == nil, let photo = other.photo { keeper.photo = photo }
            if other.setUpRank > keeper.setUpRank, !other.name.isEmpty {
                keeper.name = other.name
                keeper.colorIndex = other.colorIndex
            }
            if other.createdAt < keeper.createdAt { keeper.createdAt = other.createdAt }
        }
        guard changed else { return }
        do { try context.save() } catch {
            Log.library.error("merge refused: \(error.localizedDescription, privacy: .public)")
            context.rollback()
        }
    }
}

/// Library housekeeping on its own background context (SwiftData merges the results into the
/// main context, so views update as usual).
///
/// It has a queue of its own. (SwiftData's `@ModelActor` runs each job on whatever thread asks for it,
/// which from the interface is the main one: every "background" read would stall scrolling.)
actor LibraryMaintenance {
    nonisolated let modelContainer: ModelContainer
    private nonisolated let queue = DispatchSerialQueue(label: "dev.metube.library", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// Made on the queue, at the first use.
    private(set) lazy var modelContext: ModelContext = {
        dispatchPrecondition(condition: .notOnQueue(.main))
        return ModelContext(modelContainer)
    }()

    init(modelContainer: ModelContainer) { self.modelContainer = modelContainer }

    var isOnMainThread: Bool { pthread_main_np() != 0 }

    /// Saves what this worker has changed. Refused (the same thing was changed in the interface at that
    /// moment): put back, so the next save isn't refused too; it's done again in its own time.
    /// False when it was refused.
    @discardableResult
    func keepChanges() -> Bool {
        guard modelContext.hasChanges else { return true }
        do {
            try modelContext.save()
            return true
        } catch {
            Log.library.error("background save refused: \(error.localizedDescription, privacy: .public)")
            modelContext.rollback()
            return false
        }
    }

    func mergeDuplicates() {
        // Records iCloud brought from a device that hasn't been updated yet are encrypted first.
        Legacy.seal(in: modelContext)
        LibraryStore.mergeDuplicates(in: modelContext)
    }

    /// How far through each watched video the profile is (0...1), for progress bars everywhere.
    func progressByVideo(profile: String) -> [String: Double] {
        var descriptor = FetchDescriptor<WatchRecord>(predicate: #Predicate { $0.profileId == profile })
        descriptor.propertiesToFetch = [\.videoId, \.position, \.lengthSeconds]
        let records = (try? modelContext.fetch(descriptor)) ?? []
        // A finished video (by the one rule, `Watched`) reads as 1, and an unfinished one never as
        // more than 94%: so "watched" asked of this map alone (`Watched.isFinished(progress:length: nil)`,
        // which without a length means 95%) agrees with History and Continue Watching.
        return Dictionary(records.compactMap { record in
            // In steps of a fiftieth: the place saved every few seconds while a video plays then seldom changes
            // this, and what's drawn from it (every bar, all of Home) isn't drawn again for nothing.
            record.progress.map { (record.videoId, record.isFinished ? 1 : min(max(0.02, ($0 * 50).rounded() / 50), 0.94)) }
        }, uniquingKeysWith: max)
    }
}

extension LibraryMaintenance {
    /// The app's one background library worker, for every read too big for the main thread (recaps,
    /// taste, library search, merging iCloud copies).
    @MainActor
    static func background() async -> LibraryMaintenance {
        if let made = BackgroundLibrary.instance { return made }
        let container = LibraryStore.shared
        let made = LibraryMaintenance(modelContainer: container)
        BackgroundLibrary.instance = made
        return made
    }
}

@MainActor
private enum BackgroundLibrary {
    static var instance: LibraryMaintenance?
}

extension ModelContext {
    func subscription(for channelId: String) -> Subscription? {
        let profile = Profiles.currentId
        return try? fetch(FetchDescriptor<Subscription>(predicate: #Predicate { $0.channelId == channelId && $0.profileId == profile })).first
    }

    func watchRecord(for videoId: String) -> WatchRecord? {
        let profile = Profiles.currentId
        var descriptor = FetchDescriptor<WatchRecord>(predicate: #Predicate { $0.videoId == videoId && $0.profileId == profile },
                                                      sortBy: [SortDescriptor(\.lastWatched, order: .reverse)])
        descriptor.fetchLimit = 1
        return try? fetch(descriptor).first
    }

    func channelSettings(for channelId: String) -> ChannelSettings? {
        let profile = Profiles.currentId
        return try? fetch(FetchDescriptor<ChannelSettings>(predicate: #Predicate { $0.channelId == channelId && $0.profileId == profile })).first
    }

    func setSpeed(_ speed: Double, forChannel channelId: String) {
        let profile = Profiles.currentId
        // Every copy (see `setNotifies`): the fold keeps a speed other than 1× from either.
        let copies = (try? fetch(FetchDescriptor<ChannelSettings>(predicate: #Predicate { $0.channelId == channelId && $0.profileId == profile }))) ?? []
        if copies.isEmpty {
            insert(ChannelSettings(channelId: channelId, speed: speed))
        } else {
            guard copies.contains(where: { $0.speed != speed }) else { return }
            for copy in copies where copy.speed != speed { copy.speed = speed }
        }
        saveOrLog()
    }

    func toggleSubscription(channelId: String, name: String, avatarURL: String?) {
        let profile = Profiles.currentId
        let existing = (try? fetch(FetchDescriptor<Subscription>(predicate: #Predicate { $0.channelId == channelId && $0.profileId == profile }))) ?? []
        if existing.isEmpty {
            insert(Subscription(channelId: channelId, name: name, avatarURL: avatarURL))
        } else {
            // Remove every copy, so a duplicate synced from another device can't keep it subscribed.
            existing.forEach(delete)
        }
        saveOrLog()
    }
}

// MARK: Formatting helpers shared across views

func thumbnailURL(for videoId: String) -> String { "https://i.ytimg.com/vi/\(videoId)/mqdefault.jpg" }

/// Continue Watching's picture: the video's thumbnail, or (chosen in Settings) a still from the video
/// near where it was left. YouTube keeps stills from about a quarter, half and three quarters in: sharp
/// on HD videos (1280×720), smaller on the rest.
enum HeroPicture {
    static let stillKey = "home.continueStill"
    /// YouTube's stills come letterboxed (black bars above and below, about 6% each): drawn this
    /// much larger so the bars fall outside the frame.
    static let stillZoom: CGFloat = 1.14

    /// The still nearest `progress` (0…1): its sharp picture, then smaller ones.
    static func still(_ videoId: String, progress: Double?) -> (url: URL?, fallback: URL?, lastResort: URL?) {
        still(videoId, number: number(progress: progress))
    }

    static func number(progress: Double?) -> Int {
        let p = progress ?? 0.5
        return p < 0.375 ? 1 : p < 0.625 ? 2 : 3
    }

    static func still(_ videoId: String, number n: Int) -> (url: URL?, fallback: URL?, lastResort: URL?) {
        let base = "https://i.ytimg.com/vi/\(videoId)/"
        return (URL(string: base + "maxres\(n).jpg"), URL(string: base + "sd\(n).jpg"), URL(string: base + "hq\(n).jpg"))
    }
}

func formatDuration(_ seconds: Int) -> String {
    let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}

/// Compact relative time in the app's style: "just now", "12 min ago", "3 hr ago", "2 days ago",
/// "3 wk ago", "4 mo ago", "1 yr ago".
func relativeDate(_ date: Date, now: Date = .now) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(date)))
    switch seconds {
    case ..<60: return "just now"
    case ..<3_600: return "\(seconds / 60) min ago"
    case ..<86_400: return "\(seconds / 3_600) hr ago"
    case ..<(7 * 86_400):
        let days = seconds / 86_400
        return days == 1 ? "1 day ago" : "\(days) days ago"
    case ..<(30 * 86_400): return "\(seconds / (7 * 86_400)) wk ago"
    case ..<(365 * 86_400): return "\(seconds / (30 * 86_400)) mo ago"
    default: return "\(seconds / (365 * 86_400)) yr ago"
    }
}

/// "1 subscription", "1,204 subscriptions" (`plural` when it isn't just an added "s").
func counted(_ count: Int, _ singular: String, _ plural: String? = nil) -> String {
    "\(count.formatted()) \(count == 1 ? singular : plural ?? singular + "s")"
}

/// "3.1M views", "289K views".
func compactViews(_ count: Int) -> String {
    "\(count.formatted(.number.notation(.compactName))) views"
}
