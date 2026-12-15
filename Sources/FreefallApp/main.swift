import AppKit
import Foundation
import FreefallCore
import HUD

// Manual bootstrap (top-level code runs on the main actor).
setvbuf(stdout, nil, _IOLBF, 0)
let launch = LaunchArguments.parse(Array(CommandLine.arguments.dropFirst()))

if !launch.errors.isEmpty {
    for error in launch.errors { FileHandle.standardError.write(Data("freefall: \(error)\n".utf8)) }
    exit(2)
}

if let dir = launch.snapshotHUD {
    exit(CLICommands.snapshotHUD(directory: dir))
}

if launch.selfTest {
    exit(CLICommands.selfTest())
}

if let fixturePath = launch.fixturePath {
    Task { @MainActor in
        let code = await CLICommands.runFixture(path: fixturePath)
        exit(code)
    }
    RunLoop.main.run()
}

if launch.mcpStdio {
    Task { @MainActor in
        let code = await CLICommands.runMCPStdio()
        exit(code)
    }
    RunLoop.main.run()
}

if launch.benchmark {
    let live = launch.live
    Task { @MainActor in
        let code = await CLICommands.runBenchmark(live: live)
        exit(code)
    }
    RunLoop.main.run()
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let appDelegate = AppDelegate(launch: launch)
application.delegate = appDelegate
application.run()
