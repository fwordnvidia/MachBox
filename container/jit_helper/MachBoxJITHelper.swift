// SPDX-License-Identifier: GPL-3.0-or-later WITH MachBox-Linking-Runtime-Exception
// Classic App Extension for MachBox Built-in StikJIT (com.apple.ar.viewer).

import Foundation
#if !targetEnvironment(simulator) && canImport(StikJIT)
import StikJIT
#endif

#if targetEnvironment(simulator) || !canImport(StikJIT)
private struct DDIPaths {
    static func `default`(in directory: URL) -> DDIPaths { DDIPaths() }
}

private enum StikJIT {
    enum Script {
        case universal
        case customBase64(String)
    }
    struct Configuration {
        var deviceAddress: String
        var rsdPort: UInt16
        var connectionTimeout: TimeInterval
        static var `default`: Configuration {
            Configuration(deviceAddress: "10.7.0.1", rsdPort: 49152, connectionTimeout: 5)
        }
    }
    struct DeviceSecurityState { let isTXMPresent: Bool? }
    enum PreparationStage { case unavailable }
    enum JITReadiness {
        case unreachable(reason: String)
        case preparationFailed(reason: String)
        case ready(DeviceSecurityState)
    }

    static var isTXMPresent: Bool? { nil }
    static func prepareDevice(pairingFile: URL,
                              paths: DDIPaths,
                              configuration: Configuration = .default,
                              progress: (PreparationStage) -> Void) -> JITReadiness {
        .unreachable(reason: "Built-in JIT is only supported on physical iOS devices.")
    }
    static func enableJIT(targetPID: Int32,
                          pairingFile: URL,
                          ddiPaths: DDIPaths,
                          configuration: Configuration = .default,
                          script: Script,
                          forceScript: Bool,
                          preparationProgress: (PreparationStage) -> Void,
                          progress: (String) -> Void) throws {
        throw NSError(domain: "MachBoxJITHelper", code: 100, userInfo: [
            NSLocalizedDescriptionKey: "Built-in JIT is only supported on physical iOS devices."
        ])
    }
    static func resetCachedDDI(at paths: DDIPaths) throws {}
    static func isDDIMounted(pairingFile: URL, configuration: Configuration = .default) throws -> Bool { false }
}
#endif

private struct MachBoxJITRequest: Codable {
    static let itemKey = "machbox-jit-request"

    enum Operation: String, Codable {
        case prepare
        case enable
        case resetDDI
    }

    let operation: Operation
    let targetPID: Int32?
    let pairingData: Data?
    let scriptBase64: String?
    let deviceAddress: String?
    let rsdPort: UInt16?
    let localWgEnabled: Bool?
    let localWgServerPrivateKey: String?
    let localWgClientPublicKey: String?
    let localWgPort: UInt16?
    let localWgClientIP: String?
    let localWgLoopbackIP: String?
    let appGroupID: String?
}

private struct MachBoxJITResponse: Codable {
    static let itemKey = "machbox-jit-response"

    let success: Bool
    let message: String
    let txmPresent: Bool?
}

private enum MachBoxJITWork {
    static let queue = DispatchQueue(label: "com.macosgametoios.machbox.jit-helper")
    private static let attachLock = NSLock()
    private static var attaching = false

