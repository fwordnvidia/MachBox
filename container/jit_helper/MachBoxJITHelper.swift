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

    static func handle(_ request: MachBoxJITRequest, deadlineUptime: TimeInterval?) -> MachBoxJITResponse {
        let fm = FileManager.default
        let root = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StikJIT", isDirectory: true)
        let paths = DDIPaths.default(in: root)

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

            let cfg = StikJIT.Configuration(
                deviceAddress: (request.deviceAddress?.isEmpty == false) ? request.deviceAddress! : "10.7.0.1",
                rsdPort: request.rsdPort ?? 49152,
                connectionTimeout: 10
            )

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
                    return MachBoxJITResponse(
                        success: false,
                        message: reason,
                        txmPresent: StikJIT.isTXMPresent
                    )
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
