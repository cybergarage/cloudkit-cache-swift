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
                print("Trial mode: \(configuration.effectiveTrialMode.rawValue)")
                print("Stages: \(configuration.effectiveTrialMode.stageSummary)")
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
