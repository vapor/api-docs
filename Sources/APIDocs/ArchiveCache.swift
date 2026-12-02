import ArgumentParser
import Crypto
import Foundation

struct Cache: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cache",
        abstract: "Restore or save the DocC archive cache in S3.",
        discussion: """
        Each `.doccarchive` is stored as one tarball \
        (`<bucket>/tarballs/<version>/<Module>.doccarchive.tar.gz`) rather than \
        as thousands of loose files, so a restore is a few dozen S3 requests \
        instead of one per file. Uses the `aws` and `tar` command-line tools.
        """,
        subcommands: [Restore.self, Save.self]
    )

    struct Options: ParsableArguments {
        @Argument(help: "The cache bucket, e.g. s3://my-bucket.")
        var bucket: String

        @Option(help: "The content directory (DocC archives live under <content>/archives).")
        var content = "Content"

        @Option(help: "A working directory for the downloaded tarballs.")
        var cacheDirectory = ".archive-cache"

        var cache: ArchiveCache {
            ArchiveCache(
                bucket: bucket,
                archives: URL(fileURLWithPath: content).appendingPathComponent("archives"),
                workingDirectory: URL(fileURLWithPath: cacheDirectory)
            )
        }
    }

    struct Restore: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Download the cached archives and unpack them.")

        @OptionGroup var options: Options

        func run() throws {
            try options.cache.restore()
        }
    }

    struct Save: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Upload the archives whose contents changed since the last restore or save."
        )

        @OptionGroup var options: Options

        @Flag(
            help: """
            Also remove cached archives that no longer exist locally or are no longer in the package list. \
            Only for runs that build the whole set.
            """
        )
        var prune = false

        func run() throws {
            try options.cache.save(pruningTo: prune ? Self.configuredArchives : nil)
        }

        /// `<version>/<Module>.doccarchive` for every module version in the package list.
        private static var configuredArchives: Set<String> {
            var keys: Set<String> = []
            for package in packages {
                for version in package.versions {
                    for module in version.modules {
                        keys.insert("\(version.id)/\(module.name).doccarchive")
                    }
                }
            }
            return keys
        }
    }
}

struct ArchiveCache {
    /// Kiln's cross-module link state, stored alongside the tarballs.
    private static let linkState = ".kiln-docc-dependencies.json"
    private static let tarballSuffix = ".tar.gz"

    /// The bucket root, where the cache used to hold loose files.
    let bucket: String
    let remote: String
    let archives: URL
    let tarballs: URL
    let hashesFile: URL

    private var fileManager: FileManager { .default }

    init(bucket: String, archives: URL, workingDirectory: URL) {
        var bucket = bucket
        while bucket.hasSuffix("/") { bucket.removeLast() }
        self.bucket = bucket
        self.remote = bucket + "/tarballs"
        self.archives = archives
        self.tarballs = workingDirectory.appendingPathComponent("tarballs")
        self.hashesFile = workingDirectory.appendingPathComponent("hashes.json")
    }

    func restore() throws {
        try fileManager.createDirectory(at: tarballs, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: archives, withIntermediateDirectories: true)
        try Shell.run("aws", ["s3", "sync", remote, tarballs.path, "--no-progress"])

        var hashes: [String: String] = [:]
        for key in try archiveKeys(in: tarballs, droppingSuffix: Self.tarballSuffix) {
            let archive = archives.appendingPathComponent(key)
            let parent = archive.deletingLastPathComponent()
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: archive.path) {
                try fileManager.removeItem(at: archive)
            }
            try Shell.run("tar", ["-xzf", tarball(for: key).path, "-C", parent.path])
            hashes[key] = try treeHash(archive)
        }

        if hashes.isEmpty {
            // First run after moving to tarballs: fall back to the loose files the
            // cache used to hold. `save` then uploads every archive as a tarball.
            print("No tarballs in \(remote); restoring the legacy loose-file cache.")
            try Shell.run("aws", [
                "s3", "sync", bucket, archives.path, "--exclude", "tarballs/*", "--no-progress", "--only-show-errors",
            ])
        } else {
            let cached = tarballs.appendingPathComponent(Self.linkState)
            if fileManager.fileExists(atPath: cached.path) {
                let restored = archives.appendingPathComponent(Self.linkState)
                if fileManager.fileExists(atPath: restored.path) { try fileManager.removeItem(at: restored) }
                try fileManager.copyItem(at: cached, to: restored)
            }
        }

