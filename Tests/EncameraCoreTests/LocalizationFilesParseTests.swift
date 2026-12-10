//
//  LocalizationFilesParseTests.swift
//  EncameraCoreTests
//
//  A single syntax error, such as an unescaped quote inside a value, makes
//  the whole table fail to load, and that language silently falls back to
//  English for every string. Parse every source .strings and .stringsdict
//  file so a broken one fails here instead of on users' phones.
//

import XCTest

final class LocalizationFilesParseTests: XCTestCase {

    private static let resourcesURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // EncameraCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // EncameraCore
        .appendingPathComponent("Sources/EncameraCore/Resources")

    private func localizationFiles() throws -> [URL] {
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: Self.resourcesURL, includingPropertiesForKeys: nil),
            "Cannot enumerate \(Self.resourcesURL.path)"
        )
        return enumerator
            .compactMap { $0 as? URL }
            .filter { ["strings", "stringsdict"].contains($0.pathExtension) }
            .sorted { $0.path < $1.path }
    }

    func testEveryLocalizationFileParses() throws {
        let files = try localizationFiles()
        let localizableTables = files.filter { $0.lastPathComponent == "Localizable.strings" }
        XCTAssertGreaterThan(localizableTables.count, 1,
                             "Expected a Localizable.strings per language under \(Self.resourcesURL.path)")

        for file in files {
            let name = "\(file.deletingLastPathComponent().lastPathComponent)/\(file.lastPathComponent)"
            let data = try Data(contentsOf: file)
            do {
                let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                let table = try XCTUnwrap(plist as? [String: Any], "\(name) is not a key/value table")
                XCTAssertFalse(table.isEmpty, "\(name) parsed to an empty table")
            } catch {
                XCTFail("\(name) does not parse: \(error)")
            }
        }
    }
}
