import Foundation
import Security
import SwiftUI

/// Non-secret options live in UserDefaults; the ntfy topic, token and Slack webhook in the Keychain.
final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard

    @Published var autoArmOnIdle: Bool { didSet { d.set(autoArmOnIdle, forKey: "autoArmOnIdle") } }
    @Published var idleMinutes: Int { didSet { d.set(idleMinutes, forKey: "idleMinutes") } }
    @Published var watchWhenLocked: Bool { didSet { d.set(watchWhenLocked, forKey: "watchWhenLocked") } }
    @Published var lockedGraceSeconds: Int { didSet { d.set(lockedGraceSeconds, forKey: "lockedGraceSeconds") } }
    @Published var inputTriggers: Bool { didSet { d.set(inputTriggers, forKey: "inputTriggers") } }
    @Published var detectBlockedCamera: Bool { didSet { d.set(detectBlockedCamera, forKey: "detectBlockedCamera") } }
    @Published var speakWarning: Bool { didSet { d.set(speakWarning, forKey: "speakWarning") } }
    /// Off by default: photos pass through the ntfy server unencrypted, so sending them is opt-in.
    @Published var sendPhotos: Bool { didSet { d.set(sendPhotos, forKey: "sendPhotos") } }
    /// In the Keychain with the topic: other processes can edit UserDefaults, and a changed server
    /// would receive the topic, the token and the photos.
    @Published var ntfyServer: String
    /// Camera the user picked; empty means automatic.
    @Published var cameraID: String { didSet { d.set(cameraID, forKey: "cameraID") } }
    /// Result of the last automatic probe, and the set of cameras it was run with.
    var autoCameraID: String { get { d.string(forKey: "autoCameraID") ?? "" } set { d.set(newValue, forKey: "autoCameraID") } }
    var autoCameraSetKey: String { get { d.string(forKey: "autoCameraSetKey") ?? "" } set { d.set(newValue, forKey: "autoCameraSetKey") } }

    @Published var ntfyTopic: String
    @Published var ntfyToken: String
    @Published var slackWebhook: String

    private init() {
        d.register(defaults: [
            "autoArmOnIdle": true, "idleMinutes": 1, "watchWhenLocked": true, "lockedGraceSeconds": 15,
            "inputTriggers": true, "detectBlockedCamera": true, "speakWarning": true, "sendPhotos": false,
        ])
        autoArmOnIdle = d.bool(forKey: "autoArmOnIdle")
        idleMinutes = d.integer(forKey: "idleMinutes")
        watchWhenLocked = d.bool(forKey: "watchWhenLocked")
        lockedGraceSeconds = d.integer(forKey: "lockedGraceSeconds")
        inputTriggers = d.bool(forKey: "inputTriggers")
        detectBlockedCamera = d.bool(forKey: "detectBlockedCamera")
        speakWarning = d.bool(forKey: "speakWarning")
        sendPhotos = d.bool(forKey: "sendPhotos")
        let storedServer = Keychain.get("ntfyServer")
        ntfyServer = storedServer.isEmpty ? "https://ntfy.sh" : storedServer
        d.removeObject(forKey: "ntfyServer")   // drop the old, unprotected copy
        cameraID = d.string(forKey: "cameraID") ?? ""
        ntfyTopic = Keychain.get("ntfyTopic")
        ntfyToken = Keychain.get("ntfyToken")
        slackWebhook = Keychain.get("slackWebhook")
    }

    /// Returns false if any Keychain write failed.
    @discardableResult
    func saveSecrets() -> Bool {
        let server = ntfyServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let s0 = Keychain.set("ntfyServer", server == "https://ntfy.sh" ? "" : server)
        let a = Keychain.set("ntfyTopic", ntfyTopic.trimmingCharacters(in: .whitespacesAndNewlines))
        let b = Keychain.set("ntfyToken", ntfyToken.trimmingCharacters(in: .whitespacesAndNewlines))
        let c = Keychain.set("slackWebhook", slackWebhook.trimmingCharacters(in: .whitespacesAndNewlines))
        return s0 && a && b && c
    }

    /// ntfy topic rules: 1-64 of A-Z a-z 0-9 _ -. Anything else could change the request path.
    static func isValidTopic(_ t: String) -> Bool {
        !t.isEmpty && t.count <= 64 && t.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    static func randomTopic() -> String {
        let chars = Array("abcdefghijkmnopqrstuvwxyz23456789")
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return "deskguard-" + String(bytes.map { chars[Int($0) % chars.count] })
    }
}

