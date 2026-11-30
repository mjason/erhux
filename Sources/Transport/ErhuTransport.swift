import Foundation
import Network
import Security

extension ServerProfile {
    @available(macOS 26, iOS 26, *)
    func makeTunnel(inboundStreams: Int? = nil) -> NetworkConnection<QUIC> {
        NetworkConnection(to: quicEndpoint) {
            let options = QUIC(alpn: ["erhu/2"])
            let configured = inboundStreams.map { options.initialMaxBidirectionalStreams($0) } ?? options
            configured.tls.certificateValidator { _, trust in evaluateErhuTrust(trust, profile: self) }
        }
    }

    var quicEndpoint: NWEndpoint {
        .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port))
    }
}

func evaluateErhuTrust(_ trust: sec_trust_t, profile: ServerProfile) -> Bool {
    let trust = sec_trust_copy_ref(trust).takeRetainedValue()
    guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, profile.host as CFString)) == errSecSuccess else {
        return false
    }
    let anchors = profile.certificateChain
    if !anchors.isEmpty {
        let certificates = anchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        guard certificates.count == anchors.count,
              SecTrustSetAnchorCertificates(trust, certificates as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return false }
    }
    return SecTrustEvaluateWithError(trust, nil)
}
