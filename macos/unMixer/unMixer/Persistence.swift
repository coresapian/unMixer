import CoreData
import Security

// MARK: - App-wide paths

/// Central place for on-disk locations. Everything the app writes goes under
/// Application Support, which automatically becomes the sandbox container
/// path (~/Library/Containers/…/Data/…) in an App Store sandboxed build.
enum AppPaths {
    /// Root dir for backend job outputs (each job dir holds the upload plus
    /// its three stems). The backend is pointed here via the UNMIXER_OUTPUTS
    /// env var (see BackendManager); api.py falls back to repo-local outputs/
    /// when the var is unset (Gradio GUI).
    static var outputsRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first!
        let dir = base.appendingPathComponent("unMixer/outputs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir,
                                                withIntermediateDirectories: true)
        return dir
    }
}

// MARK: - CloudKit

/// CloudKit container id used to sync DemixRecord metadata.
/// : create this container in the developer portal
/// (Certificates, Identifiers & Profiles → Identifiers → iCloud Containers)
/// and enable the iCloud/CloudKit capability on the App ID.
/// NOTE (v1 scope): only the RECORDS sync. Audio files stay on the Mac that
/// made them — a record synced to a second Mac shows in its Library, but the
/// mixer reports the files as missing until file sync is added.
let kCloudKitContainerID = "iCloud.com.coresapian.mvdemixer"

// MARK: - DemixRecord

/// One finished demix. Stored paths are relative to AppPaths.outputsRoot
/// (relativePaths == true) unless the job came from a hand-started backend
/// writing elsewhere, in which case absolute paths are stored.
@objc(DemixRecord)
final class DemixRecord: NSManagedObject {
    @NSManaged var id: UUID?
    @NSManaged var videoName: String?
    @NSManaged var createdAt: Date?
    @NSManaged var duration: Double
    @NSManaged var videoPath: String?
    @NSManaged var dialogPath: String?
    @NSManaged var musicPath: String?
    @NSManaged var effectPath: String?
    @NSManaged var relativePaths: Bool
    /// Last-used mixer levels (0…1), restored when reopening from the Library.
    @NSManaged var mixDialog: Double
    @NSManaged var mixMusic: Double
    @NSManaged var mixEffect: Double
}

extension DemixRecord {
    @nonobjc static func fetchRequest() -> NSFetchRequest<DemixRecord> {
        NSFetchRequest<DemixRecord>(entityName: "DemixRecord")
    }

    private func resolve(_ stored: String?) -> URL? {
        guard let stored, !stored.isEmpty else { return nil }
        if relativePaths {
            return AppPaths.outputsRoot.appendingPathComponent(stored)
        }
        return URL(fileURLWithPath: stored)
    }

    var videoURL: URL? { resolve(videoPath) }

    func stemURL(for key: String) -> URL? {
        switch key {
        case "dialog": return resolve(dialogPath)
        case "music": return resolve(musicPath)
        default: return resolve(effectPath)
        }
    }

    /// A MixSource when all media files exist on THIS Mac.
    /// Nil for records synced via CloudKit whose audio lives on another Mac.
    /// 6-stem records are detected by scanning the job dir for the six
    /// Demucs files, regardless of the legacy dialog/music/effect path
    /// fields (which hold vocals/drums/bass placeholders for 6s records).
    func mixSource() -> MixSource? {
        guard let v = videoURL else { return nil }
        let dir = v.deletingLastPathComponent()
        let fm = FileManager.default
        let six: [(String, String)] = [("vocals", "Vocals"), ("drums", "Drums"),
                                        ("bass", "Bass"), ("guitar", "Guitar"),
                                        ("piano", "Piano"), ("other", "Other")]
        var sixStems: [MixStem] = []
        var sixOK = true
        for (key, title) in six {
            if let url = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasSuffix("_\(key).wav") }) {
                sixStems.append(MixStem(key: key, title: title, url: url))
            } else {
                sixOK = false
                break
            }
        }
        if sixOK, sixStems.count == 6,
           sixStems.allSatisfy({ fm.fileExists(atPath: $0.url.path) }) {
            return MixSource(id: id?.uuidString ?? UUID().uuidString,
                             baseName: (videoName as NSString?)?.deletingPathExtension ?? "video",
                             videoURL: v, stems: sixStems,
                             initialLevels: ["vocals": mixDialog, "drums": mixMusic,
                                             "bass": mixEffect, "guitar": 0.8,
                                             "piano": 0.8, "other": 0.8],
                             recordID: id)
        }
        guard let d = stemURL(for: "dialog"),
              let m = stemURL(for: "music"),
              let e = stemURL(for: "effect") else { return nil }
        guard fm.fileExists(atPath: v.path),
              fm.fileExists(atPath: d.path),
              fm.fileExists(atPath: m.path),
              fm.fileExists(atPath: e.path) else { return nil }
        return MixSource(id: id?.uuidString ?? UUID().uuidString,
                         baseName: (videoName as NSString?)?.deletingPathExtension ?? "video",
                         videoURL: v, dialogURL: d, musicURL: m, effectURL: e,
                         initialLevels: (mixDialog, mixMusic, mixEffect),
                         recordID: id)
    }
}

