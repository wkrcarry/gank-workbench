import Foundation

@main
enum ManagedProxyTests {
    static func main() throws {
        let http = try ManagedProxyProfile.parse("proxy.example:8080:user:pa:ss/@word",
                                                 kind: .http, useClash: false)
        precondition(http.kind == .http && http.username == "user" && http.password == "pa:ss/@word")
        precondition(http.port == 8080 && http.host == "proxy.example" && !http.useClash)
        let socks = try ManagedProxyProfile.parse("socks5://user:p%40ss%3Aword@[::1]:1080",
                                                  kind: .http, useClash: true)
        precondition(socks.kind == .socks5 && socks.host == "::1" && socks.password == "p@ss:word" && socks.useClash)
        let plain = try ManagedProxyProfile.parse("[::1]:7890", kind: .http, useClash: false)
        precondition(plain.username.isEmpty && plain.password.isEmpty && plain.port == 7890)
        let passwordWithURL = try ManagedProxyProfile.parse("localhost:8080:user:x://path", kind: .http, useClash: false)
        precondition(passwordWithURL.password == "x://path")
        for invalid in ["", "x", "proxy.example:0:user:pass", "proxy.example:65536", "socks5://user@x:1080",
                        "http://x:81/other", "https://x:443", "host:port:user:pass", "x:80::pass",
                        "x:80:user:", "x:80:user:bad\npass", "socks5://u:p%00w@x:1080",
                        "x:8080/ignored", "http://x:80/?secret=x"] {
            precondition((try? ManagedProxyProfile.parse(invalid, kind: .http, useClash: false)) == nil)
        }
        print("PASS: HTTP / SOCKS5 imports, credential delimiters, IPv6 and malformed input")
    }
}
