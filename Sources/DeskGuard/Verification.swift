import AppKit
import LocalAuthentication
import SwiftUI

/// Covers every screen and asks for Touch ID, the login password or Apple Watch approval.
/// While it is up, app switching, Force Quit, logout, the Dock and the menu bar are disabled, so
/// whoever is at the Mac can only verify or wait for the lock. GuardCore owns the deadline.
final class VerificationController {
    /// true = owner verified; false = cancelled or failed (lock now).
    var onResult: ((Bool) -> Void)?

    private let model = VerificationModel()
    private var windows: [NSWindow] = []
    private var context: LAContext?
    private var timer: Timer?
    private var active = false
    private var activationObserver: NSObjectProtocol?
    /// Separate times another app came forward during this check (bursts within 1 s count once).
    private var intrusions = 0
    private var lastIntrusion = Date.distantPast
    private static let maxIntrusions = 3
    /// Optional log hook (EventLog in the app, the self-test log in diagnostics).
    var log: (String) -> Void = { _ in }

    /// Processes allowed to come to the front during the check: the system authentication UI.
    private static let authUI = ["com.apple.LocalAuthentication", "com.apple.coreautha", "com.apple.SecurityAgent",
                                 "com.apple.CoreAuthUI", "com.apple.AuthenticationServices"]

    var isActive: Bool { active }

    /// `withPhoto`: say so on screen only when a photo really was attached to the alert.
    func start(seconds: Int, withPhoto: Bool) {
        guard !active else { return }
        active = true
        intrusions = 0
        lastIntrusion = .distantPast
        model.alertText = withPhoto ? "The owner of this Mac has been alerted with a photo."
                                    : "The owner of this Mac has been alerted."
        model.deadline = Date().addingTimeInterval(Double(seconds))
        model.status = ""
        model.onVerify = { [weak self] in self?.prompt() }

        NSApp.presentationOptions = [.hideDock, .hideMenuBar, .disableProcessSwitching, .disableForceQuit,
                                     .disableSessionTermination, .disableHideApplication]
        for screen in NSScreen.screens {
            let w = CoverWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
            // Above always-on-top windows of other apps (PiP, sticky notes), below system alerts,
            // so the Touch ID / password prompt still shows on top.
            w.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            w.isReleasedWhenClosed = false
            w.appearance = NSAppearance(named: .darkAqua)   // system label colours read light on black
            w.contentView = NSHostingView(rootView: VerificationView(model: model))
            w.setFrame(screen.frame, display: true)
            w.orderFrontRegardless()
            windows.append(w)
        }
        NSApp.activate()
        windows.first?.makeKey()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.model.now = Date() }
        // The cover blocks switching apps but not opening one (Spotlight, a notification banner).
        // Any other app coming to the front during the check means someone is getting around it: lock.
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, self.active,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            let id = app.bundleIdentifier ?? "pid \(app.processIdentifier)"
            if Self.authUI.contains(where: { id.hasPrefix($0) }) {
                self.log("verification: auth UI \(id) came forward (allowed)")
                return
            }
            // The danger is keystrokes going to another app (opened from Spotlight or a banner)
            // while the cover hides it. Pull the cover back in front at once. Lock if the other app
            // still has focus 1.5 s later, or if apps keep coming forward. Apps that bring
            // themselves forward once (Slack did, 21 Dec) no longer lock the owner out, and closing
            // the password prompt, which hands focus back before the result arrives, still works.
            NSApp.activate()
            self.windows.first?.makeKeyAndOrderFront(nil)
            if Date().timeIntervalSince(self.lastIntrusion) > 1 { self.intrusions += 1 }
            self.lastIntrusion = Date()
            self.log("verification: \(id) came to the front (\(self.intrusions) of \(Self.maxIntrusions)); cover pulled back")
            if self.intrusions >= Self.maxIntrusions {
                self.log("verification: apps keep coming to the front; locking")
                self.report(false)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.active else { return }   // verified (or ended) meanwhile
                let front = NSWorkspace.shared.frontmostApplication
                let frontID = front?.bundleIdentifier ?? ""
                if front?.processIdentifier == ProcessInfo.processInfo.processIdentifier
                    || Self.authUI.contains(where: { frontID.hasPrefix($0) }) { return }
                self.log("verification: \(frontID.isEmpty ? id : frontID) still has focus 1.5 s later; locking")
                self.report(false)
            }
        }
        prompt()
    }

    /// Closes the cover without reporting a result (GuardCore already decided).
    func dismiss() {
        guard active else { return }
        active = false
        timer?.invalidate()
        timer = nil
        if let o = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        activationObserver = nil
        context?.invalidate()   // cancels the system prompt if it is still open
        context = nil
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        NSApp.presentationOptions = []
    }

    private func prompt() {
        guard active else { return }
        context?.invalidate()
        let ctx = LAContext()
        ctx.localizedCancelTitle = "Lock now"
        context = ctx
        var error: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            model.status = "Verification is not available. This Mac will lock."
            report(false)
            return
        }
        model.status = "Waiting for Touch ID or password…"
        // deviceOwnerAuthentication: Touch ID, Apple Watch, or the login password as fallback.
        ctx.evaluatePolicy(.deviceOwnerAuthentication,
                           localizedReason: "confirm you are the owner, or this Mac will lock") { [weak self] ok, err in
            DispatchQueue.main.async {
                guard let self, self.active, ctx === self.context else { return }
                if ok { self.report(true); return }
                switch (err as? LAError)?.code {
                case .systemCancel?, .appCancel?:
                    // The prompt was closed by the system (e.g. focus moved); let them try again.
                    self.model.status = "Click Verify to try again."
                default:
                    // Cancel ("Lock now"), too many failed attempts, or anything else: lock.
                    self.report(false)
                }
            }
        }
    }

    private func report(_ ok: Bool) {
        guard active else { return }
        onResult?(ok)
    }
}

/// Borderless windows cannot become key by default; this one must, to receive the prompt focus.
private final class CoverWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class VerificationModel: ObservableObject {
    @Published var now = Date()
    @Published var status = ""
    var deadline = Date()
    var alertText = "The owner of this Mac has been alerted."
    var onVerify: () -> Void = {}
    var remaining: Int { max(0, Int(deadline.timeIntervalSince(now).rounded(.up))) }
}

private struct VerificationView: View {
    @ObservedObject var model: VerificationModel

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 22) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 88))
                    .foregroundStyle(.white, Color(nsColor: .systemRed))
                Text("Verify it's you")
                    .font(.system(size: 44, weight: .bold))
                    .foregroundStyle(.white)
                Text(model.alertText)
                    .font(.title2)
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                Text("This Mac locks in \(model.remaining) s")
                    .font(.system(size: 30, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Color(nsColor: model.remaining <= 3 ? .systemRed : .systemOrange))
                Button(action: model.onVerify) {
                    Label("Verify with Touch ID or password", systemImage: "touchid")
                        .font(.title3)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                if !model.status.isEmpty {
                    Text(model.status).foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                }
            }
        }
    }
}
