import Foundation

struct LyricsOptions: Codable, Hashable {
    /// Default Qishui signer service (see QishuiLyricsRepository). Plain
    /// HTTP on a bare IP: the host app allows arbitrary loads
    /// (NSAllowsArbitraryLoads), so no ATS exception is needed.
    static let defaultQishuiSignerURL = "http://103.236.75.83:8899/sign"
    static let defaultQishuiSignerToken = "b356ad402bc31ee9e5a99cfdbf41eaa39961a562251c3359"

    var romanization: Bool
    var showFallbackReasons: Bool
    var hideOnError: Bool

    /// Qishui search signing. Unsigned search answers with an empty body,
    /// so when this is off (or signing fails) Qishui is skipped entirely
    /// and the chain falls through to QQ Music.
    var qishuiSignerEnabled: Bool
    var qishuiSignerURL: String
    var qishuiSignerToken: String

    init(
        romanization: Bool,
        showFallbackReasons: Bool,
        hideOnError: Bool,
        qishuiSignerEnabled: Bool = true,
        qishuiSignerURL: String = LyricsOptions.defaultQishuiSignerURL,
        qishuiSignerToken: String = LyricsOptions.defaultQishuiSignerToken
    ) {
        self.romanization = romanization
        self.showFallbackReasons = showFallbackReasons
        self.hideOnError = hideOnError
        self.qishuiSignerEnabled = qishuiSignerEnabled
        self.qishuiSignerURL = qishuiSignerURL
        self.qishuiSignerToken = qishuiSignerToken
    }

    private enum CodingKeys: String, CodingKey {
        case romanization, showFallbackReasons, hideOnError
        case qishuiSignerEnabled, qishuiSignerURL, qishuiSignerToken
    }

    // Settings saved before the signer fields existed must keep decoding;
    // they get the signer defaults (enabled, default service).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        romanization = try container.decodeIfPresent(Bool.self, forKey: .romanization) ?? false
        showFallbackReasons = try container.decodeIfPresent(Bool.self, forKey: .showFallbackReasons) ?? true
        hideOnError = try container.decodeIfPresent(Bool.self, forKey: .hideOnError) ?? false
        qishuiSignerEnabled = try container.decodeIfPresent(Bool.self, forKey: .qishuiSignerEnabled) ?? true
        qishuiSignerURL = try container.decodeIfPresent(String.self, forKey: .qishuiSignerURL) ?? Self.defaultQishuiSignerURL
        qishuiSignerToken = try container.decodeIfPresent(String.self, forKey: .qishuiSignerToken) ?? Self.defaultQishuiSignerToken
    }

    var downloadOptions: Self {
        var options = self
        options.showFallbackReasons = false
        options.hideOnError = false
        return options
    }
}
