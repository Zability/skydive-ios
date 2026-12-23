import Foundation
import DeviceHubCore
import DeviceHubMedia

enum GlideReconnectError: Error {
    case tunnel, unavailable, choose, pairing, network, portrait, busy
}

@MainActor extension ProbeModel {
    var readyToStream: Bool {
        guard phoneReady, let frame = latestFrame else { return false }
        return (0...1.5).contains(-frame.metadata.receivedAt.timeIntervalSinceNow)
    }

    // Called only following an explicit Start. Never start pairing here.
    func restorePhone() async throws {
        try Task.checkCancellation()
        if readyToStream { return }
        guard agentRun?.active != true, !pairing else { throw GlideReconnectError.busy }
        // Allow a returning foreground session to deliver its next frame.
        for _ in 0..<10 where closing || hasSession || connecting {
            try await Task.sleep(for:.milliseconds(150))
            if readyToStream { return }
        }
        guard !closing else { throw GlideReconnectError.busy }
        // Stop already closed the transport. Keep the idle paired client.
        if hasSession || connecting || discoveryActive { await stop() }
        try Task.checkCancellation()
        guard startWireGuard() else { throw GlideReconnectError.tunnel }
        try Task.checkCancellation()
        await prepare()
        try Task.checkCancellation()
        guard initialized else { throw GlideReconnectError.network }
        startDiscovery()
        let saved = UserDefaults.standard.string(forKey:"glide.lastPhone")
        for _ in 0..<60 where devices.isEmpty {
            try await Task.sleep(for:.milliseconds(40))
        }
        try Task.checkCancellation()
        guard !devices.isEmpty else { throw GlideReconnectError.pairing }
        let selected: DeviceSummary
        if let saved, let match = devices.first(where:{ $0.id.rawValue == saved }) {
            selected = match
        } else if saved == nil && devices.count == 1 {
            // Upgrade from builds that saved only the connected-once flag.
            selected = devices[0]
        } else {
            throw GlideReconnectError.choose
        }
        do {
            try await waitForPhone(selected)
        } catch {
            if !closing && (hasSession || connecting) { await stop() }
            throw error
        }
    }

    func waitForPhone(_ selected: DeviceSummary, diagnose: ((String) -> Void)? = nil) async throws {
        let deadline = ContinuousClock.now.advanced(by:.seconds(25))
        var requested = false
        var observedReachable = false
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if requested && readyToStream {
                UserDefaults.standard.set(selected.id.rawValue,forKey:"glide.lastPhone")
                UserDefaults.standard.set(true,forKey:"glide.connectedOnce")
                return
            }
            if devices.contains(where: { $0.id == selected.id && $0.reachability == .reachable }) {
                observedReachable = true
            }
            if !requested, !backgrounded, canStart, discoveryActive,
               let target = devices.first(where:{ $0.id == selected.id && $0.reachability == .reachable }) {
                connect(to:target)
                requested = true
            }
            if requested && !connecting && !hasSession { break }
            if requested && readyToStream { continue }
            try await Task.sleep(for:.milliseconds(40))
        }
        if !hasExternalRoute {
            diagnose?("R1 结束时未检测到本地隧道路由。")
        } else if !requested {
            if !discoveryActive {
                diagnose?("D0 结束时设备发现未运行。")
            } else if !observedReachable {
                diagnose?("D1 等待期间未发现可达的已配对设备。")
            } else {
                diagnose?("D2 曾发现设备可达，但未发起连接。")
            }
        } else if !hasSession {
            diagnose?("C1 已请求连接，结束时没有活动会话。")
        } else if let frame = latestFrame, frame.metadata.orientation != .portrait {
            diagnose?("V1 请竖直握持手机后重试。")
        } else {
            diagnose?("V2 会话已建立，屏幕或控制尚未就绪。")
        }
        if hasSession, let frame = latestFrame, frame.metadata.orientation != .portrait {
            throw GlideReconnectError.portrait
        }
        throw GlideReconnectError.unavailable
    }
}
