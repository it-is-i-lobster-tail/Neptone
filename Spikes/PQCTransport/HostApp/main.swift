// Minimal UIKit host app for the transport spike, built by `run-spike.sh hostapp`
// with swiftc (no Xcode project). It checks the things an XCTest bundle cannot:
// ATS for http://127.0.0.1 in a real app bundle, Keychain + Secure Enclave key
// persistence with an app identity, and the loopback proxy while backgrounded.
//
// Launch arguments: ats | full-audio | full-silent. Results go to stdout as
// "HOST ..." lines and to Documents/host-<mode>.log in the app container.
import AVFoundation
import CryptoKit
import Security
import UIKit

let env = ProcessInfo.processInfo.environment
// Simulator apps are sandboxed: write into the app's Documents (the script
// reads it via `simctl get_app_container ... data`); the server CA arrives
// base64-encoded in SPIKE_SERVER_CA_B64.
let outDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
let mode = CommandLine.arguments.dropFirst().first(where: { !$0.hasPrefix("-") }) ?? "ats"
let base = Int(env["SPIKE_BASE_PORT"] ?? "8440")!
// Physical-device runs: set SPIKE_HOST (Mac LAN IP or name) and SPIKE_SERVER_NAME
// (the server cert's DNS SAN) in the Xcode scheme's environment.
let host = env["SPIKE_HOST"] ?? "127.0.0.1"
let serverName = env["SPIKE_SERVER_NAME"] ?? "localhost"
let logURL = outDir.appendingPathComponent("host-\(mode).log")

func hostLog(_ s: String) {
    let line = String(format: "%.3f HOST[%@] %@", Date().timeIntervalSince1970, mode, s)
    print(line); fflush(stdout); NSLog("%@", line)
    if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(Data((line + "\n").utf8)); try? h.close() }
    else { try? Data((line + "\n").utf8).write(to: logURL) }
}

func describe(_ e: Error) -> String { let n = e as NSError; return "\(n.domain) \(n.code) \"\(n.localizedDescription)\"" }

@MainActor
func waitPlaying(_ p: AVPlayer, _ timeout: Double) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if p.timeControlStatus == .playing && p.currentTime().seconds > 0.3 { return true }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return false
}

@MainActor
final class Runner {
    var player: AVPlayer?
    var transport: NeptoneTransport?
    var timer: Timer?

    func atsProbe() async {
        let ats = Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") ?? "none"
        hostLog("Info.plist NSAppTransportSecurity=\(ats)")
        for host in [host, "localhost"] {
            var r = URLRequest(url: URL(string: "http://\(host):\(base)/media/aac_lc.m4a")!)
            r.setValue("bytes=0-1", forHTTPHeaderField: "Range")
            do {
                let (_, resp) = try await URLSession.shared.data(for: r)
                hostLog("ATS URLSession http://\(host):\(base) -> HTTP \((resp as! HTTPURLResponse).statusCode)")
            } catch { hostLog("ATS URLSession http://\(host):\(base) -> \(describe(error))") }
        }
        let item = AVPlayerItem(url: URL(string: "http://\(host):\(base)/media/aac_lc.m4a")!)
        let p = AVPlayer(playerItem: item)
        p.play()
        let ok = await waitPlaying(p, 8)
        hostLog("ATS AVPlayer http://127.0.0.1:\(base)/media/aac_lc.m4a -> \(ok ? "PLAYING" : "NOT PLAYING: \(item.error.map(describe) ?? "status \(item.status.rawValue)")")")
        p.pause()
    }

