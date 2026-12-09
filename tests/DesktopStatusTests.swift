import Foundation

@main
struct DesktopStatusTests {
    static func main() {
        var reader = DesktopStatusReader()
        func send(_ text: String, from source: DesktopOutputSource) {
            reader.receive(Data(text.utf8), from: source)
        }

        precondition(reader.status.lastMeasurement == "未执行客机检测")
        send("[workbench] GUEST_CHECK_STARTED\n[workbench] BOUND_I", from: .host)
        send("[workbench] GUEST_IP 1.1.", from: .guest)
        precondition(reader.status.lastMeasurement == "未取得一致的公网 IP")
        send("P 1.1.1.1\n[workbench:network] checking\n", from: .host)
        send("1.1\r\n[workbench] READY mode=desktop\r\n", from: .guest)
        precondition(reader.status.boundIP == "1.1.1.1" && reader.status.guestIP == "1.1.1.1")
        precondition(reader.status.ready && reader.status.network == .checking)
        send("[workbench:network] online\n", from: .host)
        precondition(reader.status.network == .online)

        let reason = "出口检测超时"
        for byte in "[workbench:network] blocked \(reason)\r\n".utf8 {
            reader.receive(Data([byte]), from: .host)
        }
        precondition(reader.status.network == .blocked(reason))
        send("[workbench:network] online\n[workbench] GUEST_IP 2.2.2.2\n", from: .guest)
        precondition(reader.status.network == .blocked(reason) && reader.status.guestIP == "1.1.1.1")
        send("[workbench:network] checking\n", from: .host)
        precondition(reader.status.network == .rechecking(reason))
        send("[workbench:network] blocked IP 不匹配\n", from: .host)
        precondition(reader.status.network == .blocked("IP 不匹配"))
        send("[workbench:network] checking\n[workbench:network] online\n", from: .host)
        precondition(reader.status.network == .online)

        var startup = DesktopStatusReader()
        startup.receive(Data("[workbench] BOUND_IP 1.1.1.1\n[workbench:network] online\n".utf8), from: .guest)
        startup.receive(Data("[workbench] GUEST_IP 2.2.2.2\n".utf8), from: .host)
        precondition(startup.status.boundIP == nil && startup.status.guestIP == nil && startup.status.network == .checking)
        startup.receive(Data("[workbench] GUEST_IP 1000.1.1.1\n[workbench:error] 两家出口不一致\r\n".utf8), from: .guest)
        precondition(startup.status.guestIP == nil && startup.status.startupError == "两家出口不一致")
        startup.receive(Data(repeating: 120, count: 9000), from: .host)
        startup.receive(Data("[workbench:network] online\n".utf8), from: .host)
        precondition(startup.status.network == .checking)
        print("PASS: desktop startup, separate runner and guest streams, network loss and recovery")
    }
}
