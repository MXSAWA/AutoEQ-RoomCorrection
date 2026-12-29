import Foundation
import CryptoKit
import Security
import os

struct FrequencyCurve: Codable, Equatable {
    let hz, raw, target, eq, verified: [Double]
}

struct MobileStatus: Decodable {
    struct Take: Decodable {
        let id, phase: String
        let seconds: Double
    }
    let approved, measuring, verifying: Bool?
    let points, progress: Int?
    let status, output, point, channel, level: String?
    let actions: [String]?
    let capture: Take?
    let curve: FrequencyCurve?
}

struct PairReply: Decodable { let token, number: String }
struct EmptyReply: Decodable {}

// A fresh ephemeral session per QR. Trust exactly the displayed certificate
// for exactly this local address. Never install a CA or follow redirects.
private final class PinnedEndpoint: NSObject, URLSessionTaskDelegate {
    let invitation: Invitation
    private let rejected = OSAllocatedUnfairLock(initialState: false)
    var rejectedCertificate: Bool { rejected.withLock { $0 } }
    init(_ invitation: Invitation) { self.invitation = invitation }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host == invitation.baseURL.host, space.port == invitation.baseURL.port,
              let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)) == invitation.fingerprint
        else {
            rejected.withLock { $0 = true }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class Connection {
    private let base: URL
    private var token: String
    private let network: URLSession
    private let endpoint: PinnedEndpoint

    var endpointLabel: String {
        if let host = base.host, let port = base.port { return "\(host):\(port)" }
        return base.host ?? "电脑"
    }

    init(_ invitation: Invitation) {
        base = invitation.baseURL
        token = invitation.token
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.allowsCellularAccess = false
        config.waitsForConnectivity = false
        // 强制局域网直连，不走 iPhone Wi-Fi HTTP 代理，避免局域网配对被代理拦截超时。
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 30
        let pinned = PinnedEndpoint(invitation)
        endpoint = pinned
        network = URLSession(configuration: config, delegate: pinned, delegateQueue: nil)
    }

    private func request<T: Decodable>(_ path: String, json: [String: Any] = [:],
                                       audio: Data? = nil) async throws -> T {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = audio == nil ? (path == "pair" ? 22 : 5) : 25
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let audio {
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.httpBody = audio
        } else {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        let data: Data
        let reply: URLResponse
        do {
            (data, reply) = try await network.data(for: req)
        } catch {
            if endpoint.rejectedCertificate { throw MobileError.untrustedComputer }
            if let urlError = error as? URLError {
                switch urlError.code {
                case .timedOut: throw MobileError.timeout
                case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .networkConnectionLost:
                    throw MobileError.unreachable
                default: break
                }
            }
            throw error
        }
        guard let http = reply as? HTTPURLResponse else { throw MobileError.invalidReply }
        if http.statusCode == 401 { throw MobileError.expired }
        // The desktop cancels the job before the next poll can reach us.
        // A late acknowledgment/upload can no longer belong to another job.
        if http.statusCode == 409 && (path == "started" || path.hasPrefix("pcm/")),
           let empty = EmptyReply() as? T { return empty }
        guard http.statusCode == 200, data.count < 262144 else { throw MobileError.invalidReply }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func pair() async throws -> String {
        let reply: PairReply = try await request("pair")
        guard Invitation.validID(reply.token, length: 43), reply.number.utf8.count == 6,
              reply.number.utf8.allSatisfy({ (48...57).contains($0) }) else { throw MobileError.invalidReply }
        token = reply.token
        return reply.number
    }

    func poll() async throws -> MobileStatus { try await request("poll") }

    func send(_ path: String, _ json: [String: Any]) async throws {
        let _: EmptyReply = try await request(path, json: json)
    }

    func upload(_ id: String, pcm: Data) async throws {
        guard Invitation.validID(id, length: 22) else { throw MobileError.invalidReply }
        let _: EmptyReply = try await request("pcm/" + id, audio: pcm)
    }

    func close(reason: String?) {
        if let reason {
            Task {
                try? await send("disconnect", ["reason": reason])
                network.invalidateAndCancel()
            }
        } else {
            network.invalidateAndCancel()
        }
    }
}
