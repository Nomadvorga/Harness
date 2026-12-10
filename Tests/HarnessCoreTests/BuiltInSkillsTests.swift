import Foundation
import XCTest
@testable import HarnessCore

final class BuiltInSkillsTests: XCTestCase {
    func testAllShippedDocumentsAndReferencesAreBundledAndDiscoverable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try WorkspaceService(root: root)
        let executor = ExtendedToolExecutor(workspace: workspace)
        let catalog = try await executor.listSkills()
        XCTAssertEqual(Set(catalog.map(\.name)), Set(["dsh-doc", "goal-grill", "ios-environment", "mini-apps", "office", "office-tools"]))
        for skill in catalog {
            XCTAssertTrue(BuiltInSkills.contains(skill))
            let document = try BuiltInSkills.read(name: skill.name)
            XCTAssertGreaterThan(document.count, 100)
            for path in try BuiltInSkills.resources(name: skill.name) {
                let result = try await executor.execute(name: "skill_resource", arguments: ["name": .string(skill.name), "path": .string(path), "limit": .number(31)])
                let fields = try JSONDecoder().decode([String: JSONValue].self, from: Data(result.utf8))
                XCTAssertEqual(fields["truncated"], .bool(true))
                XCTAssertEqual(fields["next_offset"], .number(31))
            }
        }
    }

    func testWorkspaceSkillOverridesShippedIDWithoutChangingBundle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try WorkspaceService(root: root)
        _ = try await workspace.write(path: ".harness/skills/office/SKILL.md", content: "Custom office guidance")
        let executor = ExtendedToolExecutor(workspace: workspace)
        let catalog = try await executor.listSkills()
        XCTAssertEqual(catalog.filter { $0.name == "office" }.count, 1)
        let result = try await executor.execute(name: "skill", arguments: ["name": .string("office")])
        let fields = try JSONDecoder().decode([String: JSONValue].self, from: Data(result.utf8))
        XCTAssertEqual(fields["source"], .string("workspace"))
        XCTAssertEqual(fields["resources"], .array([]))
        let listing = try await executor.execute(name: "list_skills", arguments: [:])
        let listingFields = try JSONDecoder().decode([String: JSONValue].self, from: Data(listing.utf8))
        guard case .array(let entries)? = listingFields["skills"] else { return XCTFail("Missing skills") }
        XCTAssertEqual(entries.first { $0.objectValue?["name"] == .string("office") }?.objectValue?["resources"], .array([]))
        XCTAssertEqual(fields["content"], .string("Custom office guidance"))
        XCTAssertNotEqual(try BuiltInSkills.read(name: "office"), "Custom office guidance")
    }

    func testResourceTraversalAndUnknownNamesAreRejected() throws {
        for path in ["../SKILL.md", "/etc/passwd", "references/../../SKILL.md", "missing.md"] {
            XCTAssertThrowsError(try BuiltInSkills.read(name: "office", path: path))
        }
        XCTAssertThrowsError(try BuiltInSkills.read(name: "../office"))
    }
}
