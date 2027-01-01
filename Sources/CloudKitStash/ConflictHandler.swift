// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Opaque, domain-specific operation metadata. The cache never interprets it.
public struct ConflictIntent: Codable, Equatable, Sendable {
    public let data: Data
    public init(data: Data) { self.data = data }
}

/// Unversioned complete user fields, explicit absence, or an unknown base.
/// These values must never be mistaken for authoritative change tags.
public enum ConflictAncestor: Codable, Equatable, Sendable {
    case record(RecordDraft)
    case absent
    case unknown

    init(_ base: SaveBase) {
        switch base {
        case .existing(let snapshot): self = .record(.init(snapshot: snapshot))
        case .confirmedAbsent: self = .absent
        }
    }
}

public struct ConflictMember: Equatable, Sendable {
    public let id: RecordID
    public let base: ConflictAncestor
    public let ours: RecordDraft
    public let theirs: ConflictAncestor
    public let intent: ConflictIntent?
    public init(id: RecordID, base: ConflictAncestor, ours: RecordDraft, theirs: ConflictAncestor, intent: ConflictIntent? = nil) {
        self.id = id; self.base = base; self.ours = ours; self.theirs = theirs; self.intent = intent
    }
}

public struct ConflictContext: Equatable, Sendable {
    public let members: [ConflictMember]
    public init(members: [ConflictMember]) { self.members = members }
}

public enum ConflictResolution: Equatable, Sendable {
    case merged([RecordDraft])
    case useServer
    case unresolved
}

public protocol ConflictHandler: Sendable {
    func merge(_ context: ConflictContext) throws -> ConflictResolution
}

public struct RejectConflictHandler: ConflictHandler {
    public init() {}
    public func merge(_ context: ConflictContext) throws -> ConflictResolution { .unresolved }
}

public struct OursConflictHandler: ConflictHandler {
    public init() {}
    public func merge(_ context: ConflictContext) throws -> ConflictResolution {
        guard context.members.allSatisfy({ $0.theirs != .unknown }) else { return .unresolved }
        return .merged(context.members.map(\.ours))
    }
}

public struct TheirsConflictHandler: ConflictHandler {
    public init() {}
    public func merge(_ context: ConflictContext) throws -> ConflictResolution {
        guard context.members.allSatisfy({ $0.theirs != .unknown }) else { return .unresolved }
        return .useServer
    }
}
