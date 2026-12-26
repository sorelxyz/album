// RollHelper: the launch agent that hosts the engine behind XPC on the Mach service
// `app.roll.Roll.Helper`. The app registers it with SMAppService, only in a build signed with a team
// (see `EngineSelection` in the app).
//
// It also serves the Finder folder's read-only service on `<team>.app.roll.finder` (`FinderXPCServer`), a
// name inside the app group `<team>.app.roll`, so the sandboxed File Provider extension may look it up. That
// listener accepts only the extension signed by the same team, and it can only list and open originals.
//
// The helper accepts only the app signed by its own team (`RollXPC.clientRequirement`). Without a
// team in its own signature (an ad-hoc build) it refuses every client, logs why, and does not start
// the engine: an engine that nobody can reach must not write the catalog next to the app's own.
//
// `RollHelper --config <path>` uses another config file (for manual checks); the default is
// ~/Library/Application Support/Roll/config.json.
import Foundation
import os
import RollCrypto
import RollEngine

let log = Logger(subsystem: "app.roll.Roll.Helper", category: "main")

func loadConfig() throws -> EngineConfig {
    let arguments = CommandLine.arguments
    if let index = arguments.firstIndex(of: "--config"), index + 1 < arguments.count {
        return try EngineConfig.load(from: URL(fileURLWithPath: arguments[index + 1]))
    }
    return try EngineConfig.loadDefault()
}

log.notice("RollHelper build \(RollBuild.current, privacy: .public) starts.")
let teamID = RollXPC.ownTeamID()
let server: XPCEngineServer
var finderServer: FinderXPCServer?
var termination: (any DispatchSourceSignal)?
if let teamID, RollXPC.clientRequirement(teamID: teamID) != nil {
    do {
        let config = try loadConfig()
        let engine = try Engine(config: config, keyVault: KeyVault.forThisProcess())
        server = XPCEngineServer(engine: engine, machServiceName: RollXPC.machServiceName, teamID: teamID)
        server.resume()
        if let finderService = RollFinderXPC.serviceName(teamID: teamID) {
            let finder = FinderXPCServer(source: engine, machServiceName: finderService, teamID: teamID)
            finder.resume()
            finderServer = finder
            log.notice("RollHelper serves the Finder folder on \(finderService, privacy: .public)")
        }
        Task { await engine.start() }
        // launchd asks with SIGTERM (an update of the app, a restart of the Mac) and waits as long as `ExitTimeOut` in the
        // helper's plist says. The engine can be encoding a video: that has to end properly, never with the process. Nothing
        // else holds it longer than 15 seconds. `@Sendable`: without it the closure belongs to the main actor, as everything in this
        // file, and the process traps when the signal arrives on another queue.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        source.setEventHandler { @Sendable in
            log.notice("RollHelper stops.")
            Task {
                await engine.stopForExit()
                exit(0)
            }
        }
        source.resume()
        termination = source
        log.notice("RollHelper (team \(teamID, privacy: .public)) is listening on \(RollXPC.machServiceName, privacy: .public)")
    } catch {
        // A config that exists but cannot be read is never replaced; launchd restarts the helper later.
        log.fault("RollHelper could not start: \(error.localizedDescription, privacy: .public)")
        exit(1)
    }
} else {
    // No engine: the listener only answers "no" (and logs why), so launchd's KeepAlive has nothing to restart.
    server = XPCEngineServer(refusingEveryClientOn: RollXPC.machServiceName)
    server.resume()
}
dispatchMain()
