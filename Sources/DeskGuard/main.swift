import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

#if DESKGUARD_SELFTEST
if CommandLine.arguments.contains("--selftest") {
    let test = SelfTest(args: CommandLine.arguments)
    DispatchQueue.main.async { test.run() }
    app.run()
    exit(0)
}
#endif

let delegate = AppDelegate()
app.delegate = delegate
app.run()
