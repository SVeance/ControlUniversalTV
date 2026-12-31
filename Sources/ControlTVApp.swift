import SwiftUI
import UIKit

@main
struct ControlTVApp: App {
    var body: some Scene {
        WindowGroup {
            RemoteView()
                .preferredColorScheme(.dark)
        }
    }
}

enum TvMode: String, CaseIterable, Identifiable {
    case lg = "Wi-Fi: LG WebOS Smart TV"
    case samsung = "Wi-Fi: Samsung Smart TV"
    case roku = "Wi-Fi: Roku / TCL / Hisense"
    var id: String { rawValue }
}

final class LocalTrustDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

@MainActor
final class TvWifiController: ObservableObject {
    @Published var status: String = "Escribe la IP del TV y toca cualquier botón (ej. VOL +)"

    private let session: URLSession
    private var lgTask: URLSessionWebSocketTask?
    private var lgPointerTask: URLSessionWebSocketTask?
    private var lgConnectedIp: String?
    private var lgRegistered = false
    private var lgReqId = 1

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 6
        self.session = URLSession(configuration: config, delegate: LocalTrustDelegate(), delegateQueue: nil)
    }

    func send(mode: TvMode, ip: String, action: String) {
        let cleanIp = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanIp.isEmpty else {
            status = "Ingresa la IP del televisor"
            return
        }
        status = "Conectando y enviando \(action)..."
        Task {
            do {
                switch mode {
                case .roku:
                    try await sendRoku(ip: cleanIp, action: action)
                case .samsung:
                    try await sendSamsung(ip: cleanIp, action: action)
                case .lg:
                    try await sendLgWebOs(ip: cleanIp, action: action)
                }
            } catch {
                status = "Error: \(error.localizedDescription)"
            }
        }
    }

    private func sendRoku(ip: String, action: String) async throws {
        let map = [
            "POWER": "Power", "INPUT": "InputTuner", "MUTE": "VolumeMute",
            "VOL_UP": "VolumeUp", "VOL_DOWN": "VolumeDown",
            "CH_UP": "ChannelUp", "CH_DOWN": "ChannelDown",
            "UP": "Up", "DOWN": "Down", "LEFT": "Left", "RIGHT": "Right",
            "OK": "Select", "BACK": "Back", "HOME": "Home"
        ]
        guard let key = map[action],
              let url = URL(string: "http://\(ip):8060/keypress/\(key)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        let (_, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "Roku", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Roku respondió \(http.statusCode)"])
        }
        status = "Roku: \(action) enviado"
    }

    private func sendSamsung(ip: String, action: String) async throws {
        let map = [
            "POWER": "KEY_POWER", "INPUT": "KEY_SOURCE", "MUTE": "KEY_MUTE",
            "VOL_UP": "KEY_VOLUP", "VOL_DOWN": "KEY_VOLDOWN",
            "CH_UP": "KEY_CHUP", "CH_DOWN": "KEY_CHDOWN",
            "UP": "KEY_UP", "DOWN": "KEY_DOWN", "LEFT": "KEY_LEFT", "RIGHT": "KEY_RIGHT",
            "OK": "KEY_ENTER", "BACK": "KEY_RETURN", "HOME": "KEY_HOME"
        ]
        guard let key = map[action] else { return }
        let nameB64 = Data("ControlUniversal".utf8).base64EncodedString()
        let savedToken = UserDefaults.standard.string(forKey: "samsung_token_\(ip)")
        let tokenQuery = savedToken.map { "&token=\($0)" } ?? ""

        let urls = [
            "wss://\(ip):8002/api/v2/channels/samsung.remote.control?name=\(nameB64)\(tokenQuery)",
            "ws://\(ip):8001/api/v2/channels/samsung.remote.control?name=\(nameB64)"
        ]

        let payload: [String: Any] = [
            "method": "ms.remote.control",
            "params": [
                "Cmd": "Click",
                "DataOfCmd": key,
                "Option": "false",
                "TypeOfRemote": "SendRemoteKey"
            ]
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? "{}"

        var lastErr: Error = NSError(domain: "Samsung", code: -1, userInfo: [NSLocalizedDescriptionKey: "No conectó al TV Samsung"])
        for urlStr in urls {
            guard let url = URL(string: urlStr) else { continue }
            let ws = session.webSocketTask(with: url)
            ws.resume()
            do {
                try await ws.send(.string(jsonStr))
                let timer = Task {
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                    ws.cancel(with: .normalClosure, reason: nil)
                }
                if let msg = try? await ws.receive(), case .string(let txt) = msg,
                   let data = txt.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let inner = obj["data"] as? [String: Any],
                   let tok = inner["token"] as? String, !tok.isEmpty {
                    UserDefaults.standard.set(tok, forKey: "samsung_token_\(ip)")
                }
                timer.cancel()
                ws.cancel(with: .normalClosure, reason: nil)
                status = "Samsung: \(action) enviado"
                return
            } catch {
                ws.cancel(with: .goingAway, reason: nil)
                lastErr = error
            }
        }
        throw lastErr
    }

    private func sendLgWebOs(ip: String, action: String) async throws {
        if lgTask == null || lgConnectedIp != ip || !lgRegistered {
            try await connectLg(ip: ip)
        }

        let pointerMap = [
            "UP": "UP", "DOWN": "DOWN", "LEFT": "LEFT", "RIGHT": "RIGHT",
            "OK": "ENTER", "BACK": "BACK", "HOME": "HOME"
        ]
        if let btn = pointerMap[action] {
            guard let ptr = lgPointerTask else {
                throw NSError(domain: "LG", code: -1, userInfo: [NSLocalizedDescriptionKey: "Acepta el aviso en el TV LG y reintenta"])
            }
            do {
                try await ptr.send(.string("type:button\nname:\(btn)\n\n"))
                status = "LG WebOS: \(action) enviado"
                return
            } catch {
                lgRegistered = false
                throw error
            }
        }

        var uri = ""
        var payload: [String: Any]? = nil
        switch action {
        case "POWER": uri = "ssap://system/turnOff"
        case "VOL_UP": uri = "ssap://audio/volumeUp"
        case "VOL_DOWN": uri = "ssap://audio/volumeDown"
        case "MUTE": uri = "ssap://audio/setMute"; payload = ["mute": true]
        case "CH_UP": uri = "ssap://tv/channelUp"
        case "CH_DOWN": uri = "ssap://tv/channelDown"
        case "INPUT": uri = "ssap://tv/getExternalInputList"
        default: return
        }

        var req: [String: Any] = ["id": "req_\(lgReqId)", "type": "request", "uri": uri]
        lgReqId += 1
        if let payload = payload { req["payload"] = payload }

        let data = try JSONSerialization.data(withJSONObject: req)
        guard let str = String(data: data, encoding: .utf8), let ws = lgTask else { return }
        do {
            try await ws.send(.string(str))
            status = "LG WebOS: \(action) enviado"
        } catch {
            lgRegistered = false
            throw NSError(domain: "LG", code: -2, userInfo: [NSLocalizedDescriptionKey: "Conexión cerrada, toca el botón de nuevo"])
        }
    }

    private func connectLg(ip: String) async throws {
        lgTask?.cancel(with: .goingAway, reason: nil)
        lgPointerTask?.cancel(with: .goingAway, reason: nil)
        lgTask = nil
        lgPointerTask = nil
        lgRegistered = false
        lgConnectedIp = ip

        let savedKey = UserDefaults.standard.string(forKey: "lg_key_\(ip)")
        var regPayload: [String: Any] = [
            "pairingType": "PROMPT",
            "manifest": [
                "manifestVersion": 1,
                "permissions": [
                    "LAUNCH", "CONTROL_AUDIO", "CONTROL_POWER", "CONTROL_INPUT_TV",
                    "CONTROL_INPUT_MEDIA_PLAYBACK", "CONTROL_MOUSE_AND_KEYBOARD"
                ]
            ]
        ]
        if let key = savedKey { regPayload["client-key"] = key }

        let regMsg: [String: Any] = ["type": "register", "id": "reg_0", "payload": regPayload]
        let regStr = String(data: try JSONSerialization.data(withJSONObject: regMsg), encoding: .utf8) ?? "{}"

        let urls = ["wss://\(ip):3001", "ws://\(ip):3000"]
        var lastErr: Error = NSError(domain: "LG", code: -1, userInfo: [NSLocalizedDescriptionKey: "Sin respuesta del TV LG"])

        for urlStr in urls {
            guard let url = URL(string: urlStr) else { continue }
            let ws = session.webSocketTask(with: url)
            ws.resume()
            let timer = Task {
                try await Task.sleep(nanoseconds: 15_000_000_000)
                ws.cancel(with: .goingAway, reason: nil)
            }
            do {
                try await ws.send(.string(regStr))
                status = "Acepta la solicitud en la pantalla de tu TV LG..."
                while true {
                    let msg = try await ws.receive()
                    if case .string(let txt) = msg,
                       let data = txt.data(using: .utf8),
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        let type = json["type"] as? String ?? ""
                        if type == "registered" {
                            if let p = json["payload"] as? [String: Any],
                               let newKey = p["client-key"] as? String, !newKey.isEmpty {
                                UserDefaults.standard.set(newKey, forKey: "lg_key_\(ip)")
                            }
                            timer.cancel()
                            lgTask = ws
                            lgRegistered = true
                            await setupLgPointer(ws: ws)
                            return
                        } else if type == "error" {
                            let errText = json["error"] as? String ?? "Solicitud rechazada"
                            throw NSError(domain: "LG", code: -3, userInfo: [NSLocalizedDescriptionKey: errText])
                        }
                    }
                }
            } catch {
                timer.cancel()
                ws.cancel(with: .goingAway, reason: nil)
                lastErr = error
            }
        }
        throw lastErr
    }

    private func setupLgPointer(ws: URLSessionWebSocketTask) async {
        let req: [String: Any] = [
            "id": "ptr_req",
            "type": "request",
            "uri": "ssap://com.webos.service.networkinput/getPointerInputSocket"
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: req),
              let str = String(data: data, encoding: .utf8) else { return }
        try? await ws.send(.string(str))
        if let msg = try? await ws.receive(), case .string(let txt) = msg,
           let d = txt.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let p = json["payload"] as? [String: Any],
           let path = p["socketPath"] as? String,
           let ptrUrl = URL(string: path) {
            let ptr = session.webSocketTask(with: ptrUrl)
            ptr.resume()
            lgPointerTask = ptr
        }
    }
}

