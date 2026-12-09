import Foundation

private func expect(_ yes: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try yes() else { fatalError(message) }
}

private func expectError(_ kind: String, _ body: () throws -> Void) {
    do {
        try body()
        fatalError("预期判定 " + kind)
    } catch let error as ExitPolicyError {
        switch error {
        case .denied where kind == "denied", .unknown where kind == "unknown",
             .configuration where kind == "configuration": return
        default: fatalError("意外判定 " + error.localizedDescription)
        }
    } catch { fatalError("意外错误 " + error.localizedDescription) }
}

@main
private enum ExitPolicyTests {
    static func main() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temp) }
        let file = URL(fileURLWithPath: CommandLine.arguments[1])
        let state = temp.appendingPathComponent("sandbox")
        let store = try ExitPolicyStore(state: state, helper: file)
        let a = "http://Node.TEST:8123", equivalent = "node.test:8123/", b = "node.test:8124"
        func location(_ ip: String = "8.8.8.8", _ country: String = "US", _ region: String = "Massachusetts",
                      _ city: String = "Boston", _ zone: String = "America/New_York") -> ExitObservation {
            ExitObservation(ip: ip, country: country, region: region, city: city, timezone: zone)
        }
        let first = location(), second = location("8.8.4.4", "US", "New York", "New York")
        let canadian = location("8.8.4.4", "CA", "Ontario", "Toronto", "America/Toronto")
        try expect(try store.policy(for: a) == ExitPolicyRecord(scope: .country, anchor: nil), "默认国家范围")
        try store.validateCandidate(first, for: a)
        try expect(try store.policy(for: a).anchor == nil, "只预览不可自动绑定")
        try expect(try store.evaluate(first, for: a).anchor == first, "首次绑定")
        try store.evaluate(second, for: equivalent)
        try expect(try store.policy(for: a).anchor == first, "同一国家，首次基准保留")
        expectError("denied") { try store.evaluate(canadian, for: a) }
        try store.setScope(.city, for: equivalent)
        expectError("denied") { try store.evaluate(second, for: a) }
        expectError("denied") { try store.evaluate(location("8.8.4.4", "US", "Massachusetts", "Salem"), for: a) }
        expectError("denied") { try store.evaluate(location("8.8.4.4", "US", "Virginia", "Boston"), for: a) }
        expectError("unknown") { try store.evaluate(location("8.8.8.8", "US", "Massachusetts", ""), for: a) }
        expectError("denied") { try store.evaluate(location("8.8.8.8", "CA", "", ""), for: a) }
        expectError("denied") { try store.evaluate(location("8.8.8.8", "US", "Virginia", ""), for: a) }
        try store.evaluate(location("8.8.4.4", "us", "massachusetts", " boston "), for: a)
        try store.setScope(.region, for: a)
        try store.evaluate(location("8.8.4.4", "US", "Massachusetts", "Salem"), for: a)
        expectError("denied") { try store.evaluate(second, for: a) }
        try store.setScope(.fixed, for: a)
        expectError("denied") { try store.evaluate(location("8.8.4.4"), for: a) }
        try store.setScope(.any, for: a)
        try store.evaluate(canadian, for: a)
        expectError("denied") { try store.rebind(location("8.8.8.8", "CN"), for: a) }
        expectError("denied") { try store.rebind(location("1.0.1.42", "US"), for: a) }
        try expect(try store.policy(for: a).anchor == first, "拒绝重绑不可改基准")
        for country in ["", "ZZ", "XX", "??", "AA"] {
            expectError("unknown") { try store.evaluate(location("8.8.8.8", country), for: a) }
        }
        for ip in ["", "::ffff:8.8.8.8", "127.0.0.1", "169.254.169.254", "10.2.3.4", "192.168.1.1",
                   "192.0.2.2", "198.51.100.1", "203.0.113.1", "255.255.255.255", "100.64.0.1", "0.0.0.0"] {
            expectError("unknown") { try store.validateIP(ip) }
        }
        expectError("unknown") { try store.evaluate(location("8.8.8.8", "US", "", "", "Europe/Invalid"), for: a) }
        expectError("configuration") { _ = try store.policy(for: "http://user:secret@node.test:8123") }
        try store.setScope(.fixed, for: a)
        try store.rebind(second, for: a)
        try store.evaluate(first, for: b)
        try expect(try store.policy(for: b) == ExitPolicyRecord(scope: .country, anchor: first), "新节点独立")
        let reopened = try ExitPolicyStore(state: state, helper: file)
        try expect(try reopened.policy(for: equivalent) == ExitPolicyRecord(scope: .fixed, anchor: second), "规则与基准跨重启")
        expectError("denied") { try reopened.evaluate(first, for: a) }
        try reopened.evaluate(first, for: "http://[0:0:0:0:0:0:0:1]:8123")
        try expect(try reopened.policy(for: "[::1]:8123").anchor == first, "IPv6 入口键规范化")
        let noCity = location("8.8.8.8", "US", "", "")
        let c = "node.test:8200"
        try reopened.evaluate(noCity, for: c)
        try reopened.setScope(.city, for: c)
        expectError("unknown") { try reopened.evaluate(first, for: c) }
        try expect(try reopened.policy(for: c).anchor == noCity, "不按新观测填充已有基准")
        try reopened.rebind(first, for: c)
        let stale = temp.appendingPathComponent("missing-helper")
        expectError("configuration") { _ = try ExitPolicyStore(state: state, helper: stale) }
        try Data("{".utf8).write(to: state.appendingPathComponent("exit-policies.json"))
        expectError("configuration") { try reopened.evaluate(first, for: a) }
        print("PASS 五种出口范围、大陆硬性限制、未知证据、显式重绑、端点独立、持久基准与损坏文件")
    }
}
