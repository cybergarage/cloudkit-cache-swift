// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ProbeSupport

final class ProbeSafetyTests: XCTestCase {
    // Pure fixture configuration; these names are never passed to CloudKit.
    private func config(container:String = "iCloud.example.synthetic",
                        zone:String = "CloudKitCacheProbe-AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA",
                        account:String? = String(repeating:"a",count:64),
                        recordType:String = "Example", numberField:String = "number",
                        textField:String = "text", schemaConfirmed:Bool = true, approvedZone:String? = nil) throws -> Data {
        var value: [String:Any] = [
            "containerIdentifier":container,"zoneName":zone,"recordType":recordType,
            "numberField":numberField,"textField":textField,
            "existingDevelopmentSchemaConfirmed":schemaConfirmed,"cleanupOnSuccess":false,
            "approvedZoneName":approvedZone ?? zone
        ]
        value["accountSHA256"] = account ?? NSNull()
        return try JSONSerialization.data(withJSONObject:value)
    }
    private func parse(_ data:Data) throws -> ProbeConfiguration {
        try JSONDecoder().decode(ProbeConfiguration.self,from:data)
    }
    func testExplicitInvocationModesOnly() throws {
        XCTAssertThrowsError(try ProbeCommand(arguments:[]))
        XCTAssertThrowsError(try ProbeCommand(arguments:["--execute"]))
        XCTAssertThrowsError(try ProbeCommand(arguments:["--execute","--config",""]))
        XCTAssertThrowsError(try ProbeCommand(arguments:["--execute","--config","probe.json","--force"]))
        XCTAssertEqual(try ProbeCommand(arguments:["--plan","--config","probe.json"]).mode,.plan)
        XCTAssertEqual(try ProbeCommand(arguments:["--account-digest","--config","probe.json"]).mode,.accountDigest)
        XCTAssertEqual(try ProbeCommand(arguments:["--execute","--config","probe.json"]).mode,.execute)
    }
    func testExactFreshZoneSyntaxAndExistingSchemaConfirmation() throws {
        XCTAssertNoThrow(try parse(config()).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(zone:"defaultZone")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(zone:"CloudKitCacheProbe-AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA-extra")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(zone:"CloudKitCacheProbe-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(schemaConfirmed:false)).validate(requireExecution:true)) {
            XCTAssertEqual($0 as? ProbeFailure,.schemaNotConfirmed)
        }
        XCTAssertNoThrow(try parse(config(account:nil,schemaConfirmed:false)).validate(requireExecution:false))
        XCTAssertThrowsError(try parse(config(account:nil)).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(approvedZone:"CloudKitCacheProbe-BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(account:"not-a-digest")).validate(requireExecution:true))
    }
    func testOnlyExplicitSignedDevelopmentAndExactContainer() throws {
        let identifier = "iCloud.example.synthetic"
        XCTAssertNoThrow(try SignedCloudKitScope(environment:"Development",containers:[identifier],services:["CloudKit"])
                         .requireDevelopment(container:identifier))
        for environment in [nil,"Production","development"] as [String?] {
            XCTAssertThrowsError(try SignedCloudKitScope(environment:environment,containers:[identifier],services:["CloudKit"])
                                 .requireDevelopment(container:identifier))
        }
        XCTAssertThrowsError(try SignedCloudKitScope(environment:"Development",containers:["iCloud.example.other"],services:["CloudKit"])
                             .requireDevelopment(container:identifier))
        XCTAssertThrowsError(try SignedCloudKitScope(environment:"Development",containers:[identifier],services:[])
                             .requireDevelopment(container:identifier))
    }
    func testRejectSystemOrAmbiguousSchemaFields() throws {
        XCTAssertThrowsError(try parse(config(recordType:"Users")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(numberField:"recordName")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(textField:"number")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(textField:"NUMBER")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(numberField:"invalid.field")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(container:"other.example")).validate(requireExecution:true))
    }
    func testRefuseInsecureOrLinkedConfiguration() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CloudKitCacheProbeSafety-\(UUID())")
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,
                                                attributes:[.posixPermissions:0o700])
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = dir.appendingPathComponent("config.json"), link = dir.appendingPathComponent("link.json")
        try config().write(to:file)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        XCTAssertNoThrow(try ProbeConfiguration.load(from:file.path).validate(requireExecution:true))
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:file)
        XCTAssertThrowsError(try ProbeConfiguration.load(from:link.path))
        try FileManager.default.setAttributes([.posixPermissions:0o644],ofItemAtPath:file.path)
        XCTAssertThrowsError(try ProbeConfiguration.load(from:file.path))
    }
}
