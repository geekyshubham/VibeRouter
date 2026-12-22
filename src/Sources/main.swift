import Cocoa

if VibeRouterCLI.shouldRun(arguments: CommandLine.arguments) {
    Task { @MainActor in
        let exitCode = await VibeRouterCLI.run(arguments: CommandLine.arguments)
        exit(exitCode)
    }
    dispatchMain()
} else {
    MainActor.assumeIsolated {
        LegacyMigration.run()
        let delegate = AppDelegate()
        NSApplication.shared.delegate = delegate
        // The app holds its delegate weakly.
        withExtendedLifetime(delegate) { _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv) }
    }
}
