import ArgumentParser
import Kiln
import VaporDesignTheme

let site = KilnSite(
    name: "Vapor API Docs",
    url: "https://api.vapor.codes",
    author: "Vapor Community",
    description: "API reference documentation for Vapor and its ecosystem (web framework for Swift).",
    image: "assets/api-og-2x.png",
    twitterSite: "@codevapor",
    repository: .init(
        name: "Vapor GitHub",
        url: "https://github.com/vapor/vapor"
    ),
    copyright: "API Documentation © 2026 Vapor.",
    theme: .default(
        sharedLayers: [VaporDesignTheme.directory],
        palette: .autoLightDark(primary: .black, accent: .blue),
        logo: "assets/logo.png",
        favicon: "assets/favicon.png",
        fonts: Fonts(text: "Roboto", code: "Roboto Mono")
    ),
    social: [
        .init(icon: .github, link: "https://github.com/vapor"),
        .init(icon: .discord, link: "https://discord.gg/vapor"),
        .init(icon: .twitter, link: "https://twitter.com/codevapor"),
        .init(icon: .mastodon, link: "https://hachyderm.io/@codevapor"),
    ],
    // VaporDesignTheme replaces Kiln's base template, so load the DocC layout
    // (module landing-page logos from an archive's theme-settings.json) explicitly.
    extraCSS: ["_kiln/css/docc-theme.css"],
    languages: languages,
    docc: DocCSite(
        packages: packages,
        groupOrder: ["Core", "Authentication", "Templating", "Database", "Queues", "Push Notifications", "Testing"]
    )
)

@main
struct APIDocs: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "api-docs",
        abstract: "Build and deploy the Vapor API reference site (api.vapor.codes).",
        subcommands: [Build.self, Cache.self, SyncSite.self],
        defaultSubcommand: Build.self
    )
}

struct Build: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Build the site from DocC archives.",
        discussion: """
        Generates any DocC archives that aren't already present (checking each \
        package out at its ref and running `swift package generate-documentation`), \
        then renders the whole site. In CI, restore the archive cache first, pass \
        --rebuild for the package that changed, and the rest is served from cache.
        """
    )

    @Option(
        name: .customLong("rebuild"),
        help: ArgumentHelp(
            "Force-rebuild a package's DocC archives, reusing the rest.",
            discussion: "A repo (jwt-kit or vapor/jwt-kit) rebuilds all its versions; pin one with repo@ref, e.g. routing-kit@main. Repeatable."
        )
    )
    var rebuildPackages: [String] = []

    @Flag(name: .customLong("rebuild-all"), help: "Rebuild every DocC archive from scratch.")
    var rebuildAll = false

    @Option(help: "The content directory (DocC archives live under <content>/archives).")
    var content = "Content"

    @Option(help: "The output directory (the `kiln serve` default).")
    var output = "site"

    func run() async throws {
        let rebuild: DocCArchiveBuilder.Rebuild
        if rebuildAll {
            rebuild = .all
        } else if !rebuildPackages.isEmpty {
            rebuild = .rebuilding(rebuildPackages)
        } else {
            rebuild = .missing
        }

        print("Ensuring DocC archives …")
        try Kiln.buildDocCArchives(site, contentDirectory: content, rebuild: rebuild, crossModuleLinks: true)

        print("Building Vapor API docs into ./\(output) …")
        try await Kiln.build(site, contentDirectory: content, outputDirectory: output, incremental: true,
                             leafTags: VaporDesignTheme.leafTags)
        print("Done. Serve it with:  kiln serve")
    }
}
