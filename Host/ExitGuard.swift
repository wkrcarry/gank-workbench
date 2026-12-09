import Foundation
import Network
import SystemConfiguration

// The runner keeps each sandbox locked for its entire lifetime. Perform gate
// transitions on the main queue and run the proxy-only HTTPS requests off it.
final class ExitGuard {
    let timezone: String
    private let proxy: WorkbenchProxy
    private let store: ExitPolicyStore
    private let log: (String) -> Void
    private let path = NWPathMonitor()
    private var route: [String]?
    private var reportedTimeout = false
    private var generation = 0
    private var checking = false
    private var stopped = false
    private var suspended = false
    private var failures = 0
    private var next: ContinuousClock.Instant
    private let lease: Duration
    private let interval: Duration
    private let quick: Bool

    init(proxy: WorkbenchProxy, store: ExitPolicyStore, log: @escaping (String) -> Void) throws {
        self.proxy = proxy
        self.store = store
        self.log = log
        #if WORKBENCH_TESTING
        quick = ProcessInfo.processInfo.environment["WORKBENCH_TEST_FAST_CHECKS"] == "1"
        #else
        quick = false
        #endif
        lease = .seconds(quick ? 8 : 90)
        interval = .seconds(quick ? 2 : 60)
        let observation = try proxy.probe.observe(using: store)
        let policy = try store.evaluate(observation, for: proxy.probe.proxyURL)
        timezone = observation.timezone
        next = ContinuousClock.now.advanced(by: interval)
        proxy.authorize(for: lease)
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

    private func pause(_ reason: String) {
        proxy.revoke()
        if !suspended { log(reason + "，已断开客机网络。本地工作可继续。") }
        suspended = true
    }

    func tick() {
        if proxy.expireIfNeeded() { pause("出口检查许可已到期") }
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
                    self.proxy.authorize(for: self.lease)
                    if self.suspended { self.log("出口规则复检通过，已恢复客机网络。") }
                    self.suspended = false
                    self.reportedTimeout = false
                    self.failures = 0
                    self.next = ContinuousClock.now.advanced(by: self.interval)
                } catch ExitProbe.Failure.timedOut where !self.suspended {
                    // Never renew an existing lease on a timeout.
                    if !self.reportedTimeout {
                        self.log("两个出口检测均超时，当前联网许可未续期。")
                        self.reportedTimeout = true
                    }
                    self.next = ContinuousClock.now.advanced(by: .seconds(self.quick ? 2 : 3))
                } catch {
                    self.pause(error.localizedDescription)
                    let backoff = self.quick ? 2 : [15, 30, 60, 120, 240, 300][min(self.failures, 5)]
                    self.failures = min(self.failures + 1, 5)
                    self.next = ContinuousClock.now.advanced(by: .seconds(backoff))
                }
            }
        }
    }
}
