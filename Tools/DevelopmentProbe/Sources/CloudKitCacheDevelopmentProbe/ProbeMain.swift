// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation
import ProbeSupport

@main
struct Main {
    static func main() async {
        do {
            let command = try ProbeCommand(arguments:Array(CommandLine.arguments.dropFirst()))
            let configuration = try ProbeConfiguration.load(from:command.configurationPath)
            try configuration.validate(requireExecution:command.mode == .execute)
            switch command.mode {
            case .plan:
                // Pure validation: no signature inspection or CloudKit object.
                print("PLAN ONLY; no network or record operations")
                print("target private Development zone: \(configuration.zoneName)")
                print("query mode: \(configuration.queryMode?.rawValue ?? "not selected"); optional Date sort: \(configuration.sortDateField != nil)")
                print("Stages: signature/account, fresh empty zone, seed 5 synthetic rows, writeBack restart, writeThrough, online query/projection, atomic group/delete, competing CAS, delta/restart, inventory, optional cleanup")
            case .accountDigest:
                print("Development account SHA256: \(try await accountDigest(configuration:configuration))")
            case .execute:
                try await DevelopmentProbe(configuration:configuration).run()
            }
        } catch {
            printRedactedFailure(error,stage:"entry")
            exit(EXIT_FAILURE)
        }
    }
}