enum Keychain {
    private static let service = "local.deskguard"

    static func get(_ key: String) -> String {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: key, kSecReturnData as String: true,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Updates in place, so a failed write never deletes the old value.
    @discardableResult
    static func set(_ key: String, _ value: String) -> Bool {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if value.isEmpty {
            let st = SecItemDelete(q as CFDictionary)
            return st == errSecSuccess || st == errSecItemNotFound
        }
        let data = Data(value.utf8)
        let st = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if st == errSecSuccess { return true }
        guard st == errSecItemNotFound else { return false }
        var add = q
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

struct SettingsView: View {
    @ObservedObject var s = Settings.shared
    var onTest: () -> Void
    /// Runs the camera probe; the callback gets a one-line summary.
    var onFindCamera: (@escaping (String) -> Void) -> Void
    @State private var cameras: [(id: String, name: String)] = []
    @State private var probeText: String?
    @State private var probing = false
    @State private var saveResult: String?

    @discardableResult
    private func save() -> Bool {
        s.ntfyTopic = s.ntfyTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.ntfyTopic.isEmpty && !Settings.isValidTopic(s.ntfyTopic) {
            saveResult = "Topic may only use letters, digits, - and _ (max 64)"
            return false
        }
        let ok = s.saveSecrets()
        saveResult = ok ? "Saved" : "Could not save to Keychain"
        return ok
    }

    var body: some View {
        Form {
            Section {
                TextField("Server", text: $s.ntfyServer)
                HStack {
                    TextField("Topic", text: $s.ntfyTopic)
                    Button("Generate") { s.ntfyTopic = Settings.randomTopic() }
                }
                SecureField("Access token (optional)", text: $s.ntfyToken)
            } header: {
                Text("Phone alerts (ntfy)")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Install the free ntfy app ([iPhone](https://apps.apple.com/app/ntfy/id1625396347) or [Android](https://play.google.com/store/apps/details?id=io.heckel.ntfy)), tap +, and subscribe to this exact topic. Anyone who knows the topic can read the alerts, so treat it like a password.")
                    Text("[Setup guide](https://github.com/punithbm/deskguard#phone-alerts)")
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Section("Slack (optional, text only)") {
                SecureField("Incoming webhook URL", text: $s.slackWebhook)
            }
            Section {
                Picker("Camera", selection: $s.cameraID) {
                    Text("Automatic (best view of you)").tag("")
                    ForEach(cameras, id: \.id) { c in Text(c.name).tag(c.id) }
                }
                HStack {
                    Button(probing ? "Testing cameras…" : "Find best camera now") {
                        probing = true
                        probeText = nil
                        onFindCamera { text in probeText = text; probing = false }
                    }
                    .disabled(probing)
                    if let probeText { Text(probeText).font(.caption).foregroundStyle(.secondary) }
                }
            } header: {
                Text("Camera")
            } footer: {
                Text("Sit as you normally do. Automatic tests each camera when you press Arm now and keeps the one that sees your face best. It tests again when cameras are plugged in or out. The iPhone camera is skipped.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Arming") {
                Toggle("Arm automatically when idle", isOn: $s.autoArmOnIdle)
                Stepper("Idle time: \(s.idleMinutes) min", value: $s.idleMinutes, in: 1...30)
                Toggle("Watch the lock screen while locked", isOn: $s.watchWhenLocked)
                Stepper("Time to verify it's you: \(s.lockedGraceSeconds) s",
                        value: $s.lockedGraceSeconds, in: 3...60)
            }
            Section("Triggers") {
                Toggle("Keyboard or trackpad use while armed", isOn: $s.inputTriggers)
                Toggle("Camera covered while armed", isOn: $s.detectBlockedCamera)
                Toggle("Speak a warning when it locks", isOn: $s.speakWarning)
            }
            Section {
                Toggle("Attach a photo of the person to alerts", isOn: $s.sendPhotos)
            } header: {
                Text("Privacy")
            } footer: {
                Text("Photos are not end-to-end encrypted. On ntfy.sh they are kept for about 12 hours at a private link; anyone who knows your topic can see them. Self-host ntfy for full control.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                Button("Save and send test alert") { if save() { onTest() } }
                if let saveResult { Text(saveResult).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 880)
        .onAppear { cameras = Cameras.all().map { ($0.uniqueID, $0.localizedName) } }
        .padding(.bottom, 8)
    }
}