private let null: URLSessionWebSocketTask? = nil

struct RemoteView: View {
    @StateObject private var controller = TvWifiController()
    @State private var selectedMode: TvMode = .lg
    @AppStorage("last_ip") private var ipAddress: String = "192.168.0.238"

    private let bg = Color(red: 18/255, green: 20/255, blue: 24/255)
    private let surface = Color(red: 30/255, green: 34/255, blue: 42/255)
    private let btnBg = Color(red: 42/255, green: 45/255, blue: 52/255)
    private let accent = Color(red: 0/255, green: 137/255, blue: 123/255)
    private let danger = Color(red: 211/255, green: 47/255, blue: 47/255)

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Text("Control TV Universal")
                    .font(.title2.bold())
                    .foregroundColor(.white)

                Text("Modo Wi-Fi (iPhone no incluye sensor IR)")
                    .font(.footnote)
                    .foregroundColor(.orange)

                Picker("Protocolo", selection: $selectedMode) {
                    ForEach(TvMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity)
                .padding(10)
                .background(surface)
                .cornerRadius(12)

                TextField("IP del TV (ej. 192.168.0.238)", text: $ipAddress)
                    .keyboardType(.numbersAndPunctuation)
                    .padding(12)
                    .background(surface)
                    .cornerRadius(12)
                    .foregroundColor(.white)

                HStack(spacing: 22) {
                    remoteButton("PWR", cmd: "POWER", color: danger)
                    remoteButton("IN", cmd: "INPUT", color: btnBg)
                    remoteButton("MUTE", cmd: "MUTE", color: btnBg)
                }
                .padding(.top, 6)

                HStack(spacing: 42) {
                    rocker(title: "VOL", up: "VOL_UP", down: "VOL_DOWN")
                    rocker(title: "CH", up: "CH_UP", down: "CH_DOWN")
                }

                VStack(spacing: 10) {
                    remoteButton("▲", cmd: "UP", color: btnBg, size: 60)
                    HStack(spacing: 14) {
                        remoteButton("◀", cmd: "LEFT", color: btnBg, size: 60)
                        remoteButton("OK", cmd: "OK", color: accent, size: 68)
                        remoteButton("▶", cmd: "RIGHT", color: btnBg, size: 60)
                    }
                    remoteButton("▼", cmd: "DOWN", color: btnBg, size: 60)
                }

                HStack(spacing: 26) {
                    remoteButton("↩", cmd: "BACK", color: btnBg, size: 60)
                    remoteButton("⌂", cmd: "HOME", color: btnBg, size: 60)
                }

                Text(controller.status)
                    .font(.footnote)
                    .foregroundColor(Color(red: 128/255, green: 203/255, blue: 196/255))
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
            }
            .padding(20)
        }
        .background(bg.ignoresSafeArea())
    }

    private func remoteButton(_ label: String, cmd: String, color: Color, size: CGFloat = 66) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            controller.send(mode: selectedMode, ip: ipAddress, action: cmd)
        } label: {
            Text(label)
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.white)
                .frame(width: size, height: size)
                .background(color)
                .clipShape(Circle())
        }
    }

    private func rocker(title: String, up: String, down: String) -> some View {
        VStack(spacing: 8) {
            remoteButton("+", cmd: up, color: btnBg, size: 58)
            Text(title).font(.caption).foregroundColor(.gray)
            remoteButton("-", cmd: down, color: btnBg, size: 58)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .background(Color(red: 28/255, green: 31/255, blue: 38/255))
        .cornerRadius(34)
    }
}