        try writeHashes(hashes)
        print("Restored \(hashes.count) archive(s) from \(remote).")
    }

    /// Uploads the archives that changed. Given the set of archives that should
    /// exist, it also removes every other one from the cache, which is how a
    /// version that's no longer hosted leaves it (a restore would otherwise keep
    /// bringing it back).
    func save(pruningTo configured: Set<String>?) throws {
        try fileManager.createDirectory(at: tarballs, withIntermediateDirectories: true)
        let previousHashes = readHashes()

        var hashes: [String: String] = [:]
        var changed = 0
        for key in try archiveKeys(in: archives) where configured?.contains(key) ?? true {
            let archive = archives.appendingPathComponent(key)
            let hash = try treeHash(archive)
            hashes[key] = hash

            let tarball = tarball(for: key)
            if fileManager.fileExists(atPath: tarball.path), previousHashes[key] == hash { continue }

            try fileManager.createDirectory(at: tarball.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Shell.run(
                "tar",
                ["-czf", tarball.path, "-C", archive.deletingLastPathComponent().path, archive.lastPathComponent],
                // Stops macOS tar adding `._*` metadata entries; ignored elsewhere.
                environment: ["COPYFILE_DISABLE": "1"]
            )
            print("Packed \(key)")
            changed += 1
        }

        let linkState = archives.appendingPathComponent(Self.linkState)
        let cachedLinkState = tarballs.appendingPathComponent(Self.linkState)
        if let current = try? Data(contentsOf: linkState), current != (try? Data(contentsOf: cachedLinkState)) {
            try current.write(to: cachedLinkState)
        }

        var arguments = ["s3", "sync", tarballs.path, remote, "--no-progress"]
        if configured != nil {
            for key in try archiveKeys(in: tarballs, droppingSuffix: Self.tarballSuffix) where hashes[key] == nil {
                print("Pruning \(key)")
                try fileManager.removeItem(at: tarball(for: key))
            }
            arguments.append("--delete")
        }

        try Shell.run("aws", arguments)
        try writeHashes(hashes)
        print("Saved \(changed) changed archive(s); \(hashes.count - changed) unchanged.")
    }

    private func tarball(for key: String) -> URL {
        tarballs.appendingPathComponent(key + Self.tarballSuffix)
    }

    /// Returns `<version>/<Module>.doccarchive` for every `<version>/<Module>.doccarchive<suffix>` under `directory`.
    private func archiveKeys(in directory: URL, droppingSuffix suffix: String = "") throws -> [String] {
        var keys: [String] = []
        for version in try fileManager.contentsOfDirectory(atPath: directory.path) {
            let versionDirectory = directory.appendingPathComponent(version)
            guard isDirectory(versionDirectory) else { continue }
            for name in try fileManager.contentsOfDirectory(atPath: versionDirectory.path)
            where name.hasSuffix(".doccarchive" + suffix) {
                keys.append(version + "/" + name.dropLast(suffix.count))
            }
        }
        return keys.sorted()
    }

    /// A hash of an archive's file names and contents (not its timestamps).
    private func treeHash(_ directory: URL) throws -> String {
        var hasher = SHA256()
        for path in try fileManager.subpathsOfDirectory(atPath: directory.path).sorted() {
            let file = directory.appendingPathComponent(path)
            guard !isDirectory(file) else { continue }
            let contents = try Data(contentsOf: file, options: .mappedIfSafe)
            hasher.update(data: Data("\(path)\0\(contents.count)\0".utf8))
            hasher.update(data: contents)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private func readHashes() -> [String: String] {
        guard let data = try? Data(contentsOf: hashesFile) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private func writeHashes(_ hashes: [String: String]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(hashes).write(to: hashesFile)
    }
}
