import Foundation

/// Qishui Music （汽水音乐） lyrics — the first-priority provider.
///
/// Search uses Qishui's PC search API in its signed LunaPC form: the
/// request is signed by an external signer service (X-Helios / X-Medusa
/// headers, see `signSearchRequest`) before it is sent. Lyrics come from
/// the `seo_track` endpoint, which returns full track info plus REAL
/// word-timed lyrics with no login, no cookie and no signature. The old
/// track-page `_ROUTER_DATA` scrape is dead (client-side rendered, empty
/// loader data) and is removed.
///
/// Unsigned search (the old PC web form and the Android form) answers
/// status=200 bytes=0 on device (2026-12-12 logs) — a silent rejection,
/// not a timeout — so those forms are gone: with signing disabled or
/// failing, Qishui is skipped outright instead of burning the chain
/// budget on requests that cannot succeed. A signed search that still
/// answers empty keeps the old treatment in playback: fast-abort to the
/// next provider and circuit-break Qishui for 10 minutes. Signer-service
/// failures do NOT trip that circuit (the search itself never ran).
/// Every failure here falls back to QQ Music, then NetEase, then Kugou.
final class QishuiLyricsRepository: LyricsRepository {
    static let shared = QishuiLyricsRepository()

    private static let pcSearchBase = "https://api.qishui.com/luna/pc/search/track"
    private static let seoTrackBase = "https://beta-luna.douyin.com/luna/h5/seo_track"

    private static let browserUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"
    /// LunaPC client identity for the signed search, matching the signer
    /// plugin's PC request shape (fulianbaoBear/ypm-plugin-qishui).
    private static let pcUA = "LunaPC/3.3.0(359450208)"

    /// Signer-service request timeout. Signing is one small POST; if it
    /// cannot answer in 3 s the chain moves on without Qishui.
    private static let signerTimeout: TimeInterval = 3.0

    private let qqFallback = QQMusicLyricsRepository.shared

    /// Playback budget for the whole Qishui stage (sign + search +
    /// seo_track). The automatic chain's caller stops waiting at 12 s.
    /// Signing added a round trip ahead of search, so the stage gets 6 s
    /// (was 4 s unsigned) and QQ/NetEase/Kugou keep the other half.
    /// Downloads and manual matching are not budget-capped (no 12 s
    /// caller there).
    private static let playbackBudget: TimeInterval = 6.0

    /// How long Qishui is skipped after a signed search answers empty.
    private static let emptyBodyCircuitDuration: TimeInterval = 600

    /// Aborts the Qishui stage immediately (no more keyword forms) and
    /// falls through to QQ/NetEase/Kugou.
    private enum QishuiChainAbort: Error, CustomStringConvertible {
        case emptyBodyCircuit
        case budgetExceeded
        /// Signing is disabled in settings; unsigned search cannot work.
        case signerDisabled
        /// The signer service failed/timed out/answered nonsense. Not an
        /// empty-body rejection, so it never trips the circuit.
        case signerUnavailable
        var description: String {
            switch self {
            case .emptyBodyCircuit: return "Qishui empty-body circuit (signed search bytes=0)"
            case .budgetExceeded: return "Qishui playback budget exceeded"
            case .signerDisabled: return "Qishui signer disabled in settings"
            case .signerUnavailable: return "Qishui signer service unavailable"
            }
        }
    }

    private let circuitLock = NSLock()
    private var emptyBodyBlockedUntil: Date?

    /// Seconds left on the empty-body circuit, or nil when Qishui may run.
    private func emptyBodyCircuitRemaining() -> Int? {
        circuitLock.lock()
        defer { circuitLock.unlock() }
        guard let until = emptyBodyBlockedUntil else { return nil }
        let remaining = until.timeIntervalSinceNow
        if remaining <= 0 {
            emptyBodyBlockedUntil = nil
            return nil
        }
        return Int(remaining.rounded(.up))
    }

    private func tripEmptyBodyCircuit() {
        circuitLock.lock()
        emptyBodyBlockedUntil = Date().addingTimeInterval(Self.emptyBodyCircuitDuration)
        circuitLock.unlock()
        writeDebugLog("[汽水音乐] empty-body circuit tripped (signed search bytes=0); skipping Qishui for \(Int(Self.emptyBodyCircuitDuration))s")
    }

    /// A well-formed search answer proves the server is talking again.
    private func clearEmptyBodyCircuit() {
        circuitLock.lock()
        emptyBodyBlockedUntil = nil
        circuitLock.unlock()
    }

    private let searchSession: URLSession
    private let signerSession: URLSession
    private let seoSession: URLSession