    func keyCustody() throws -> any MLDSA65Signer {
        hostLog("SecureEnclave.isAvailable=\(SecureEnclave.isAvailable)")
        let account = "device-key"
        let (ls, existing) = DeviceKeyStore.load(account: account)
        if let existing, let k = try? SecureEnclaveMLDSA65Key(dataRepresentation: existing) {
            hostLog("Keychain: reloaded existing SecureEnclave.MLDSA65 key blob (\(existing.count) B) from previous launch")
            return k
        }
        hostLog("Keychain: no stored key (status \(ls)); creating SecureEnclave.MLDSA65 key")
        let k = try SecureEnclaveMLDSA65Key()
        let st = DeviceKeyStore.save(k.key.dataRepresentation, account: account)
        let (rs, back) = DeviceKeyStore.load(account: account)
        hostLog("Keychain: SecItemAdd(SEP blob \(k.key.dataRepresentation.count) B, AfterFirstUnlockThisDeviceOnly) -> \(st); reload -> \(rs) same=\(back == k.key.dataRepresentation)")
        if let back { let r = try SecureEnclaveMLDSA65Key(dataRepresentation: back); hostLog("Keychain: restored SEP key public key matches=\(r.publicKeyRaw == k.publicKeyRaw)") }
        return k
    }

    func full(playAudio: Bool) async {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
            let key = try keyCustody()
            let uri = "urn:neptone:device:host-app"
            let csr = try CSRBuilder.deviceCSR(uri: uri, signer: key)
            var req = URLRequest(url: URL(string: "http://\(host):\(base)/enroll?name=\(uri)")!)
            req.httpMethod = "POST"; req.httpBody = Data(CSRBuilder.pem(csr, type: "CERTIFICATE REQUEST").utf8)
            let (d, _) = try await URLSession.shared.data(for: req)
            guard let leaf = CSRBuilder.derBlocks(fromPEM: String(decoding: d, as: UTF8.self)).first else { hostLog("enroll failed: \(String(decoding: d, as: UTF8.self))"); return }
            let roots = String(decoding: Data(base64Encoded: env["SPIKE_SERVER_CA_B64"] ?? "") ?? Data(), as: UTF8.self)
            let t = try NeptoneTransport(.init(upstream: "\(host):\(base + 3)", serverName: serverName, serverRootsPEM: roots, clientChainDER: [leaf]), signer: key)
            transport = t
            let (hd, _) = try await URLSession.shared.data(for: t.request("/api/hello"))
            hostLog("transport up on 127.0.0.1:\(t.port) (go \(NeptoneTransport.goVersion)); /api/hello -> \(String(decoding: hd, as: UTF8.self).trimmingCharacters(in: .newlines))")
            try "\(t.port) \(t.token)\n".write(to: outDir.appendingPathComponent("host-proxy.txt"), atomically: true, encoding: .utf8)
            if playAudio {
                let p = AVPlayer(url: t.url("/media/aac_lc.m4a"))
                p.actionAtItemEnd = .none
                player = p
                p.play()
                hostLog("AVPlayer via transport playing=\(await waitPlaying(p, 8))")
                NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { _ in
                    Task { @MainActor in self.player?.seek(to: .zero); self.player?.play() }
                }
            }
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                Task { @MainActor in
                    let st = UIApplication.shared.applicationState
                    let state = st == .active ? "active" : st == .background ? "background" : "inactive"
                    hostLog("tick state=\(state) player.t=\(String(format: "%.1f", self.player?.currentTime().seconds ?? -1)) tcs=\(self.player?.timeControlStatus.rawValue ?? -1)")
                }
            }
        } catch { hostLog("full failed: \(describe(error))") }
    }
}

final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    let runner = MainActor.assumeIsolated { Runner() }
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        hostLog("launched bundle=\(Bundle.main.bundleIdentifier ?? "?")")
        Task { @MainActor in
            switch mode {
            case "ats": await runner.atsProbe(); hostLog("DONE"); exit(0)
            case "full-audio": await runner.full(playAudio: true)
            default: await runner.full(playAudio: false)
            }
        }
        return true
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: ws)
        let vc = UIViewController(); vc.view.backgroundColor = .systemTeal
        w.rootViewController = vc; w.makeKeyAndVisible()
        window = w
    }
    func sceneDidEnterBackground(_ scene: UIScene) { hostLog("didEnterBackground") }
    func sceneWillEnterForeground(_ scene: UIScene) { hostLog("willEnterForeground") }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
