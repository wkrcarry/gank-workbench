import Foundation
import Network
import SystemConfiguration

// The runner keeps each sandbox locked for its entire lifetime. Perform gate
// transitions on the main queue and run the proxy-only HTTPS requests off it.
final class ExitGuard {
    let timezone: String
    let boundIP: String?
    private let proxy: WorkbenchProxy
    private let store: ExitPolicyStore
    private let log: (String) -> Void
    private let control: URL
    private let path = NWPathMonitor()
    private var route: [String]?
    private var generation = 0
    private var checking = false
    private var stopped = false
    private var suspended = false
    private var guestAvailable = false
    private var guestRequest: UUID?
    private var hostDeadline: ContinuousClock.Instant?
    private var failures = 0
    private var next: ContinuousClock.Instant
    private let lease: Duration
    private let interval: Duration
    private let quick: Bool

    init(proxy: WorkbenchProxy, store: ExitPolicyStore, control: URL, log: @escaping (String) -> Void) throws {
        self.proxy = proxy
        self.store = store
        self.log = log
        self.control = control
        #if WORKBENCH_TESTING
        quick = ProcessInfo.processInfo.environment["WORKBENCH_TEST_FAST_CHECKS"] == "1"
        #else
        quick = false
        #endif
        lease = .seconds(quick ? 8 : 90)
        interval = .seconds(quick ? 2 : 60)
        boundIP = try store.requiredDesktopIP()
        if let boundIP {
            log("[workbench:network] checking")
            log("[workbench] BOUND_IP " + boundIP)
        }
        let observation = try proxy.probe.observe(using: store)
        let policy = try store.evaluate(observation, for: proxy.probe.proxyURL)
        timezone = observation.timezone
        next = ContinuousClock.now.advanced(by: interval)
        if boundIP == nil { proxy.authorize(for: lease) }
        else { suspended = true }
        log("出口规则已通过（" + policy.scope.title + "），当前出口 " + observation.ip + " · " + observation.country)
    }

    // NWPathMonitor can notify more than once for the same route, including
    // when another VM starts. Only changes to the effective routes revoke a lease.
    private static func routeSignature(_ path: NWPath) -> [String] {
        var fields = [String(describing: path.status)]
        if let system = SCDynamicStoreCreate(nil, "workbench-route" as CFString, nil, nil) {
            for family in ["IPv4", "IPv6"] {
                let key = "State:/Network/Global/" + family
                let route = SCDynamicStoreCopyValue(system, key as CFString) as? [String: Any]
                let service = route?["PrimaryService"] as? String ?? ""
                fields += [family, service, route?["PrimaryInterface"] as? String ?? "", route?["Router"] as? String ?? ""]
                if !service.isEmpty {
                    let serviceKey = "State:/Network/Service/" + service + "/" + family
                    let info = SCDynamicStoreCopyValue(system, serviceKey as CFString) as? [String: Any]
                    fields += (info?["Addresses"] as? [String] ?? []).sorted()
                }
            }
        } else {
            fields += path.gateways.map { String(describing: $0) }.sorted()
        }
        return fields
    }

    func start() {
        path.pathUpdateHandler = { [weak self] path in
            let signature = Self.routeSignature(path)
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                let prior = self.route
                self.route = signature
                if let prior, prior != signature {
                    self.generation += 1
                    self.pause("主机网络路径有变化")
                    self.next = .now
                    self.tick()
                }
            }
        }
        path.start(queue: DispatchQueue(label: "workbench.network-path"))
    }

    func stop() {
        stopped = true
        path.cancel()
        proxy.revoke()
    }

    func guestReady() {
        proxy.markGuestReady()
        guard boundIP != nil, !guestAvailable else { return }
        guestAvailable = true
        next = .now
        tick()
    }

    private func requestGuestVerification() throws {
        let token = UUID()
        guestRequest = token
        hostDeadline = ContinuousClock.now.advanced(by: lease)
        proxy.authorize(for: lease, probesOnly: true)
        try Data(token.uuidString.utf8).write(to: control.appendingPathComponent("exit-check"), options: .atomic)
        log("[workbench:network] checking")
    }

    func guestResult(token: UUID, passed: Bool) {
        guard !stopped, guestRequest == token, let deadline = hostDeadline else { return }
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard passed, remaining > .zero else {
            rejected("Debian 出口复核未通过或已超时")
            return
        }
        do {
            proxy.authorize(for: remaining)
            try Data(token.uuidString.utf8).write(to: control.appendingPathComponent("exit-accepted"), options: .atomic)
            guestRequest = nil
            hostDeadline = nil
            suspended = false
            failures = 0
            next = ContinuousClock.now.advanced(by: min(interval, remaining / 2))
            log("[workbench:network] online")
        } catch { rejected("无法确认 Debian 出口复核结果") }
    }

    private func pause(_ reason: String) {
        proxy.revoke()
        if boundIP != nil {
            guestRequest = nil
            hostDeadline = nil
            try? FileManager.default.removeItem(at: control.appendingPathComponent("exit-check"))
            try? FileManager.default.removeItem(at: control.appendingPathComponent("exit-accepted"))
            log("[workbench:network] blocked " + reason)
        }
        if !suspended { log(reason + "，已断开客机网络。本地工作可继续。") }
        suspended = true
    }

    private func rejected(_ reason: String) {
        pause(reason)
        let backoff = quick ? 2 : [15, 30, 60, 120, 240, 300][min(failures, 5)]
        failures = min(failures + 1, 5)
        next = ContinuousClock.now.advanced(by: .seconds(backoff))
    }

    func tick() {
        if proxy.expireIfNeeded() {
            generation += 1
            rejected("出口检查许可已到期")
        }
        guard boundIP == nil || (guestAvailable && guestRequest == nil) else { return }
        guard !stopped, !checking, ContinuousClock.now >= next else { return }
        checking = true
        let id = generation, store = self.store, probe = proxy.probe
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let observation = Result { try probe.observe(using: store) }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.stopped else { return }
                self.checking = false
                guard id == self.generation else { self.tick(); return }
                do {
                    let sample = try observation.get()
                    _ = try self.store.evaluate(sample, for: probe.proxyURL)
                    guard sample.timezone == self.timezone else {
                        throw ExitPolicyError.denied("代理出口时区已改变，重启沙盒可应用新时区")
                    }
                    if self.boundIP != nil {
                        if self.suspended || !self.proxy.renewApplicationLease(for: self.lease) {
                            if !self.suspended { self.pause("出口检查许可已到期") }
                            try self.requestGuestVerification()
                            return
                        }
                    } else { self.proxy.authorize(for: self.lease) }
                    if self.suspended { self.log("出口规则复检通过，已恢复客机网络。") }
                    self.suspended = false
                    self.failures = 0
                    self.next = ContinuousClock.now.advanced(by: self.interval)
                } catch {
                    self.rejected(error.localizedDescription)
                }
            }
        }
    }
}