    private init() {
        // Signed search: 10 s per attempt. 5 s proved too tight on weak
        // networks (search timed out and the whole Qishui chain was
        // skipped); the retry budget in searchTracks caps the total cost
        // instead. No session-level headers: the request must carry
        // exactly the headers that were signed (LunaPC UA, x-luna-*,
        // X-Helios/X-Medusa), nothing extra like a browser UA or Accept.
        let searchConfig = URLSessionConfiguration.default
        searchConfig.timeoutIntervalForRequest = 10
        searchConfig.timeoutIntervalForResource = 10
        searchConfig.allowsExpensiveNetworkAccess = true
        searchConfig.allowsConstrainedNetworkAccess = true
        searchConfig.waitsForConnectivity = false
        searchSession = URLSession(configuration: searchConfig)

        // Signer service: 3 s, fail fast to the next provider. The
        // default service is plain HTTP on a bare IP; the host app's
        // Info.plist already sets NSAllowsArbitraryLoads=true, so ATS
        // does not block it.
        let signerConfig = URLSessionConfiguration.default
        signerConfig.timeoutIntervalForRequest = Self.signerTimeout
        signerConfig.timeoutIntervalForResource = Self.signerTimeout
        signerConfig.allowsExpensiveNetworkAccess = true
        signerConfig.allowsConstrainedNetworkAccess = true
        signerConfig.waitsForConnectivity = false
        signerSession = URLSession(configuration: signerConfig)

        // seo_track: 8 s.
        let seoConfig = URLSessionConfiguration.default
        seoConfig.httpAdditionalHeaders = [
            "User-Agent": Self.browserUA,
            "Accept": "application/json",
        ]
        seoConfig.timeoutIntervalForRequest = 8
        seoConfig.timeoutIntervalForResource = 8
        seoConfig.allowsExpensiveNetworkAccess = true
        seoConfig.allowsConstrainedNetworkAccess = true
        seoConfig.waitsForConnectivity = false
        seoSession = URLSession(configuration: seoConfig)
    }

    /// Synchronous fetch that honours the tweak's download gating, mirroring
    /// `MetingLyricsRepository.fetchData`. Also returns the HTTP status code
    /// (when there is one) so search attempts can log it.
    private func fetchData(from url: URL, session: URLSession, headers: [String: String]? = nil, timeout: TimeInterval? = nil, method: String = "GET", body: Data? = nil) throws -> (data: Data, statusCode: Int?) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if let timeout {
            request.timeoutInterval = timeout
        }
        if let headers = headers {
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        var data: Data?
        var statusCode: Int?
        var error: Error?

        let task = session.dataTask(with: request) { responseData, response, err in
            error = err
            data = responseData
            statusCode = (response as? HTTPURLResponse)?.statusCode
            semaphore.signal()
        }

        try LyricsDownloadHTTP.start(task)
        try LyricsDownloadHTTP.wait(semaphore, task: task, accepting: [404])

        if let error = error {
            throw error
        }

        guard let data else {
            throw LyricsError.decodingError
        }
        return (data, statusCode)
    }

    // MARK: - Search

    /// One track from Qishui's search response.
    private struct QishuiTrack {
        var id: String
        var name: String
        /// Artist names joined with "、", like QQ's singer string.
        var artistNames: String
        var coverURL: String?
    }

    /// Stable LunaPC device/install identifiers, generated once and kept
    /// in UserDefaults like the signer plugin persists its identity
    /// (16-digit device_id, 15-digit iid, first digit non-zero). The
    /// signed form presents one consistent device instead of fresh
    /// random IDs per request.
    private static let deviceIdDefaultsKey = "qishuiSignerDeviceId"
    private static let installIdDefaultsKey = "qishuiSignerInstallId"
    private let identityLock = NSLock()

    private func pcIdentity() -> (deviceId: String, installId: String) {
        identityLock.lock()
        defer { identityLock.unlock() }
        let defaults = UserDefaults.standard
        func storedOrCreate(_ key: String, digits: Int) -> String {
            if let saved = defaults.string(forKey: key),
               saved.count == digits, saved.allSatisfy(\.isNumber),
               !saved.hasPrefix("0") {
                return saved
            }
            var value = String(Int.random(in: 1...8))
            while value.count < digits {
                value += String(Int.random(in: 0...9))
            }
            defaults.set(value, forKey: key)
            return value
        }
        return (
            storedOrCreate(Self.deviceIdDefaultsKey, digits: 16),
            storedOrCreate(Self.installIdDefaultsKey, digits: 15)
        )
    }

