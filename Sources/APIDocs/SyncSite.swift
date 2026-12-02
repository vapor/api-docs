import ArgumentParser
import Crypto
import Foundation

struct SyncSite: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync-site",
        abstract: "Upload the built site to S3, skipping files whose contents are already there.",
        discussion: """
        `aws s3 sync` uploads a file when its size differs or its modified time \
        is newer than the object's. Every file in a freshly built site is newer, \
        so a plain sync uploads the whole site on every deploy.

        This compares each file's MD5 with the object's ETag first and, where \
        they match, sets the file's modified time to the object's so the sync \
        skips it. Anything it can't prove unchanged is uploaded as before.
        """
    )

    @Argument(help: "Where to upload the site, e.g. s3://my-bucket.")
    var destination: String

    @Option(help: "The built site directory.")
    var site = "site"

    @Flag(help: "List what would be uploaded and deleted without changing the bucket.")
    var dryRun = false

    func run() async throws {
        let location = try S3Location(destination)
        let objects = try location.listObjects()
        let files = try localFiles()

        // Only files with a same-sized object and a plain MD5 ETag (a single-part,
        // non-KMS upload) can match; everything else is left for the sync to upload.
        let candidates = files.compactMap { file -> Candidate? in
            guard let object = objects[file.key], object.size == file.size, !object.etag.contains("-") else { return nil }
            return Candidate(path: site + "/" + file.key, etag: object.etag, modified: object.modified)
        }
        let unchanged = await Self.markUnchanged(candidates)

        let localKeys = Set(files.map(\.key))
        let new = localKeys.subtracting(objects.keys).count
        let removed = Set(objects.keys).subtracting(localKeys).count
        print(
            "\(files.count) local files: \(unchanged) unchanged, \(files.count - unchanged - new) changed, "
                + "\(new) new; \(removed) no longer built."
        )

        var arguments = ["s3", "sync", site, destination, "--no-progress", "--acl", "public-read", "--delete"]
        if dryRun { arguments.append("--dryrun") }
        try Shell.run("aws", arguments)
    }

    /// Every file under the site directory, keyed by its path relative to it.
    private func localFiles() throws -> [(key: String, size: Int)] {
        let fileManager = FileManager.default
        var files: [(key: String, size: Int)] = []
        for path in try fileManager.subpathsOfDirectory(atPath: site) {
            let attributes = try fileManager.attributesOfItem(atPath: site + "/" + path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { continue }
            files.append((key: path, size: (attributes[.size] as? NSNumber)?.intValue ?? -1))
        }
        return files
    }

    private struct Candidate: Sendable {
        let path: String
        let etag: String
        let modified: Date
    }

    /// Sets the modified time of each file that matches its object, returning how many did.
    private static func markUnchanged(_ candidates: [Candidate]) async -> Int {
        let workers = max(1, ProcessInfo.processInfo.activeProcessorCount)
        return await withTaskGroup(of: Int.self) { group in
            for worker in 0..<workers {
                group.addTask {
                    var unchanged = 0
                    for index in stride(from: worker, to: candidates.count, by: workers) {
                        let candidate = candidates[index]
                        guard let contents = try? Data(contentsOf: URL(fileURLWithPath: candidate.path), options: .mappedIfSafe),
                              Insecure.MD5.hash(data: contents).map({ String(format: "%02x", $0) }).joined() == candidate.etag,
                              (try? FileManager.default.setAttributes(
                                  [.modificationDate: candidate.modified], ofItemAtPath: candidate.path
                              )) != nil
                        else { continue }
                        unchanged += 1
                    }
                    return unchanged
                }
            }
            return await group.reduce(0, +)
        }
    }
}

/// An `s3://<bucket>[/<prefix>]` location.
struct S3Location {
    struct Object: Decodable {
        let key: String
        let etag: String
        let size: Int
        let modified: Date
    }

    let bucket: String
    let prefix: String

    init(_ url: String) throws {
        guard url.hasPrefix("s3://") else {
            throw ValidationError("Expected an s3:// URL but got '\(url)'.")
        }
        let parts = url.dropFirst("s3://".count).split(separator: "/", maxSplits: 1)
        guard let bucket = parts.first else {
            throw ValidationError("'\(url)' has no bucket name.")
        }
        self.bucket = String(bucket)
        var prefix = parts.count > 1 ? String(parts[1]) : ""
        if !prefix.isEmpty, !prefix.hasSuffix("/") { prefix += "/" }
        self.prefix = prefix
    }

    /// Lists every object under the location, keyed by its path relative to the prefix.
    func listObjects() throws -> [String: Object] {
        var arguments = [
            "s3api", "list-objects-v2", "--bucket", bucket, "--output", "json",
            "--query", "Contents[].{key: Key, etag: ETag, size: Size, modified: LastModified}",
        ]
        if !prefix.isEmpty { arguments += ["--prefix", prefix] }
        let output = try Shell.capture("aws", arguments)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // The query yields `null` for an empty bucket.
        let listed = try decoder.decode([Object]?.self, from: output) ?? []

        var objects: [String: Object] = [:]
        for object in listed {
            let etag = object.etag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            objects[String(object.key.dropFirst(prefix.count))] = Object(
                key: object.key, etag: etag, size: object.size, modified: object.modified
            )
        }
        return objects
    }
}
