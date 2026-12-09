import Foundation

struct ExitProbe {
    let proxyURL: String

    func observe(using store: ExitPolicyStore) throws -> ExitObservation {
        let ip = try store.measureIP(proxy: proxyURL)
        let sample = try ExitGeoCache().location(for: ip) { try store.locate(ip, proxy: proxyURL) }
        return try store.providerSample(sample)
    }
}
