// SPDX-License-Identifier: Apache-2.0
import CloudKit
import CloudKitCache
import Foundation
import XCTest
@testable import ProbeSupport

final class ProbeSafetyTests: XCTestCase {
    // Pure fixture configuration; these names are never passed to CloudKit.
    private func config(container:String = "iCloud.example.synthetic",
                        zone:String = "CloudKitCacheProbe-AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA",
                        account:String? = String(repeating:"a",count:64),
                        recordType:String = "Example", numberField:String = "number",
                        textField:String = "text", schemaConfirmed:Bool = true, approvedZone:String? = nil,
                        queryMode:String? = "integerRangeSorted", sortDateField:String? = nil, trialMode:String? = nil) throws -> Data {
        var value: [String:Any] = [
            "containerIdentifier":container,"zoneName":zone,"recordType":recordType,
            "numberField":numberField,"textField":textField,
            "existingDevelopmentSchemaConfirmed":schemaConfirmed,"cleanupOnSuccess":false,
            "approvedZoneName":approvedZone ?? zone
        ]
        value["accountSHA256"] = account ?? NSNull()
        value["queryMode"] = queryMode ?? NSNull()
        value["sortDateField"] = sortDateField ?? NSNull()
        value["trialMode"] = trialMode ?? NSNull()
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

    func testExplicitExistingIndexModeAndOptionalDateValidation() throws {
        XCTAssertNoThrow(try parse(config(queryMode:"integerRangeSorted")).validate(requireExecution:true))
        XCTAssertNoThrow(try parse(config(queryMode:"textNonempty")).validate(requireExecution:true))
        XCTAssertNoThrow(try parse(config(queryMode:"textNonempty",sortDateField:"date")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(queryMode:nil)).validate(requireExecution:true))
        XCTAssertNoThrow(try parse(config(queryMode:nil)).validate(requireExecution:false))
        XCTAssertThrowsError(try parse(config(queryMode:"automatic")))
        XCTAssertThrowsError(try parse(config(queryMode:"integerRangeSorted",sortDateField:"date")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(queryMode:"textNonempty",sortDateField:"NUMBER")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(queryMode:"textNonempty",sortDateField:"text")).validate(requireExecution:true))
        XCTAssertThrowsError(try parse(config(queryMode:"textNonempty",sortDateField:"creationDate")).validate(requireExecution:true))
    }

    func testQueryFactoryPreservesRequestedExistingIndexSemantics() throws {
        let integer = try parse(config(queryMode:"integerRangeSorted"))
        let integerQuery = try integer.queryForFixture()
        XCTAssertEqual(integerQuery.recordType,"Example")
        // CKQuery deliberately disables local predicate evaluation. Compare
        // the SDK predicate expression without attempting to enable it.
        XCTAssertEqual(integerQuery.predicate.predicateFormat,
                       NSPredicate(format:"%K >= %@","number",NSNumber(value:0)).predicateFormat)
        XCTAssertEqual(integerQuery.sortDescriptors?.first?.key,"number")
        XCTAssertEqual(integerQuery.sortDescriptors?.first?.ascending,true)
        XCTAssertEqual(integer.fixtureFieldNames,Set(["number","text"]))
        XCTAssertNil(integer.fixtureDate(recordName:"synthetic-a"))
        XCTAssertEqual(integer.expectedQueryOrder,["synthetic-c","synthetic-d","synthetic-e","synthetic-a","synthetic-b"])

        let text = try parse(config(queryMode:"textNonempty"))
        let textQuery = try text.queryForFixture()
        XCTAssertEqual(textQuery.predicate.predicateFormat,
                       NSPredicate(format:"%K != %@","text","").predicateFormat)
        XCTAssertTrue(textQuery.sortDescriptors?.isEmpty ?? true)
        XCTAssertNil(text.expectedQueryOrder)
        XCTAssertEqual(text.fixtureFieldNames,Set(["number","text"]))
        XCTAssertNil(text.fixtureDate(recordName:"synthetic-a"))

        let dated = try parse(config(queryMode:"textNonempty",sortDateField:"date"))
        let datedQuery = try dated.queryForFixture()
        XCTAssertEqual(datedQuery.predicate.predicateFormat,textQuery.predicate.predicateFormat)
        XCTAssertEqual(datedQuery.sortDescriptors?.first?.key,"date")
        XCTAssertEqual(datedQuery.sortDescriptors?.first?.ascending,true)
        XCTAssertEqual(dated.fixtureFieldNames,Set(["number","text","date"]))
        let times = try ["a","b","c","d","e"].map {
            try XCTUnwrap(dated.fixtureDate(recordName:"synthetic-"+$0))
        }
        XCTAssertEqual(times.map(\.timeIntervalSince1970),[1_700_000_000,1_700_000_060,1_700_000_120,1_700_000_180,1_700_000_240])
        XCTAssertNil(dated.fixtureDate(recordName:"unexpected"))
        XCTAssertEqual(dated.expectedQueryOrder,["synthetic-a","synthetic-b","synthetic-c","synthetic-d","synthetic-e"])
    }

    func testSyntheticSDKRecordsOnlyContainExplicitExistingFields() throws {
        let plain = try parse(config(queryMode:"textNonempty"))
        let zone = CKRecordZone.ID(zoneName:plain.zoneName,ownerName:CKCurrentUserDefaultName)
        let dated = try parse(config(queryMode:"textNonempty",sortDateField:"date"))
        for (index,label) in ["a","b","c","d","e"].enumerated() {
            let unordered = try plain.seedRecord(label:label,zone:zone)
            XCTAssertEqual(Set(unordered.allKeys()),Set(["number","text"]))
            XCTAssertEqual((unordered["number"] as? NSNumber)?.int64Value,Int64(index+1))
            XCTAssertEqual(unordered["text"] as? String,"synthetic-"+label)
            XCTAssertNil(unordered["date"])
            let ordered = try dated.seedRecord(label:label,zone:zone)
            XCTAssertEqual(Set(ordered.allKeys()),Set(["number","text","date"]))
            XCTAssertEqual(ordered["date"] as? Date,dated.fixtureDate(recordName:"synthetic-"+label))
            XCTAssertEqual(ordered.recordID.zoneID,zone)
            XCTAssertNil(ordered.recordChangeTag)
        }
        XCTAssertThrowsError(try dated.seedRecord(label:"other",zone:zone))
        XCTAssertThrowsError(try dated.seedRecord(label:"a",zone:.init(zoneName:"OtherZone",ownerName:CKCurrentUserDefaultName)))
        XCTAssertThrowsError(try dated.seedRecord(label:"a",zone:.init(zoneName:plain.zoneName,ownerName:"other-owner")))
    }
    func testAtomicCASRejectionRequiresExactAllFailedResults() throws {
        let a = CKRecord.ID(recordName:"synthetic-a"), e = CKRecord.ID(recordName:"synthetic-e")
        let stale = CKError(.serverRecordChanged), aborted = CKError(.batchRequestFailed)
        let success = CKRecord(recordType:"Example",recordID:e)
        XCTAssertNoThrow(try AtomicCASRejection.validate(saveResults:[a:.failure(stale),e:.failure(aborted)],
                                                         deleteResults:[:],stale:a,other:e))
        for (results, expected) in [
            ([a:.failure(stale),e:.success(success)], ProbeFailure.atomicMixedResult),
            ([a:.success(CKRecord(recordType:"Example",recordID:a)),e:.success(success)], .atomicUnexpectedSuccess),
            ([a:.failure(stale)], .atomicMalformedResult),
            ([a:.failure(stale),e:.failure(CKError(.networkFailure))], .atomicOtherRejection),
            ([a:.failure(aborted),e:.failure(stale)], .atomicOtherRejection)
        ] as [([CKRecord.ID:Result<CKRecord,Error>],ProbeFailure)] {
            XCTAssertThrowsError(try AtomicCASRejection.validate(saveResults:results,deleteResults:[:],stale:a,other:e)) {
                XCTAssertEqual($0 as? ProbeFailure,expected)
            }
        }
        XCTAssertThrowsError(try AtomicCASRejection.validate(saveResults:[a:.failure(stale),e:.failure(aborted)],
                                                             deleteResults:[e:.success(())],stale:a,other:e))
    }

    func testAtomicCASRejectionClassifiesNativeTopLevelErrors() throws {
        let a = CKRecord.ID(recordName:"synthetic-a"), e = CKRecord.ID(recordName:"synthetic-e")
        let stale = CKError(.serverRecordChanged), aborted = CKError(.batchRequestFailed)
        func partial(_ errors: [AnyHashable:Error]) -> CKError {
            CKError(.partialFailure,userInfo:[CKPartialErrorsByItemIDKey:errors])
        }
        XCTAssertNoThrow(try AtomicCASRejection.validate(thrown:stale,stale:a,other:e))
        XCTAssertNoThrow(try AtomicCASRejection.validate(thrown:partial([a:stale,e:aborted]),stale:a,other:e))
        XCTAssertNoThrow(try AtomicCASRejection.validate(thrown:partial([a:stale]),stale:a,other:e))
        XCTAssertThrowsError(try AtomicCASRejection.validate(thrown:CKError(.networkFailure),stale:a,other:e))
        XCTAssertThrowsError(try AtomicCASRejection.validate(thrown:partial([e:stale]),stale:a,other:e))
        XCTAssertThrowsError(try AtomicCASRejection.validate(thrown:partial([a:stale,e:CKError(.networkFailure)]),stale:a,other:e))
        XCTAssertThrowsError(try AtomicCASRejection.validate(thrown:partial([a:stale,"foreign":aborted]),stale:a,other:e))
    }

    func testExplicitNewTrialModeAndBaselineCompatibility() throws {
        let baseline=try parse(config());XCTAssertEqual(baseline.effectiveTrialMode,.baseline)
        XCTAssertNoThrow(try parse(config(trialMode:"baseline")).validate(requireExecution:true))
        let grouped=try parse(config(queryMode:"textNonempty",sortDateField:"date",trialMode:"groupedWriteBack"))
        XCTAssertEqual(grouped.effectiveTrialMode,.groupedWriteBack)
        XCTAssertNoThrow(try grouped.validate(requireExecution:true))
        XCTAssertTrue(grouped.effectiveTrialMode.stageSummary.contains("drop-ACK"))
        XCTAssertFalse(baseline.effectiveTrialMode.stageSummary.contains("drop-ACK"))
        XCTAssertThrowsError(try parse(config(trialMode:"automatic")))
        XCTAssertThrowsError(try parse(config(approvedZone:"CloudKitCacheProbe-BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB",trialMode:"groupedWriteBack")).validate(requireExecution:true))
    }

    func testConflictModeExplicitScopeAndOpaqueRelativeFence() throws {
        let cfg=try parse(config(trialMode:"conflictHandlers"))
        XCTAssertEqual(cfg.effectiveTrialMode,.conflictHandlers)
        XCTAssertNoThrow(try cfg.validate(requireExecution:true))
        XCTAssertTrue(cfg.effectiveTrialMode.stageSummary.contains("lost ACK"))
        XCTAssertThrowsError(try parse(config(approvedZone:"CloudKitCacheProbe-BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB",trialMode:"conflictHandlers")).validate(requireExecution:true))
        let id=RecordID(recordName:"synthetic-a",zoneName:cfg.zoneName,zoneOwnerName:CKCurrentUserDefaultName)
        let peer=RecordID(recordName:"synthetic-b",zoneName:cfg.zoneName,zoneOwnerName:CKCurrentUserDefaultName)
        func draft(_ id:RecordID,_ n:Int64)->RecordDraft {
            .init(id:id,recordType:cfg.recordType,fields:[cfg.numberField:.integer(n),cfg.textField:.string(id.recordName)])
        }
        let handler=ProbeRelativeHandler(numberField:cfg.numberField)
        let increment=ConflictMember(id:id,base:.record(draft(id,10)),ours:draft(id,12),theirs:.record(draft(id,13)),intent:.init(data:Data([2])))
        let unchanged=ConflictMember(id:peer,base:.record(draft(peer,2)),ours:draft(peer,2),theirs:.record(draft(peer,2)))
        XCTAssertEqual(try handler.merge(.init(members:[increment,unchanged])),.merged([draft(id,15),draft(peer,2)]))
        let absent=ConflictMember(id:peer,base:.record(draft(peer,2)),ours:draft(peer,2),theirs:.absent)
        XCTAssertEqual(try handler.merge(.init(members:[increment,absent])),.unresolved)
        let changed=ConflictMember(id:peer,base:.record(draft(peer,2)),ours:draft(peer,2),theirs:.record(draft(peer,3)))
        XCTAssertEqual(try handler.merge(.init(members:[increment,changed])),.unresolved)
    }

    func testGroupedDispatchGuardRejectsWrongScopeIDTypeFieldsAndBase() throws {
        let cfg=try parse(config(queryMode:"textNonempty",sortDateField:"date",trialMode:"groupedWriteBack"))
        let zone=CKRecordZone.ID(zoneName:cfg.zoneName,ownerName:CKCurrentUserDefaultName)
        func request(_ label:String,before:Int64,after:Int64,type:String?=nil,foreign:Bool=false,omitDate:Bool=false,absent:Bool=false)->GroupedProbeFixture.RequestValue {
            let id=RecordID(recordName:"synthetic-"+label,zoneName:foreign ? "OtherZone":zone.zoneName,zoneOwnerName:zone.ownerName)
            var initial:[String:RecordValue]=[cfg.numberField:.integer(before),cfg.textField:.string(id.recordName)]
            if !omitDate,let date=cfg.fixtureDate(recordName:id.recordName){initial["date"] = .date(date)}
            var desired=initial;desired[cfg.numberField] = .integer(after)
            let base=RecordSnapshot(id:id,recordType:type ?? cfg.recordType,changeTag:"synthetic-original-tag",systemFields:Data([1]),fields:initial)
            return .init(draft:.init(id:id,recordType:type ?? cfg.recordType,fields:desired),base:absent ? .confirmedAbsent:.existing(base))
        }
        let a=request("a",before:1,after:1),e=request("e",before:5,after:55)
        func validate(_ rows:[GroupedProbeFixture.RequestValue],_ z:CKRecordZone.ID=zone,_ configuration:ProbeConfiguration=cfg)throws {
            try GroupedProbeFixture.validateRequestValues(rows,config:configuration,zone:z,original:["a":1,"e":5],desired:["a":1,"e":55])
        }
        XCTAssertNoThrow(try validate([a,e]))
        XCTAssertThrowsError(try validate([a]))
        XCTAssertThrowsError(try validate([a,a]))
        XCTAssertThrowsError(try validate([a,request("b",before:5,after:55)]))
        XCTAssertThrowsError(try validate([a,request("e",before:5,after:55,foreign:true)]))
        XCTAssertThrowsError(try validate([a,request("e",before:5,after:55,type:"OtherType")]))
        XCTAssertThrowsError(try validate([a,request("e",before:5,after:55,omitDate:true)]))
        XCTAssertThrowsError(try validate([a,request("e",before:5,after:55,absent:true)]))
        XCTAssertThrowsError(try validate([request("a",before:1,after:2),e])) // fence must be unchanged
        XCTAssertThrowsError(try validate([a,request("e",before:4,after:55)]))
        XCTAssertThrowsError(try validate([a,e],.init(zoneName:zone.zoneName,ownerName:"other")))
        XCTAssertThrowsError(try validate([a,e],zone,parse(config(queryMode:"textNonempty",sortDateField:"date"))))
        XCTAssertEqual(GroupedProbeFixture.finalValues,["a":41,"b":12,"c":13,"d":44,"e":5])
    }

}
