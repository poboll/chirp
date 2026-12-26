import Foundation

/// 图标来源决策：优先 CDN（poboll/app-icons via jsdelivr），未命中的应用回落内嵌 data URI。
/// manifest 每天刷新一次，失败静默降级（下一次上报仍可用旧缓存或 data URI）。
final class IconProvider {
    private let config: Config
    private let session: URLSession
    private(set) var knownSlugs: Set<String> = []
    private var nextFetch = Date.distantPast
    private var fetching = false

    deinit { session.invalidateAndCancel() }

    init(config: Config) {
        self.config = config
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        self.session = URLSession(configuration: cfg)
    }

    func refreshManifestIfNeeded() {
        guard !fetching, Date() >= nextFetch else { return }
        guard let url = URL(string: config.iconManifestUrl) else { return }
        fetching = true
        let task = session.dataTask(with: url) { [weak self] data, response, _ in
            let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let slugs = (response as? HTTPURLResponse)?.statusCode == 200
                ? (object?["apps"] as? [String: String]).map { Set($0.values) } : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.fetching = false
                if let slugs { self.knownSlugs = slugs }
                self.nextFetch = Date().addingTimeInterval(slugs == nil ? 60 : 86_400)
            }
        }
        task.resume()
    }

    /// 命中 CDN 时返回 (url, nil)；否则 (nil, dataURI)。
    func icon(forApp name: String, bundleName: String?, localFallback: @autoclosure () -> String?) -> (url: String?, base64: String?) {
        refreshManifestIfNeeded()
        for candidate in [name, bundleName ?? ""] {
            let slug = iconSlug(candidate)
            if !slug.isEmpty && knownSlugs.contains(slug) {
                return ("\(config.iconBase)/\(slug).png", nil)
            }
        }
        return (nil, config.usesCompanion ? nil : localFallback())
    }
}