    /// application/x-www-form-urlencoded encoding, matching the JS
    /// URLSearchParams serializer the signer plugin builds its URL with
    /// (space as '+', only [A-Za-z0-9*._-] left literal). The signer
    /// signs this exact URL string and the search then fetches it
    /// verbatim, so the two must not drift apart.
    private static func formEncoded(_ value: String) -> String {
        var result = ""
        for byte in value.utf8 {
            switch byte {
            // A-Z, a-z, 0-9, '*', '-', '.', '_'
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2A, 0x2D, 0x2E, 0x5F:
                result.append(Character(UnicodeScalar(byte)))
            case 0x20:
                result.append("+")
            default:
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    /// The unsigned LunaPC search request (URL + headers) exactly as the
    /// signer plugin shapes it, ready to be signed: query parameters
    /// sorted by key, LunaPC UA and x-luna-* headers, no cookie.
    private func pcSearchRequest(keyword: String) -> (url: URL, headers: [String: String])? {
        let identity = pcIdentity()
        let query: [(String, String)] = [
            ("aid", "386088"),
            ("app_name", "luna_pc"),
            ("region", "cn"),
            ("geo_region", "cn"),
            ("os_region", "cn"),
            ("sim_region", ""),
            ("device_id", identity.deviceId),
            ("cdid", ""),
            ("iid", identity.installId),
            ("version_name", "3.3.0"),
            ("version_code", "30030000"),
            ("channel", "official"),
            ("build_mode", "master"),
            ("network_carrier", ""),
            ("ac", "wifi"),
            ("tz_name", "Asia/Shanghai"),
            ("resolution", ""),
            ("device_platform", "windows"),
            ("device_type", "Windows"),
            ("os_version", "Windows 11"),
            ("fp", identity.deviceId),
            ("q", keyword),
            ("cursor", "0"),
            ("count", "20"),
        ]
        let queryString = query
            .sorted { $0.0 < $1.0 }
            .map { "\(Self.formEncoded($0.0))=\(Self.formEncoded($0.1))" }
            .joined(separator: "&")
        guard let url = URL(string: "\(Self.pcSearchBase)?\(queryString)") else {
            return nil
        }
        let headers = [
            "User-Agent": Self.pcUA,
            "x-luna-background-type": "foreground",
            "x-luna-is-background-req": "0",
            "x-luna-is-local-user": "1",
        ]
        return (url, headers)
    }

    /// Signature headers for one search request, plus the optional
    /// msToken/a_bogus query values the signer may return.
    private struct SearchSignature {
        var headers: [String: String]
        var msToken: String?
        var aBogus: String?
    }

    /// Resolves the configured signer endpoint. A bare host[:port][/path]
    /// gets http:// prepended (plugin behaviour); anything that is not a
    /// plain http(s) URL without embedded credentials is rejected.
    private static func signerEndpoint(from configured: String) -> URL? {
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "http://" + trimmed
        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              let url = components.url else {
            return nil
        }
        return url
    }

    /// Asks the signer service to sign one search request:
    /// POST {url, method, body, headers, ts_ms} with a Bearer token,
    /// expecting {ok, headers: {X-Helios, X-Medusa}, ...}. Any failure
    /// (bad config, transport, timeout, non-200, malformed body) throws
    /// `QishuiChainAbort.signerUnavailable` so the stage falls straight
    /// through to QQ/NetEase/Kugou — no unsigned retry, and no
    /// empty-body circuit (the search never ran). Cancellation and an
    /// exhausted playback budget keep their own aborts. Signature values
    /// and the token are never logged, only status/elapsed/lengths.
    private func signSearchRequest(
        url: URL, headers: [String: String], options: LyricsOptions,
        form: String, keyword: String, deadline: Date?
    ) throws -> SearchSignature {
        let started = Date()
        func fail(_ reason: String) -> QishuiChainAbort {
            let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
            writeDebugLog("[汽水音乐] signer failed form=\(form) keyword='\(keyword)' reason=\(reason) elapsed=\(elapsedMs)ms; falling through to QQ/NetEase/Kugou (no empty-body circuit)")
            return .signerUnavailable
        }
        if let deadline, deadline.timeIntervalSinceNow <= 0 {
            writeDebugLog("[汽水音乐] playback budget \(Self.playbackBudget)s exceeded before signer form=\(form) keyword='\(keyword)'; falling through to QQ/NetEase/Kugou")
            throw QishuiChainAbort.budgetExceeded
        }
        guard let endpoint = Self.signerEndpoint(from: options.qishuiSignerURL) else {
            throw fail("invalid signer URL in settings")
        }
        let payload: [String: Any] = [
            "url": url.absoluteString,
            "method": "GET",
            "body": "",
            "headers": headers,
            "ts_ms": Int(Date().timeIntervalSince1970 * 1000),
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            throw fail("could not encode sign request")
        }
        var signHeaders = ["Content-Type": "application/json"]
        let token = options.qishuiSignerToken
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty {
            signHeaders["Authorization"] = "Bearer \(token)"
        }
        let timeout = deadline
            .map { min(Self.signerTimeout, max(0.1, $0.timeIntervalSinceNow)) }
            ?? Self.signerTimeout
        let data: Data
        let statusCode: Int?
        do {
            (data, statusCode) = try fetchData(
                from: endpoint, session: signerSession, headers: signHeaders,
                timeout: timeout, method: "POST", body: body
            )
        } catch {
            if (error as? URLError)?.code == .cancelled {
                throw URLError(.cancelled)
            }
            if let deadline, deadline.timeIntervalSinceNow <= 0 {
                writeDebugLog("[汽水音乐] playback budget \(Self.playbackBudget)s exceeded during signer form=\(form) keyword='\(keyword)'; falling through to QQ/NetEase/Kugou")
                throw QishuiChainAbort.budgetExceeded
            }
            throw fail("transport error=\(error)")
        }
        guard statusCode == 200 else {
            throw fail("status=\(statusCode.map(String.init) ?? "-") bytes=\(data.count)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["ok"] as? NSNumber)?.boolValue != false else {
            throw fail("malformed signer response bytes=\(data.count)")
        }
        // Headers may sit under "headers" or at the top level; the nested
        // copy wins (plugin merge order). Keys are case-insensitive.
        var merged: [String: Any] = [:]
        for (key, value) in json {
            merged[key.lowercased()] = value
        }
        if let nested = json["headers"] as? [String: Any] {
            for (key, value) in nested {
                merged[key.lowercased()] = value
            }
        }
        func headerValue(_ name: String) -> String? {
            guard let value = merged[name] as? String, !value.isEmpty,
                  !value.contains("\r"), !value.contains("\n") else {
                return nil
            }
            return value
        }
        guard let helios = headerValue("x-helios"),
              let medusa = headerValue("x-medusa") else {
            throw fail("signer response missing X-Helios/X-Medusa bytes=\(data.count)")
        }
        let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        let signerElapsed = (json["elapsed_ms"] as? NSNumber)
            .map { " signerElapsed=\($0.intValue)ms" } ?? ""
        writeDebugLog("[汽水音乐] signer ok form=\(form) keyword='\(keyword)' status=200 elapsed=\(elapsedMs)ms\(signerElapsed) heliosLen=\(helios.count) medusaLen=\(medusa.count)")
        func optionalQueryValue(_ key: String) -> String? {
            guard let value = json[key] as? String, !value.isEmpty else {
                return nil
            }
            return value
        }
        return SearchSignature(
            headers: ["X-Helios": helios, "X-Medusa": medusa],
            msToken: optionalQueryValue("ms_token"),
            aBogus: optionalQueryValue("a_bogus")
        )
    }

    /// Parses a search response body into tracks. Returns an empty list
    /// (not an error) when the body is empty, so the caller can try the
    /// next keyword form.
    private func tracks(from data: Data) -> [QishuiTrack] {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        // An error payload (e.g. status_code 1000091) carries no results.
        if let statusCode = json["status_code"] as? NSNumber, statusCode.intValue != 0 {
            return []
        }
        let groups = (json["result_groups"] as? [[String: Any]])
            ?? (json["resultGroups"] as? [[String: Any]]) ?? []
        var tracks: [QishuiTrack] = []
        for group in groups {
            guard let items = group["data"] as? [[String: Any]] else { continue }
            for item in items {
                if let track = parseTrack(from: item) {
                    tracks.append(track)
                }
            }
        }
        return tracks
    }

    /// Outcome of one search request.
    private enum SearchOutcome {
        /// Tracks found.
        case tracks([QishuiTrack])
        /// Transport error, timeout or error payload — worth one more
        /// attempt (re-signed from scratch).
        case retryable
        /// Empty body (status=200 bytes=0) from the signed search: the
        /// silent-rejection signature. In playback it aborts the Qishui
        /// stage outright and trips the circuit.
        case emptyBody
        /// The playback budget for the Qishui stage ran out.
        case budgetExceeded
        /// Well-formed answer with no tracks — retrying will not help.
        case exhausted
        /// The download was cancelled; stop the whole chain.
        case cancelled
    }

    /// True when a search body is an error payload (status_code != 0) or
    /// not JSON at all, as opposed to a well-formed empty result.
    private static func isErrorBody(_ data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return true
        }
        if let statusCode = json["status_code"] as? NSNumber, statusCode.intValue != 0 {
            return true
        }
        return false
    }

    /// One search request, fully logged (endpoint, keyword form, status,
    /// bytes, elapsed) so a user debug log shows exactly where search died.
    private func searchAttempt(
        label: String, form: String, keyword: String,
        url: URL, headers: [String: String]? = nil, deadline: Date? = nil
    ) -> SearchOutcome {
        if let deadline, deadline.timeIntervalSinceNow <= 0 {
            writeDebugLog("[汽水音乐] playback budget \(Self.playbackBudget)s exceeded before \(label) form=\(form) keyword='\(keyword)'; falling through to QQ/NetEase/Kugou")
            return .budgetExceeded
        }
        let started = Date()
        func elapsedMs() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        do {
            let timeout = deadline.map { min(10, max(0.1, $0.timeIntervalSinceNow)) }
            let (data, statusCode) = try fetchData(from: url, session: searchSession, headers: headers, timeout: timeout)
            let found = tracks(from: data)
            writeDebugLog("[汽水音乐] \(label) search form=\(form) keyword='\(keyword)' status=\(statusCode.map(String.init) ?? "-") bytes=\(data.count) tracks=\(found.count) elapsed=\(elapsedMs())ms")
            if !found.isEmpty {
                clearEmptyBodyCircuit()
                return .tracks(found)
            }
            // Empty body is the silent-rejection signature (see header).
            if data.isEmpty { return .emptyBody }
            writeDebugLog("[汽水音乐] \(label) search form=\(form) keyword='\(keyword)' no tracks. Body: \(String(data: data, encoding: .utf8)?.prefix(200) ?? "<non-utf8>")")
            // An error payload (status_code != 0) or an unparseable body
            // may succeed on one re-signed retry; a well-formed empty
            // result will not.
            if Self.isErrorBody(data) { return .retryable }
            clearEmptyBodyCircuit()
            return .exhausted
        } catch {
            writeDebugLog("[汽水音乐] \(label) search form=\(form) keyword='\(keyword)' failed elapsed=\(elapsedMs())ms error=\(error)")
            if (error as? URLError)?.code == .cancelled { return .cancelled }
            return .retryable
        }
    }

    /// Search response: `result_groups[0].data[]`, each item holding
    /// `entity.track` with `id`, `name`, `artists[]` and `album`.
    /// Parsed leniently (JSONSerialization, not Decodable) because the exact
    /// shapes vary: ids may be strings or numbers, artists may be objects
    /// or plain strings.
    ///
    /// One signed PC search per attempt: build the LunaPC request, sign
    /// it (3 s cap), then fetch it with X-Helios/X-Medusa added and any
    /// msToken/a_bogus the signer returned appended to the query (plugin
    /// order). A retryable answer (transport error / error payload) gets
    /// one more attempt 0.5 s later, re-signed from scratch; a
    /// well-formed answer with no tracks moves to the next keyword form.
    ///
    /// Signing disabled or failing throws a chain abort immediately —
    /// unsigned search answers empty, so there is no fallback form to
    /// try, and signer failure does not trip the empty-body circuit.
    /// Playback fast-abort: a signed search answering empty body is the
    /// silent-rejection signature, so in playback (`playbackPolicy`) it
    /// trips the 10-minute circuit and throws — no remaining keyword
    /// forms are tried. Downloads/manual search pass no deadline and no
    /// playback policy: an empty body just ends that form. Returns an
    /// empty list when search found nothing without aborting;
    /// cancellation and chain aborts throw.
    private func searchTracks(
        _ keyword: String, form: String, options: LyricsOptions,
        deadline: Date? = nil, playbackPolicy: Bool = false
    ) throws -> [QishuiTrack] {
        guard options.qishuiSignerEnabled else {
            writeDebugLog("[汽水音乐] signer disabled in settings; skipping Qishui search form=\(form) keyword='\(keyword)', falling through to QQ/NetEase/Kugou")
            throw QishuiChainAbort.signerDisabled
        }
        for attempt in 1...2 {
            guard let request = pcSearchRequest(keyword: keyword) else {
                writeDebugLog("[汽水音乐] could not build PC search URL form=\(form) keyword='\(keyword)'")
                return []
            }
            // Signer failure, cancellation and budget exhaustion throw
            // out of here as chain aborts.
            let signature = try signSearchRequest(
                url: request.url, headers: request.headers, options: options,
                form: form, keyword: keyword, deadline: deadline
            )
            var urlString = request.url.absoluteString
            if let msToken = signature.msToken {
                urlString += "&msToken=\(Self.formEncoded(msToken))"
            }
            if let aBogus = signature.aBogus {
                urlString += "&a_bogus=\(Self.formEncoded(aBogus))"
            }
            guard let url = URL(string: urlString) else {
                return []
            }
            var headers = request.headers
            for (key, value) in signature.headers {
                headers[key] = value
            }
            switch searchAttempt(
                label: "PC-signed#\(attempt)", form: form, keyword: keyword,
                url: url, headers: headers, deadline: deadline
            ) {
            case .tracks(let found):
                return found
            case .emptyBody:
                if playbackPolicy {
                    writeDebugLog("[汽水音乐] fast-abort form=\(form) keyword='\(keyword)': signed search empty body, skipping remaining Qishui attempts")
                    tripEmptyBodyCircuit()
                    throw QishuiChainAbort.emptyBodyCircuit
                }
                writeDebugLog("[汽水音乐] signed search empty body form=\(form) keyword='\(keyword)', no tracks for this form")
                return []
            case .retryable:
                if attempt == 1, deadline.map({ $0.timeIntervalSinceNow > 0.5 }) ?? true {
                    Thread.sleep(forTimeInterval: 0.5)
                }
            case .exhausted:
                return []
            case .budgetExceeded:
                throw QishuiChainAbort.budgetExceeded
            case .cancelled:
                throw URLError(.cancelled)
            }
        }
        writeDebugLog("[汽水音乐] Search form=\(form) keyword='\(keyword)' exhausted signed PC attempts")
        return []
    }

    private func parseTrack(from item: [String: Any]) -> QishuiTrack? {
        let trackDict: [String: Any]?
        if let entity = item["entity"] as? [String: Any],
           let track = entity["track"] as? [String: Any] {
            trackDict = track
        } else {
            trackDict = item["track"] as? [String: Any]
        }
        guard let track = trackDict,
              let name = track["name"] as? String, !name.isEmpty else { return nil }

        let id: String
        if let stringId = track["id"] as? String {
            id = stringId
        } else if let numberId = track["id"] as? NSNumber {
            id = numberId.stringValue
        } else {
            return nil
        }

        var artistNames: [String] = []
        if let artists = track["artists"] as? [[String: Any]] {
            artistNames = artists.compactMap { $0["name"] as? String }
        } else if let artists = track["artists"] as? [String] {
            artistNames = artists
        } else if let artist = track["artist"] as? String {
            artistNames = [artist]
        }

        var cover: String?
        if let album = track["album"] as? [String: Any] {
            for key in ["cover", "pic", "picUrl", "coverUrl", "image", "cover_url"] {
                if let url = album[key] as? String, !url.isEmpty {
                    cover = url
                    break
                }
            }
        }

        return QishuiTrack(id: id, name: name, artistNames: artistNames.joined(separator: "、"), coverURL: cover)
    }

    /// Best match for the requested track. BOTH title and artist must
    /// match; a title-only match is rejected, because it returns a wrong
    /// song's lyrics. The title and artist are sometimes swapped in
    /// metadata/results, so the swapped case (result name matches the
    /// query artist AND result artist matches the query title) is also
    /// accepted. Returns nil when nothing matches, so the caller can try
    /// the next query form instead of returning a wrong song.
    private func bestMatch(
        tracks: [QishuiTrack],
        title: String,
        artist: String
    ) -> QishuiTrack? {
        let strippedArtist = artist.strippedTrackTitle
        // Normalize Traditional/Simplified so a Traditional query matches
        // Simplified results (and vice versa), e.g. 蘭亭序 vs 兰亭序.
        let normTitle = normalizedForMatch(title)
        let normArtist = normalizedForMatch(strippedArtist)
        let normArtistFull = normalizedForMatch(artist)

        let titleMatches: (QishuiTrack) -> Bool = {
            normalizedForMatch($0.name).containsInsensitive(normTitle)
                || normTitle.containsInsensitive(normalizedForMatch($0.name))
        }
        let artistMatches: (QishuiTrack) -> Bool = {
            normalizedForMatch($0.artistNames).containsInsensitive(normArtist)
                || normalizedForMatch($0.artistNames).containsInsensitive(normArtistFull)
        }
        // Swapped: the result's name is the artist and its artist is the title.
        let swappedMatches: (QishuiTrack) -> Bool = {
            normalizedForMatch($0.name).containsInsensitive(normArtist)
                || normArtist.containsInsensitive(normalizedForMatch($0.name))
        }
        let swappedArtistMatches: (QishuiTrack) -> Bool = {
            normalizedForMatch($0.artistNames).containsInsensitive(normTitle)
                || normTitle.containsInsensitive(normalizedForMatch($0.artistNames))
        }

        let matchingByTitle = tracks.filter(titleMatches)
        let matchingByBoth = matchingByTitle.filter(artistMatches)
        if !matchingByBoth.isEmpty { return matchingByBoth.first }
        let matchingSwapped = matchingByTitle.filter { swappedMatches($0) && swappedArtistMatches($0) }
        if !matchingSwapped.isEmpty { return matchingSwapped.first }
        return nil
    }

    // MARK: - seo_track lyrics (real word timing)

    /// One word from a seo_track lyric line, with real timing.
    private struct SeoWord {
        var text: String
        var startMs: Int
        var endMs: Int
    }

    /// Parses `lyric.content` into line-level LRC lines plus a word-timed
    /// karaoke DTO. Format per line: `[lineStart,lineDuration]` then
    /// `<wordOffset,wordDuration,0>word` repeated. Word absolute start =
    /// lineStart + wordOffset. This is REAL word-level timing from Qishui,
    /// not averaged — never synthesize timing by dividing a line duration.
    private func parseSeoLyric(_ content: String) -> (lines: [LyricsLineDto], karaoke: KaraokeLyricsDto?) {
        let linePattern = #"\[(\d+),(\d+)\]"#
        let wordPattern = #"<(\d+),(\d+),\d+>([^<]*)"#
        guard let lineRegex = try? NSRegularExpression(pattern: linePattern),
              let wordRegex = try? NSRegularExpression(pattern: wordPattern) else {
            return ([], nil)
        }

        var lines: [LyricsLineDto] = []
        var karaokeLines: [KaraokeLineDto] = []

        for rawLine in content.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            guard let lineMatch = lineRegex.firstMatch(in: line, range: fullRange) else { continue }
            let lineStart = Int(nsLine.substring(with: lineMatch.range(at: 1))) ?? 0

            let wordMatches = wordRegex.matches(in: line, range: fullRange)
            if wordMatches.isEmpty {
                // Line-only line: `[lineStart,lineDuration]` followed by
                // plain text with no word tags. Keep it as a line-timed
                // line (no karaoke entry) so the caller can stash it as
                // the line-level fallback; never synthesize word timing.
                let text = nsLine.substring(from: lineMatch.range.location + lineMatch.range.length)
                    .trimmingCharacters(in: .whitespaces)
                if !text.isEmpty {
                    lines.append(LyricsLineDto(content: text.lyricsNoteIfEmpty, offsetMs: lineStart))
                }
                continue
            }
            var words: [SeoWord] = []
            for match in wordMatches {
                let offset = Int(nsLine.substring(with: match.range(at: 1))) ?? 0
                let duration = Int(nsLine.substring(with: match.range(at: 2))) ?? 0
                let text = nsLine.substring(with: match.range(at: 3))
                guard !text.isEmpty else { continue }
                words.append(SeoWord(text: text, startMs: lineStart + offset, endMs: lineStart + offset + duration))
            }
            guard !words.isEmpty else { continue }

            // Line text: words joined without a separator (Chinese lines
            // have no spaces between characters).
            let lineText = words.map(\.text).joined()
            lines.append(LyricsLineDto(content: lineText.lyricsNoteIfEmpty, offsetMs: lineStart))

            // Syllables: one per word, glued together (isPartOfWord) so
            // the line renders without spaces, while each syllable keeps
            // its own start/end for per-character highlighting.
            var syllables: [KaraokeSyllableDto] = []
            for (index, word) in words.enumerated() {
                syllables.append(KaraokeSyllableDto(
                    text: word.text,
                    startMs: word.startMs,
                    endMs: max(word.endMs, word.startMs + 1),
                    isPartOfWord: index < words.count - 1
                ))
            }
            let lineEnd = words.map(\.endMs).max() ?? lineStart
            karaokeLines.append(KaraokeLineDto(
                syllables: syllables,
                startMs: lineStart,
                endMs: lineEnd
            ))
        }

        lines.sort { ($0.offsetMs ?? 0) < ($1.offsetMs ?? 0) }
        karaokeLines.sort { $0.startMs < $1.startMs }
        guard !lines.isEmpty else { return ([], nil) }
        let karaoke = karaokeLines.isEmpty ? nil : KaraokeLyricsDto(
            lines: karaokeLines, songWriters: [], providerCode: nil, providerName: "汽水音乐"
        )
        return (lines, karaoke)
    }

    /// Cover URL from a seo_track album dict: `urls[0] + uri + "~" +
    /// template_prefix + "-resize:960:960.png"`.
    private func coverURL(from album: [String: Any]) -> String? {
        guard let urlCover = album["url_cover"] as? [String: Any] else {
            for key in ["cover", "pic", "picUrl", "coverUrl", "image", "cover_url"] {
                if let url = album[key] as? String, !url.isEmpty { return url }
            }
            return nil
        }
        guard let urls = urlCover["urls"] as? [String], let base = urls.first,
              let uri = urlCover["uri"] as? String, !uri.isEmpty else { return nil }
        let template = (urlCover["template_prefix"] as? String) ?? ""
        if template.isEmpty {
            return base + uri
        }
        return base + uri + "~" + template + "-resize:960:960.png"
    }

    /// Timed lyrics for one Qishui track id, via seo_track (no login).
    /// Returns the line-level DTO plus, when word timing is present, the
    /// word-timed karaoke DTO (published to the store by the caller).
    private func seoTrackLyrics(for trackId: String, deadline: Date? = nil) throws -> (dto: LyricsDto, karaoke: KaraokeLyricsDto?) {
        var components = URLComponents(string: Self.seoTrackBase)!
        components.queryItems = [
            URLQueryItem(name: "track_id", value: trackId),
            URLQueryItem(name: "device_platform", value: "web"),
        ]
        guard let url = components.url else {
            throw LyricsError.decodingError
        }
        if let deadline, deadline.timeIntervalSinceNow <= 0 {
            writeDebugLog("[汽水音乐] playback budget \(Self.playbackBudget)s exceeded before seo_track for \(trackId); falling through to QQ/NetEase/Kugou")
            throw QishuiChainAbort.budgetExceeded
        }

        let timeout = deadline.map { min(8, max(0.1, $0.timeIntervalSinceNow)) }
        let (data, _) = try fetchData(from: url, session: seoSession, timeout: timeout)
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LyricsError.decodingError
        }
        // Error payload, e.g. {"status_code":1000091, ...} for unknown songs.
        if let statusCode = json["status_code"] as? NSNumber, statusCode.intValue != 0 {
            writeDebugLog("[汽水音乐] seo_track for \(trackId) returned status_code \(statusCode.intValue)")
            throw LyricsError.noSuchSong
        }
        guard let lyric = json["lyric"] as? [String: Any],
              let content = lyric["content"] as? String, !content.isEmpty else {
            writeDebugLog("[汽水音乐] seo_track for \(trackId) has no lyric content")
            throw LyricsError.noSuchSong
        }

        let (lines, karaoke) = parseSeoLyric(content)
        guard !lines.isEmpty else {
            throw LyricsError.noSuchSong
        }

        var cover: String?
        if let seoTrack = json["seo_track"] as? [String: Any],
           let track = seoTrack["track"] as? [String: Any],
           let album = track["album"] as? [String: Any] {
            cover = coverURL(from: album)
        }

        // The word-timed karaoke DTO is built by parseSeoLyric before the
        // cover is known; attach it here so the custom view's big cover
        // comes from the same seo_track album art as the line DTO.
        var finalKaraoke = karaoke
        if let cover, finalKaraoke?.coverArtURL == nil {
            finalKaraoke?.coverArtURL = cover
        }

        let dto = LyricsDto(
            lines: lines,
            timeSynced: true,
            romanization: lines.map(\.content).canBeRomanized ? .canBeRomanized : .original,
            providerCredit: "汽水音乐",
            coverArtURL: cover
        )
        return (dto, finalKaraoke)
    }

    /// Search candidates for the manual match UI. Qishui lyrics come
    /// from seo_track with real word timing, so hasWordTiming is true.
    func searchCandidates(keyword: String) throws -> [ManualMatchCandidate] {
        let tracks = try searchTracks(keyword, form: "manual", options: UserDefaults.lyricsOptions)
        return tracks.map { track in
            ManualMatchCandidate(
                provider: .qishui,
                providerTrackId: track.id,
                title: track.name,
                artist: track.artistNames,
                hasWordTiming: true
            )
        }
    }

    /// Lyrics for one Qishui track id, by seo_track. Used by the manual
    /// match override (fetch a chosen track directly, no search).
    func lyricsForTrackId(_ trackId: String, spotifyTrackId: String) throws -> LyricsDto {
        let (dto, karaoke) = try seoTrackLyrics(for: trackId)
        if let karaoke = karaoke {
            KaraokeLyricsStore.shared.set(trackId: spotifyTrackId, lyrics: karaoke)
        }
        return dto
    }

    // MARK: - LyricsRepository

    /// Word-timed Qishui lyrics when available; otherwise the best
    /// line-only Qishui result stashed along the way (wordTimed=false),
    /// which the caller holds as fallback while QQ/NetEase try for word
    /// timing. Throws when Qishui found nothing at all.
    private func qishuiLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> (dto: LyricsDto, wordTimed: Bool) {
        // Playback runs under the caller's 12 s chain budget; downloads
        // (LyricsDownloadHTTP context) have their own pacing and keep the
        // uncapped retry behaviour.
        let playbackPolicy = !LyricsDownloadHTTP.isDownloading
        if playbackPolicy, let remaining = emptyBodyCircuitRemaining() {
            writeDebugLog("[汽水音乐] empty-body circuit active (\(remaining)s left), skipping Qishui for '\(query.title)' / '\(query.primaryArtist)'")
            throw LyricsError.noSuchSong
        }
        let deadline = playbackPolicy ? Date().addingTimeInterval(Self.playbackBudget) : nil

        let strippedTitle = query.title.strippedTrackTitle

        // Keyword forms, one round each: title+artist → title → artist.
        // A search that finds nothing does not abandon the remaining
        // forms — a different keyword can still succeed (e.g. the
        // combined form tripping a filter the title alone does not).
        // Chain aborts (signer disabled/failed, empty-body circuit,
        // budget) throw out of searchTracks and end the stage at once.
        // Duplicate forms are skipped.
        let forms: [(label: String, keyword: String)] = [
            ("title+artist", "\(strippedTitle) \(query.primaryArtist)"),
            ("title", strippedTitle),
            ("artist", query.primaryArtist),
        ]

        var seenKeywords = Set<String>()
        var lineOnlyStash: LyricsDto?
        for form in forms {
            let keyword = form.keyword.trimmingCharacters(in: .whitespaces)
            guard !keyword.isEmpty, seenKeywords.insert(keyword).inserted else { continue }
            if let deadline, deadline.timeIntervalSinceNow <= 0 {
                writeDebugLog("[汽水音乐] playback budget \(Self.playbackBudget)s exceeded before form=\(form.label) keyword='\(keyword)'; falling through to QQ/NetEase/Kugou")
                throw QishuiChainAbort.budgetExceeded
            }

            // Cancellation and chain aborts (signer, circuit, budget)
            // throw; every other search failure comes back as an empty
            // list and the next form gets its round.
            let tracks = try searchTracks(keyword, form: form.label, options: options, deadline: deadline, playbackPolicy: playbackPolicy)

            guard let track = bestMatch(tracks: tracks, title: strippedTitle, artist: query.primaryArtist) else {
                continue
            }

            do {
                let (dto, karaoke) = try seoTrackLyrics(for: track.id, deadline: deadline)
                // Word-first rule (Brandy 2026-12-12): word timing wins
                // outright. A line-only seo_track result does not win
                // yet — it is stashed and QQ/NetEase still get their
                // word-timing chance; only when no provider has word
                // timing does the stashed Qishui line result serve as
                // fallback, ahead of Kugou line lyrics.
                guard let karaoke else {
                    if lineOnlyStash == nil {
                        var stash = dto
                        if stash.coverArtURL == nil {
                            stash.coverArtURL = track.coverURL
                        }
                        lineOnlyStash = stash
                        writeDebugLog("[汽水音乐] seo_track for '\(track.name)' line-only (\(dto.lines.count) lines), stashed as 整行兜底; QQ/NetEase word timing still first")
                    }
                    continue
                }
                // Publish the real word-timed karaoke so the custom view
                // scrolls word by word; the line-synced publisher skips
                // tracks the store already has (see wasSet in
                // publishLineSyncedKaraokeLyrics). Prefer the seo_track
                // cover when the search result had none; the karaoke DTO
                // published below carries the same cover so the custom view
                // can show the big album art.
                let effectiveCover = dto.coverArtURL ?? track.coverURL
                do {
                    var karaokeWithCover = karaoke
                    if karaokeWithCover.coverArtURL == nil {
                        karaokeWithCover.coverArtURL = effectiveCover
                    }
                    KaraokeLyricsStore.shared.set(trackId: query.spotifyTrackId, lyrics: karaokeWithCover)
                }
                // Prefer the seo_track cover when the search result had none.
                if dto.coverArtURL == nil, let cover = track.coverURL {
                    var withCover = dto
                    withCover.coverArtURL = cover
                    return (withCover, true)
                }
                return (dto, true)
            } catch let abort as QishuiChainAbort {
                // Budget ran out mid-stage; do not burn the next form.
                throw abort
            } catch let error as URLError {
                if let deadline, deadline.timeIntervalSinceNow <= 0 {
                    writeDebugLog("[汽水音乐] playback budget \(Self.playbackBudget)s exceeded during seo_track for '\(track.name)'; falling through to QQ/NetEase/Kugou")
                    throw QishuiChainAbort.budgetExceeded
                }
                // Transport failure on seo_track — likely the same block as the search.
                throw error
            } catch {
                // Parse failure (no timed lyrics for this track) — try the next form.
                writeDebugLog("[汽水音乐] seo_track for '\(track.name)' has no timed lyrics, trying next form")
                continue
            }
        }

        if let lineOnlyStash {
            return (lineOnlyStash, false)
        }
        throw LyricsError.noSuchSong
    }

    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        do {
            let (dto, wordTimed) = try qishuiLyrics(query, options: options)
            if wordTimed {
                return dto
            }
            // Line-only Qishui result: hold it as fallback while
            // QQ/NetEase try for word timing; NetEase serves the stash
            // instead of Kugou when no word timing exists anywhere.
            writeDebugLog("[汽水音乐] Qishui line-only result held as 整行兜底 for '\(query.title)' / '\(query.primaryArtist)'; trying QQ/NetEase word timing first")
            return try qqFallback.getLyrics(query, options: options, lineFallback: dto)
        } catch {
            // Any Qishui failure (blocked, empty, no match, no timed lyrics)
            // falls back to QQ Music, then NetEase, then Kugou — never a missing song by itself.
            writeDebugLog("[汽水音乐] Qishui failed for '\(query.title)' / '\(query.primaryArtist)' (\(error)), falling back to QQ音乐")
            return try qqFallback.getLyrics(query, options: options)
        }
    }
}