    static func withCleanAttachGuard<T>(deadlineUptime: TimeInterval?, _ body: () throws -> T) throws -> T {
        attachLock.lock()
        if let deadline = deadlineUptime {
            let now = ProcessInfo.processInfo.systemUptime
            if now >= deadline {
                attachLock.unlock()
                NSLog("[MachBoxJITHelper] deadlineUptime exceeded (now=%.3f >= deadline=%.3f); aborting attach cleanly",
                      now, deadline)
                throw NSError(domain: "MachBoxJITHelper", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "JIT handshake deadline exceeded before attach."
                ])
            }
        }
        attaching = true
        defer {
            attaching = false
            attachLock.unlock()
            NSLog("[MachBoxJITHelper] clean detach completed")
        }
        return try body()
    }

    static func retryInstalledCryptex<T>(verifyMounted: () throws -> Bool,
                                        operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch {
            let msg = error.localizedDescription.lowercased()
            guard msg.contains("cryptexd("),
                  msg.contains("routine: \"install\""),
                  msg.contains("system: cryptex already exists:"),
                  msg.contains("com.apple.security.cryptex: 17)"),
                  (try? verifyMounted()) == true else {
                throw error
            }
            NSLog("[MachBoxJITHelper] DDI cryptex already mounted; retrying once")
            return try operation()
        }
    }

    static func resolveLocalWgConfig(_ request: MachBoxJITRequest) -> (serverPriv: String, clientPub: String, port: UInt16, clientIP: String, loopbackIP: String)? {
        let port = (request.localWgPort ?? 0) > 0 ? request.localWgPort! : 51821
        let clientIP = (request.localWgClientIP?.isEmpty == false) ? request.localWgClientIP! : "10.7.0.2"
        let loopbackIP = (request.localWgLoopbackIP?.isEmpty == false) ? request.localWgLoopbackIP! : "10.7.0.1"

        if let sPriv = request.localWgServerPrivateKey, !sPriv.isEmpty,
           let cPub = request.localWgClientPublicKey, !cPub.isEmpty {
            return (sPriv, cPub, port, clientIP, loopbackIP)
        }
        if let groupID = request.appGroupID, !groupID.isEmpty,
           let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
            let cfgURL = groupURL.appendingPathComponent("MachBoxLocalWG/server_config.json")
            if let data = try? Data(contentsOf: cfgURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let sPriv = obj["serverPrivateKey"] as? String, !sPriv.isEmpty,
               let cPub = obj["clientPublicKey"] as? String, !cPub.isEmpty {
                let jsonPort = (obj["port"] as? NSNumber)?.uint16Value ?? port
                let jsonClientIP = (obj["clientIP"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? clientIP
                let jsonLoopbackIP = (obj["loopbackIP"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? loopbackIP
                return (sPriv, cPub, jsonPort > 0 ? jsonPort : port, jsonClientIP, jsonLoopbackIP)
            }
        }
        return nil
    }

    private static func readLocalWgStats(_ handle: UnsafeMutableRawPointer?) -> (rx: UInt64, hsOk: UInt64, decErr: UInt64, reflected: UInt64)? {
        guard let h = handle else { return nil }
        var rx: UInt64 = 0
        var hsOk: UInt64 = 0
        var decErr: UInt64 = 0
        var reflected: UInt64 = 0
        guard machbox_wg_local_stats(h, &rx, &hsOk, &decErr, &reflected) == 0 else { return nil }
        return (rx, hsOk, decErr, reflected)
    }

    static func handle(_ request: MachBoxJITRequest, deadlineUptime: TimeInterval?) -> MachBoxJITResponse {
        let fm = FileManager.default
        let root = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StikJIT", isDirectory: true)
        let paths = DDIPaths.default(in: root)
        var wgHandle: UnsafeMutableRawPointer? = nil
        var boundWgPort: UInt16 = (request.localWgPort ?? 0) > 0 ? request.localWgPort! : 51821

        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            if request.operation == .resetDDI {
                try StikJIT.resetCachedDDI(at: paths)
                return MachBoxJITResponse(success: true,
                                          message: "Developer Disk Image cache reset.",
                                          txmPresent: StikJIT.isTXMPresent)
            }

            guard let pairingData = request.pairingData, !pairingData.isEmpty else {
                throw NSError(domain: "MachBoxJITHelper", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Missing pairing file data."
                ])
            }
            let pairingURL = root.appendingPathComponent("pairingFile-\(UUID().uuidString).plist")
            try pairingData.write(to: pairingURL, options: .atomic)
            defer { try? fm.removeItem(at: pairingURL) }

            if request.localWgEnabled == true {
                guard let wgCfg = resolveLocalWgConfig(request) else {
                    throw NSError(domain: "MachBoxJITHelper", code: 5, userInfo: [
                        NSLocalizedDescriptionKey: "Local WireGuard enabled but keys are missing."
                    ])
                }
                var errBuf = [CChar](repeating: 0, count: 256)
                wgHandle = wgCfg.serverPriv.withCString { sPrivPtr in
                    wgCfg.clientPub.withCString { cPubPtr in
                        wgCfg.clientIP.withCString { cliPtr in
                            wgCfg.loopbackIP.withCString { loPtr in
                                machbox_wg_local_start(sPrivPtr, cPubPtr, cliPtr, loPtr, wgCfg.port, &errBuf, errBuf.count)
                            }
                        }
                    }
                }
                if wgHandle == nil {
                    let errMsg = String(cString: errBuf)
                    throw NSError(domain: "MachBoxJITHelper", code: 6, userInfo: [
                        NSLocalizedDescriptionKey: errMsg.isEmpty ? "Failed to bind 127.0.0.1:\(wgCfg.port)." : errMsg
                    ])
                }
                let boundPort = machbox_wg_local_bound_port(wgHandle)
                boundWgPort = boundPort
                NSLog("[MachBoxJITHelper] local WG reflector bound on 127.0.0.1:%u", boundPort)
            }
            defer {
                if let h = wgHandle {
                    if let s = readLocalWgStats(h) {
                        NSLog("[MachBoxJITHelper] local WG reflector stopping rx=%llu hs=%llu err=%llu ref=%llu",
                              s.rx, s.hsOk, s.decErr, s.reflected)
                    }
                    machbox_wg_local_stop(h)
                    wgHandle = nil
                    NSLog("[MachBoxJITHelper] local WG reflector stopped cleanly")
                }
            }

            let cfg = StikJIT.Configuration(
                deviceAddress: (request.deviceAddress?.isEmpty == false) ? request.deviceAddress! : "10.7.0.1",
                rsdPort: request.rsdPort ?? 49152,
                connectionTimeout: 6
            )

            do {
                switch request.operation {
                case .prepare:
                    let readiness = try retryInstalledCryptex(verifyMounted: {
                        try StikJIT.isDDIMounted(pairingFile: pairingURL, configuration: cfg)
                    }) {
                        let state = StikJIT.prepareDevice(pairingFile: pairingURL, paths: paths, configuration: cfg) { stage in
                            NSLog("[MachBoxJITHelper] prepare: %@", String(describing: stage))
                        }
                        if case .preparationFailed(let reason) = state {
                            throw NSError(domain: "MachBoxJITHelper", code: 3, userInfo: [
                                NSLocalizedDescriptionKey: reason
                            ])
                        }
                        return state
                    }
                    switch readiness {
                    case .ready(let sec):
                        return MachBoxJITResponse(
                            success: true,
                            message: "Target device reachable and Developer Disk Image is ready.",
                            txmPresent: sec.isTXMPresent
                        )
                    case .unreachable(let reason), .preparationFailed(let reason):
                        throw NSError(domain: "MachBoxJITHelper", code: 3, userInfo: [
                            NSLocalizedDescriptionKey: reason
                        ])
                    @unknown default:
                        return MachBoxJITResponse(
                            success: false,
                            message: "StikJIT returned an unknown preparation state.",
                            txmPresent: StikJIT.isTXMPresent
                        )
                    }

                case .enable:
                    guard let targetPID = request.targetPID, targetPID > 0 else {
                        throw NSError(domain: "MachBoxJITHelper", code: 2, userInfo: [
                            NSLocalizedDescriptionKey: "Invalid target PID."
                        ])
                    }
                    let script: StikJIT.Script
                    let forceScript: Bool
                    if let b64 = request.scriptBase64, !b64.isEmpty {
                        script = .customBase64(b64)
                        forceScript = true
                    } else {
                        script = .universal
                        forceScript = false
                    }
                    try withCleanAttachGuard(deadlineUptime: deadlineUptime) {
                        try retryInstalledCryptex(verifyMounted: {
                            try StikJIT.isDDIMounted(pairingFile: pairingURL, configuration: cfg)
                        }) {
                            try StikJIT.enableJIT(
                                targetPID: targetPID,
                                pairingFile: pairingURL,
                                ddiPaths: paths,
                                configuration: cfg,
                                script: script,
                                forceScript: forceScript,
                                preparationProgress: { stage in
                                    NSLog("[MachBoxJITHelper] prepare: %@", String(describing: stage))
                                },
                                progress: { msg in
                                    NSLog("[MachBoxJITHelper] %@", msg)
                                }
                            )
                        }
                    }
                    return MachBoxJITResponse(
                        success: true,
                        message: "Built-in StikJIT detached cleanly.",
                        txmPresent: StikJIT.isTXMPresent
                    )

                case .resetDDI:
                    preconditionFailure("Handled above")
                }
            } catch {
                let rawMsg = error.localizedDescription
                if let s = readLocalWgStats(wgHandle) {
                    NSLog("[MachBoxJITHelper] operation=%@ failed: %@ | localWG rx=%llu hs=%llu err=%llu ref=%llu",
                          request.operation.rawValue, rawMsg, s.rx, s.hsOk, s.decErr, s.reflected)
                    if s.rx > 0 && s.decErr > 0 && s.hsOk == 0 {
                        return MachBoxJITResponse(
                            success: false,
                            message: "[WG_KEY_MISMATCH] WireGuard 隧道密钥与当前安装包不匹配（收到 \(s.rx) 个包，全部解密失败；常见于切换新 Apple ID 或重装后仍沿用旧 MachBox-LocalJIT 隧道）。请点击下方按钮重新导出最新 MachBox-LocalJIT.conf 覆盖 WireGuard 中的旧配置后重试。",
                            txmPresent: StikJIT.isTXMPresent
                        )
                    }
                    let lower = rawMsg.lowercased()
                    let isPairingOrModeErr = lower.contains("pairing") || lower.contains("invalidhostid")
                        || lower.contains("developermode") || lower.contains("developer mode")
                        || lower.contains("ddi") || lower.contains("cryptex")
                        || lower.contains("locked")
                    let looksUnreachable = lower.contains("timeout") || lower.contains("timed out")
                        || lower.contains("unreachable") || lower.contains("refused")
                        || lower.contains("connect") || lower.contains("route")
                        || lower.contains("rsd") || lower.contains("not ready")
                        || lower.contains("reset") || lower.contains("broken")
                    if s.rx == 0 && s.hsOk == 0 && looksUnreachable && !isPairingOrModeErr {
                        return MachBoxJITResponse(
                            success: false,
                            message: "[WG_NO_TRAFFIC] 回环网卡 (10.7.0.2) 已开启，但 127.0.0.1:\(boundWgPort) 未收到任何 WireGuard 握手包（底层错误: \(rawMsg)）。请确认 WireGuard 中开启的是当前包导出的 MachBox-LocalJIT 隧道（而非旧局域网中继 51820 或其它隧道），或先关闭再重新开启 WireGuard 隧道。",
                            txmPresent: StikJIT.isTXMPresent
                        )
                    }
                    return MachBoxJITResponse(
                        success: false,
                        message: "\(rawMsg) [WG rx=\(s.rx) hs=\(s.hsOk) err=\(s.decErr) ref=\(s.reflected)]",
                        txmPresent: StikJIT.isTXMPresent
                    )
                }
                NSLog("[MachBoxJITHelper] operation=%@ failed: %@", request.operation.rawValue, rawMsg)
                return MachBoxJITResponse(
                    success: false,
                    message: rawMsg,
                    txmPresent: StikJIT.isTXMPresent
                )
            }
        } catch {
            NSLog("[MachBoxJITHelper] operation=%@ outer error: %@", request.operation.rawValue, error.localizedDescription)
            return MachBoxJITResponse(
                success: false,
                message: error.localizedDescription,
                txmPresent: StikJIT.isTXMPresent
            )
        }
    }
}

@objc(MachBoxJITHelperHandler)
final class MachBoxJITHelperHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let info = (context.inputItems.first as? NSExtensionItem)?.userInfo
        let data = info?[MachBoxJITRequest.itemKey] as? Data
        let deadlineUptime = (info?["deadlineUptime"] as? NSNumber)?.doubleValue
        let request = data.flatMap { try? JSONDecoder().decode(MachBoxJITRequest.self, from: $0) }

        MachBoxJITWork.queue.async {
            let response: MachBoxJITResponse
            if let request {
                response = MachBoxJITWork.handle(request, deadlineUptime: deadlineUptime)
            } else {
                response = MachBoxJITResponse(
                    success: false,
                    message: "MachBoxJITHelper received an empty or invalid request.",
                    txmPresent: nil
                )
            }
            let item = NSExtensionItem()
            item.userInfo = [
                MachBoxJITResponse.itemKey: (try? JSONEncoder().encode(response)) ?? Data()
            ]
            context.completeRequest(returningItems: [item], completionHandler: nil)
        }
    }
}