// MARK: - PersistenceController

/// Owns the Core Data stack (CloudKit-backed when provisioned, plain local
/// SQLite otherwise) and publishes the Library's records.
///
/// Deliberately NOT @MainActor: the class is only ever touched from the main
/// thread (all call sites are SwiftUI views / @MainActor view models), which
/// keeps the hand-written project's Swift 5 build warning-free. Core Data's
/// viewContext is main-queue confined, matching that discipline.
final class PersistenceController: ObservableObject {
    static let shared = PersistenceController()

    @Published private(set) var records: [DemixRecord] = []

    private let container: NSPersistentContainer

    private init() {
        container = Self.makeContainer()
        let ctx = container.viewContext
        ctx.automaticallyMergesChangesFromParent = true
        ctx.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        fetchRecords()
    }

    /// True when this binary carries the iCloud container entitlement.
    /// Unsigned/ad-hoc local builds don't — and constructing an
    /// NSPersistentCloudKitContainer there doesn't fail gracefully, it
    /// traps (SIGTRAP) inside CloudKit setup. So the CloudKit path is only
    /// taken when the entitlement is actually present; local builds get a
    /// plain SQLite store and sync lights up in the signed App Store build.
    private static var hasCloudKitEntitlement: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let key = "com.apple.developer.icloud-container-identifiers" as CFString
        guard let value = SecTaskCopyValueForEntitlement(task, key, nil) as? [String] else {
            return false
        }
        return value.contains(kCloudKitContainerID)
    }

    private static func makeContainer() -> NSPersistentContainer {
        if hasCloudKitEntitlement {
            let cloud = NSPersistentCloudKitContainer(name: "unMixer")
            cloud.persistentStoreDescriptions.forEach {
                $0.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(
                    containerIdentifier: kCloudKitContainerID)
            }
            var cloudError: Error?
            cloud.loadPersistentStores { _, error in cloudError = error }
            if cloudError == nil { return cloud }
            NSLog("[persistence] CloudKit store failed (%@); using local store.",
                  String(describing: cloudError))
        } else {
            NSLog("[persistence] No iCloud entitlement (dev build); using local store.")
        }
        let local = NSPersistentContainer(name: "unMixer")
        var localError: Error?
        local.loadPersistentStores { _, error in localError = error }
        if let localError {
            fatalError("Core Data store failed to load: \(localError)")
        }
        return local
    }

    func fetchRecords() {
        let req = DemixRecord.fetchRequest()
        req.sortDescriptors = [NSSortDescriptor(keyPath: \DemixRecord.createdAt,
                                                ascending: false)]
        records = (try? container.viewContext.fetch(req)) ?? []
    }

    /// Persists a finished job as a Library record. Finds the media by
    /// filename pattern inside jobDir so it doesn't depend on api.py's
    /// name-sanitizing rules. Returns nil when the files can't be found —
    /// the job stays usable for the rest of the session regardless.
    @discardableResult
    func addRecord(videoName: String, jobDir: URL, duration: Double) -> DemixRecord? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: jobDir,
                                                      includingPropertiesForKeys: nil) else {
            return nil
        }
        guard let video = items.first(where: { $0.lastPathComponent.hasPrefix("upload.") })
        else { return nil }
        // 6-stem job: store vocals/drums/bass in the legacy path fields
        // as placeholders; mixSource() re-detects the six files from the
        // job dir and ignores these placeholders for the track list.
        let sixFiles = ["vocals", "drums", "bass"].map { key in
            items.first(where: { $0.lastPathComponent.hasSuffix("_\(key).wav") })
        }
        let threeFiles = ["dialog", "music", "effect"].map { key in
            items.first(where: { $0.lastPathComponent.hasSuffix("_\(key).wav") })
        }
        guard let dialog = sixFiles[0] ?? threeFiles[0],
              let music = sixFiles[1] ?? threeFiles[1],
              let effect = sixFiles[2] ?? threeFiles[2]
        else { return nil }

        let ctx = container.viewContext
        let rec = DemixRecord(context: ctx)
        rec.id = UUID()
        rec.videoName = videoName
        rec.createdAt = Date()
        rec.duration = duration
        rec.mixDialog = 0.8
        rec.mixMusic = 0.8
        rec.mixEffect = 0.8

        // Prefer paths relative to the app's outputs root so the store stays
        // valid if Application Support ever moves.
        let root = AppPaths.outputsRoot.path
        if jobDir.path.hasPrefix(root + "/") {
            rec.relativePaths = true
            let rel = String(jobDir.path.dropFirst(root.count + 1))
            rec.videoPath = rel + "/" + video.lastPathComponent
            rec.dialogPath = rel + "/" + dialog.lastPathComponent
            rec.musicPath = rel + "/" + music.lastPathComponent
            rec.effectPath = rel + "/" + effect.lastPathComponent
        } else {
            // Job came from a backend we didn't spawn (hand-started api.py).
            rec.relativePaths = false
            rec.videoPath = video.path
            rec.dialogPath = dialog.path
            rec.musicPath = music.path
            rec.effectPath = effect.path
        }
        do {
            try ctx.save()
        } catch {
            ctx.rollback()
            return nil
        }
        fetchRecords()
        return rec
    }

    /// Remembers the mixer's channel levels on a Library record.
    /// Only the three legacy fields exist in the store, so only the
    /// dialog/music/effect (or their 6-stem analogues vocals/drums/bass)
    /// levels are persisted; guitar/piano/other levels reset to 0.8
    /// on reopen. That is a known v1 limit, not a silent remap: the
    /// other three tracks are never written into the wrong fields.
    func updateMixLevels(for id: UUID, levels: [String: Double]) {
        let req = DemixRecord.fetchRequest()
        req.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        req.fetchLimit = 1
        guard let rec = try? container.viewContext.fetch(req).first else { return }
        if let v = levels["dialog"] ?? levels["vocals"] { rec.mixDialog = v }
        if let v = levels["music"] ?? levels["drums"] { rec.mixMusic = v }
        if let v = levels["effect"] ?? levels["bass"] { rec.mixEffect = v }
        try? container.viewContext.save()
        fetchRecords()
    }

    /// Deletes the record and its media files from disk. Only removes the job
    /// dir when it sits inside the app's outputs root (never follow absolute
    /// paths off into the filesystem).
    ///
    /// Audit batch 4 (MEDIUM): both paths are STANDARDIZED before the
    /// prefix check. The old string-prefix test on the raw path could
    /// be bypassed by a CloudKit-synced record whose path contained
    /// ".." or a symlink component that resolved outside the root
    /// while still string-matching it; standardizedFileURL collapses
    /// those first, and the root itself is never a delete target.
    func deleteRecord(_ record: DemixRecord) {
        if record.relativePaths,
           let dir = record.videoURL?.deletingLastPathComponent() {
            let root = AppPaths.outputsRoot.standardizedFileURL
            let target = dir.standardizedFileURL
            // Audit batch 4 round 2 (MEDIUM, jobDirName single
            // component): the delete target must be a DIRECT child
            // of the outputs root - one path component below it,
            // never a nested path a synced record could aim deeper.
            if target.path != root.path,
               target.path.hasPrefix(root.path + "/"),
               target.deletingLastPathComponent().path == root.path {
                try? FileManager.default.removeItem(at: target)
            }
        }
        container.viewContext.delete(record)
        try? container.viewContext.save()
        fetchRecords()
    }
}
