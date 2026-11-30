import Foundation
import XCTest
@testable import tncode

final class AddProjectSearchTests: XCTestCase {
    func testGitAddressesBecomeGhqPaths() throws {
        let cases: [(String, String)] = [
            ("https://github.com/wim-web/tncode", "github.com/wim-web/tncode"),
            ("https://github.com/wim-web/tncode.git", "github.com/wim-web/tncode"),
            ("https://github.com/wim-web/tncode/", "github.com/wim-web/tncode"),
            ("  git@github.com:wim-web/tncode.git\n", "github.com/wim-web/tncode"),
            ("ssh://git@bitbucket.org/team/service.git", "bitbucket.org/team/service"),
            ("gitlab.example.com:group/sub/project", "gitlab.example.com/group/sub/project"),
            ("git://example.org/one/two", "example.org/one/two")
        ]
        for (input, path) in cases {
            let remote = try XCTUnwrap(GhqRemote.parse(input), input)
            XCTAssertEqual(remote.relativePath, path, input)
            XCTAssertEqual(remote.argument, input.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        XCTAssertEqual(try GhqRemote.parse("git@github.com:wim-web/tncode.git")?.name, "tncode")
    }

    func testSearchTextIsNotAnAddress() throws {
        for input in ["", "smbk", "wim-web/tncode", "smart booking", "foo:bar", "C:", "README.md"] {
            XCTAssertNil(try GhqRemote.parse(input), input)
        }
    }

    func testUnclonableAddressesExplainWhy() {
        for input in ["https://user:secret@github.com/o/r", "file:///tmp/repo", "ftp://example.org/o/r",
                      "https://github.com/", "https://github.com/o/../r"] {
            XCTAssertThrowsError(try GhqRemote.parse(input), input)
            guard case .invalidRemote = AddProjectQuery(input, allowsRemote: true) else {
                return XCTFail("\(input) should be an invalid address")
            }
        }
    }

    func testQueryKinds() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(AddProjectQuery("~/program/x", allowsRemote: true),
                       .folder(home.appendingPathComponent("program/x", isDirectory: true).standardizedFileURL))
        XCTAssertEqual(AddProjectQuery("/tmp/../usr", allowsRemote: true), .folder(URL(fileURLWithPath: "/usr", isDirectory: true)))
        XCTAssertEqual(AddProjectQuery(" tnc ", allowsRemote: true), .search("tnc"))
        let remote = try XCTUnwrap(GhqRemote.parse("https://github.com/o/r"))
        XCTAssertEqual(AddProjectQuery("https://github.com/o/r", allowsRemote: true), .remote(remote))
        // Relinking takes only folders, so an address is searched as text.
        XCTAssertEqual(AddProjectQuery("https://github.com/o/r", allowsRemote: false), .search("https://github.com/o/r"))
    }

    func testFuzzyMatchesRankNamesFirstAndMarkTheTypedCharacters() {
        let catalog = GhqCatalog(root: "/ghq", roots: ["/ghq"], paths: [
            "/ghq/bitbucket.org/linough/smart-booking-api",
            "/ghq/bitbucket.org/linough/smartbukkaku",
            "/ghq/bitbucket.org/linough/smart-booking",
            "/ghq/github.com/wim-web/tncode",
            "/ghq/github.com/wim-web/sokuuri"
        ])
        XCTAssertEqual(catalog.repositories.map(\.name),
                       ["smart-booking", "smart-booking-api", "smartbukkaku", "sokuuri", "tncode"])

        let matches = AddProjectSearch.matches("smbk", in: catalog.repositories)
        XCTAssertEqual(matches.map(\.repository.name), ["smart-booking", "smart-booking-api", "smartbukkaku"])
        XCTAssertEqual(matches.first?.nameHighlights, [0, 1, 6, 9])
        XCTAssertEqual(matches.first?.locationHighlights, [])

        // The owner is searched when the name alone does not match, and those rows come after name matches.
        let owner = AddProjectSearch.matches("wimtnc", in: catalog.repositories)
        XCTAssertEqual(owner.map(\.repository.name), ["tncode"])
        XCTAssertEqual(owner.first?.locationHighlights, [11, 12, 13])
        XCTAssertEqual(owner.first?.nameHighlights, [0, 1, 2])

        XCTAssertEqual(AddProjectSearch.matches("SOKU", in: catalog.repositories).map(\.repository.name), ["sokuuri"])
        XCTAssertTrue(AddProjectSearch.matches("zzz", in: catalog.repositories).isEmpty)
        XCTAssertEqual(AddProjectSearch.matches("  ", in: catalog.repositories).count, 5)
    }

    func testWordStartsNearTheFrontRankFirst() {
        let catalog = GhqCatalog(root: "/r", roots: [], paths: ["/r/h/o/tool-renovate-config", "/r/h/o/renovate-config"])
        let matches = AddProjectSearch.matches("rc", in: catalog.repositories)
        XCTAssertEqual(matches.map(\.repository.name), ["renovate-config", "tool-renovate-config"])
        XCTAssertEqual(matches.first?.nameHighlights, [0, 9])
        XCTAssertEqual(matches.last?.nameHighlights, [5, 14])
    }

    func testCatalogPathsAreRelativeToTheirRootAndDestinationsUseThePrimaryRoot() throws {
        let catalog = GhqCatalog(root: "/primary", roots: ["/primary", "/old/ghq/"],
                                 paths: ["/old/ghq/github.com/o/legacy", "/primary/github.com/o/current"])
        XCTAssertEqual(catalog.repositories.map(\.relativePath), ["github.com/o/current", "github.com/o/legacy"])
        XCTAssertEqual(catalog.repositories.map(\.location), ["github.com/o", "github.com/o"])
        let legacy = try XCTUnwrap(GhqRemote.parse("https://GitHub.com/o/legacy.git"))
        XCTAssertEqual(catalog.destination(of: legacy), "/old/ghq/github.com/o/legacy")
        let fresh = try XCTUnwrap(GhqRemote.parse("git@github.com:o/fresh"))
        XCTAssertEqual(catalog.destination(of: fresh), "/primary/github.com/o/fresh")
    }

    func testLoginShellOutputIsReadBetweenTheMarkers() {
        var output = Data("Last login: today\nwelcome banner\n__TNCODE_ENV__".utf8)
        output.append(Data("PATH=/opt/bin:/usr/bin".utf8) + Data([0]))
        output.append(Data("MULTI=one\ntwo=three".utf8) + Data([0]))
        output.append(Data("=ignored".utf8) + Data([0]))
        output.append(Data("__TNCODE_ENV__goodbye".utf8))
        XCTAssertEqual(LoginShellEnvironment.parse(output), ["PATH": "/opt/bin:/usr/bin", "MULTI": "one\ntwo=three"])
        XCTAssertNil(LoginShellEnvironment.parse(Data("no markers".utf8)))
    }

    func testGhqIsFoundOnThePath() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bin = folder.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin.appendingPathComponent("ghq", isDirectory: true),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = folder.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let executable = other.appendingPathComponent("ghq")
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        // A folder named ghq and relative entries are skipped.
        let client = try XCTUnwrap(GhqClient(environment: ["PATH": "relative:\(bin.path):\(other.path)"]))
        XCTAssertEqual(client.executable.path, executable.path)
        XCTAssertNil(GhqClient(environment: ["PATH": bin.path]))
        XCTAssertNil(GhqClient(environment: [:]))
    }
}
