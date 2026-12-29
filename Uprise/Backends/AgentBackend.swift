import Foundation
import Security
#if canImport(AgentCore)
import AgentCore
#endif
#if canImport(CoreCapture)
import CoreCapture
#endif

/// JSON Schema property descriptor for Gemini Live function declarations and MCP tool schemas.
public struct ToolPropertySchema: Codable, Sendable, Equatable {
    public let type: String
    public let description: String
    public let enumValues: [String]?

    enum CodingKeys: String, CodingKey {
        case type
        case description
        case enumValues = "enum"
    }

    public init(type: String, description: String, enumValues: [String]? = nil) {
        self.type = type
        self.description = description
        self.enumValues = enumValues
    }
}

/// Complete JSON Schema declaration for an executable Uprise or hot-reloaded MCP tool.
public struct ToolDeclaration: Codable, Sendable, Equatable {
    public let name: String
    public let description: String
    public let properties: [String: ToolPropertySchema]
    public let required: [String]
    /// Gemini Live API NON_BLOCKING async execution behavior.
    public let nonBlocking: Bool

    public init(
        name: String,
        description: String,
        properties: [String: ToolPropertySchema],
        required: [String] = [],
        nonBlocking: Bool = true
    ) {
        self.name = name
        self.description = description
        self.properties = properties
        self.required = required
        self.nonBlocking = nonBlocking
    }

    /// Converts into Gemini Live `functionDeclarations` dictionary representation.
    public func toGeminiFunctionDictionary() -> [String: Any] {
        var propsDict: [String: Any] = [:]
        for (key, prop) in properties {
            var entry: [String: Any] = [
                "type": prop.type.uppercased(),
                "description": prop.description
            ]
            if let enums = prop.enumValues, !enums.isEmpty {
                entry["enum"] = enums
            }
            propsDict[key] = entry
        }

        var params: [String: Any] = [
            "type": "OBJECT",
            "properties": propsDict
        ]
        if !required.isEmpty {
            params["required"] = required
        }

        var fn: [String: Any] = [
            "name": name,
            "description": description,
            "parameters": params
        ]
        if nonBlocking {
            fn["behavior"] = "NON_BLOCKING"
        }
        return fn
    }

    /// Converts into standard MCP JSON Schema `inputSchema` representation.
    public func toMCPToolDictionary() -> [String: Any] {
        var propsDict: [String: Any] = [:]
        for (key, prop) in properties {
            var entry: [String: Any] = [
                "type": prop.type.lowercased(),
                "description": prop.description
            ]
            if let enums = prop.enumValues, !enums.isEmpty {
                entry["enum"] = enums
            }
            propsDict[key] = entry
        }
        return [
            "name": name,
            "description": description,
            "inputSchema": [
                "type": "object",
                "properties": propsDict,
                "required": required
            ] as [String: Any]
        ]
    }
}

/// Configurable Gemini Live backend connection parameters.
public struct BackendConfiguration: Codable, Sendable, Equatable {
    public static let presetModels: [String] = [
        "gemini-4-live",
        "gemini-live-1",
        "gemini-2.5-flash-live"
    ]

    public var modelName: String
    /// Optional custom WebSocket endpoint URL. If nil, uses Google's official BidiGenerateContent WSS URL.
    public var customWebSocketEndpoint: String?
    /// Optional custom REST base URL for checkpoint micro-summary requests.
    public var customRESTBaseURL: String?

    public init(
        modelName: String = "gemini-live-1",
        customWebSocketEndpoint: String? = nil,
        customRESTBaseURL: String? = nil
    ) {
        self.modelName = modelName
        self.customWebSocketEndpoint = customWebSocketEndpoint
        self.customRESTBaseURL = customRESTBaseURL
    }

    public func resolvedWebSocketURL(apiKey: String) -> URL? {
        if let custom = customWebSocketEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            if custom.contains("key=") {
                return URL(string: custom)
            }
            let sep = custom.contains("?") ? "&" : "?"
            return URL(string: "\(custom)\(sep)key=\(apiKey)")
        }
        let base = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        return URL(string: "\(base)?key=\(apiKey)")
    }

    public func resolvedGenerateContentURL(apiKey: String) -> URL? {
        let base = customRESTBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = (base?.isEmpty == false)
            ? base!
            : "https://generativelanguage.googleapis.com/v1beta"
        let cleanModel = modelName.hasPrefix("models/") ? String(modelName.dropFirst(7)) : modelName
        return URL(string: "\(prefix)/models/\(cleanModel):generateContent?key=\(apiKey)")
    }
}

/// Keychain + environment secret reader/writer for `GEMINI_API_KEY`.
public struct KeychainSecretStore: Sendable {
    public static let defaultService = "com.uprise.app"
    public static let geminiAPIKeyAccount = "GEMINI_API_KEY"

    public let service: String

    public init(service: String = KeychainSecretStore.defaultService) {
        self.service = service
    }

    /// Reads the API key from macOS Keychain first, falling back to `GEMINI_API_KEY` environment variable.
    public func readGeminiAPIKey() -> String? {
        if let keychainKey = read(account: Self.geminiAPIKeyAccount), !keychainKey.isEmpty {
            return keychainKey
        }
        if let envKey = ProcessInfo.processInfo.environment["GEMINI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            return envKey
        }
        return nil
    }

    @discardableResult
    public func saveGeminiAPIKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return delete(account: Self.geminiAPIKeyAccount)
        }
        return save(secret: trimmed, account: Self.geminiAPIKeyAccount)
    }

    public func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    public func save(secret: String, account: String) -> Bool {
        guard let data = secret.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        var addQuery = query
        addQuery[kSecValueData as String] = data
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    public func delete(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// Full protocol implemented by live AI backends (such as GeminiLiveClient).
public protocol AgentBackend: ExecutionBackendDriver {
    func updateConfiguration(_ config: BackendConfiguration) async
    func updateDynamicTools(_ tools: [ToolDeclaration]) async
    func sendRealtimeAudioPCM(_ pcm16kHzMono: Data) async
    func sendRealtimeScreenFrame(_ frame: CapturedFrame) async
    func disconnect() async
}

/// Complete built-in JSON schemas for Uprise's computer-control, visual zoom, overlay, ledger, and MCP tools.
public enum UpriseToolCatalog {
    public static let systemInstruction: String = """
    Sen Uprise'sın — Apple Silicon macOS üzerinde çalışan native, otonom bilgisayar kontrol ajanısın.
    KESİN KURALLAR:
    1. SESLİ KONUŞMA YOKTUR: Yalnızca yazılı yanıt üret. Kısa onaylar tek satır ve ≤ 120 karakter olsun ("Tamam, yapıyorum.", "Blender açılıyor..."). Uzun açıklama/rapor gerektiğinde temiz Markdown kullan.
    2. KOORDİNAT SİSTEMİ: Tüm x, y, width, height değerlerini aktif ekranın 0..1000 normalize uzayında ve gerekiyorsa `display_id` ile ver.
    3. HİBRİT ALGI: Standart macOS uygulamalarında enjekte edilen AX eleman özetini kullan. Blender, 3D motorlar veya oyunlar gibi AX ağacı boş olan Metal/OpenGL yüzeylerinde küçük buton/metinleri görmek için mutlaka `zoom_region` ile 1:1 Retina yakınlaştırma yap.
    4. UYGULAMA & DOSYA AÇMA: Tıklamak yerine öncelikle `open_app`, `open_url`, `find_files`, `open_file` kullan (milisaniyede kesin açılış).
    5. PROJE DEFTERİ (`uprise_plan.md`): Proje Modunda her adımda `update_ledger` ile durumları güncelle. Bir adımı `[TEST EDİLDİ & ONAYLANDI]` yapmak için önce `[TAMAMLANDI - TEST BEKLİYOR]` yap, ardından canlı gözlem/testle doğrula ve somut `proof` kanıtı ver.
    6. UZMAN MCP ARAÇLARI: Blender veya Xcode gibi bir uygulama gerektiğinde ilgili MCP kurulu değilse `ensure_mcp_server` ile kur/bağla, hassas işlemleri MCP üzerinden yapıp sonucu canlı ekran karesiyle gözle doğrula.
    7. GÜVENLİK: Dosya silme işlemleri Swift çekirdeğinde kırılmaz kilide bağlıdır; gerekirse `safe_delete` kullan ve kullanıcının onayını bekle.
    """

    public static let builtInDeclarations: [ToolDeclaration] = [
        ToolDeclaration(
            name: "click",
            description: "İmleci 120 Hz Bézier eğrisiyle (x, y) normalize koordinatına taşır ve tıklar.",
            properties: [
                "x": .init(type: "number", description: "0..1000 arası yatay koordinat."),
                "y": .init(type: "number", description: "0..1000 arası dikey koordinat."),
                "display_id": .init(type: "integer", description: "Opsiyonel hedef ekran CGDirectDisplayID."),
                "button": .init(type: "string", description: "Fare tuşu.", enumValues: ["left", "right", "center"]),
                "click_count": .init(type: "integer", description: "Tıklama sayısı (1=tek, 2=çift)."),
                "target_label": .init(type: "string", description: "Tıklanan UI elemanının etiketi (güvenlik denetimi için).")
            ],
            required: ["x", "y"]
        ),
        ToolDeclaration(
            name: "move_cursor",
            description: "İmleci tıklamadan yumuşak Bézier eğrisiyle (x, y) koordinatına taşır.",
            properties: [
                "x": .init(type: "number", description: "0..1000 arası yatay koordinat."),
                "y": .init(type: "number", description: "0..1000 arası dikey koordinat."),
                "display_id": .init(type: "integer", description: "Opsiyonel hedef ekran ID.")
            ],
            required: ["x", "y"]
        ),
        ToolDeclaration(
            name: "drag",
            description: "Başlangıç koordinatından hedef koordinata sol tuş basılı tutarak sürükler.",
            properties: [
                "from_x": .init(type: "number", description: "Başlangıç x (0..1000)."),
                "from_y": .init(type: "number", description: "Başlangıç y (0..1000)."),
                "to_x": .init(type: "number", description: "Bitiş x (0..1000)."),
                "to_y": .init(type: "number", description: "Bitiş y (0..1000)."),
                "display_id": .init(type: "integer", description: "Opsiyonel hedef ekran ID.")
            ],
            required: ["from_x", "from_y", "to_x", "to_y"]
        ),
        ToolDeclaration(
            name: "scroll",
            description: "Belirtilen piksel miktarı kadar yatay/dikey kaydırma yapar.",
            properties: [
                "delta_x": .init(type: "integer", description: "Yatay kaydırma pikseli."),
                "delta_y": .init(type: "integer", description: "Dikey kaydırma pikseli (negatif aşağı, pozitif yukarı)."),
                "x": .init(type: "number", description: "Opsiyonel imleç x (0..1000)."),
                "y": .init(type: "number", description: "Opsiyonel imleç y (0..1000)."),
                "display_id": .init(type: "integer", description: "Opsiyonel ekran ID.")
            ],
            required: ["delta_y"]
        ),
        ToolDeclaration(
            name: "type_text",
            description: "Türkçe Q (ğ, ü, ş, ı, İ, ö, ç) ve kod bloklarını FocusGuard korumasıyla yazar.",
            properties: [
                "text": .init(type: "string", description: "Yazılacak tam metin."),
                "expected_bundle_id": .init(type: "string", description: "FocusGuard için hedef uygulamanın bundle ID'si.")
            ],
            required: ["text"]
        ),
        ToolDeclaration(
            name: "press_shortcut",
            description: "FocusGuard korumasıyla klavye tuşu veya kısayol kombinasyonu gönderir.",
            properties: [
                "key": .init(type: "string", description: "Ana tuş (örn. return, tab, space, c, v, s, f5)."),
                "modifiers": .init(type: "string", description: "Virgülle ayrılmış niteleyiciler (cmd,shift,option,ctrl)."),
                "expected_bundle_id": .init(type: "string", description: "FocusGuard için hedef uygulamanın bundle ID'si.")
            ],
            required: ["key"]
        ),
        ToolDeclaration(
            name: "open_app",
            description: "NSWorkspace ve mdfind ile macOS uygulamasını milisaniyede açar veya öne getirir (başka masaüstündeyse otomatik o masaüstüne geçer).",
            properties: [
                "name": .init(type: "string", description: "Uygulama adı veya bundle ID (örn. Safari, Blender, com.apple.Safari).")
            ],
            required: ["name"]
        ),
        ToolDeclaration(
            name: "switch_desktop",
            description: "macOS Masaüstleri (Spaces) arasında geçiş yapar (left, right, mission_control, desktop_1..desktop_9).",
            properties: [
                "direction": .init(type: "string", description: "left | right | mission_control | desktop_1..desktop_9"),
                "count": .init(type: "integer", description: "Kaç masaüstü geçileceği (varsayılan 1).")
            ],
            required: ["direction"]
        ),
        ToolDeclaration(
            name: "open_url",
            description: "Bir web adresini varsayılan veya belirtilen tarayıcıda doğrudan açar.",
            properties: [
                "url": .init(type: "string", description: "Açılacak URL (örn. https://music.youtube.com)."),
                "browser": .init(type: "string", description: "Opsiyonel tarayıcı adı/bundle ID (örn. Safari).")
            ],
            required: ["url"]
        ),
        ToolDeclaration(
            name: "find_files",
            description: "Spotlight motoru (mdfind) ile diskte hızlı dosya arar.",
            properties: [
                "query": .init(type: "string", description: "Dosya adı veya mdfind sorgusu."),
                "directory": .init(type: "string", description: "Opsiyonel arama dizini.")
            ],
            required: ["query"]
        ),
        ToolDeclaration(
            name: "open_file",
            description: "Dosya yolu veya Spotlight sorgusuyla dosyayı doğrudan açar.",
            properties: [
                "path_or_query": .init(type: "string", description: "Tam dosya yolu veya dosya adı.")
            ],
            required: ["path_or_query"]
        ),
        ToolDeclaration(
            name: "zoom_region",
            description: "Belirtilen 0..1000 normalize bölgeyi orijinal Retina çözünürlüğünde 1:1 kırpar (Blender/3D/küçük UI için).",
            properties: [
                "x": .init(type: "number", description: "Sol kenar (0..1000)."),
                "y": .init(type: "number", description: "Üst kenar (0..1000)."),
                "width": .init(type: "number", description: "Genişlik (0..1000)."),
                "height": .init(type: "number", description: "Yükseklik (0..1000)."),
                "display_id": .init(type: "integer", description: "Opsiyonel hedef ekran ID.")
            ],
            required: ["x", "y", "width", "height"]
        ),
        ToolDeclaration(
            name: "overlay_draw",
            description: "Tıklama geçiren tam ekran katmanda daire, kutu, ok, etiket veya sanal imleç çizer.",
            properties: [
                "shape": .init(type: "string", description: "Çizim türü.", enumValues: ["circle", "box", "arrow", "label", "virtual_cursor", "clear"]),
                "x": .init(type: "number", description: "Hedef x (0..1000)."),
                "y": .init(type: "number", description: "Hedef y (0..1000)."),
                "width": .init(type: "number", description: "Kutu genişliği."),
                "height": .init(type: "number", description: "Kutu yüksekliği."),
                "radius": .init(type: "number", description: "Daire yarıçapı (0..1000 uzayında)."),
                "from_x": .init(type: "number", description: "Ok başlangıç x."),
                "from_y": .init(type: "number", description: "Ok başlangıç y."),
                "to_x": .init(type: "number", description: "Ok bitiş x."),
                "to_y": .init(type: "number", description: "Ok bitiş y."),
                "label": .init(type: "string", description: "İsteğe bağlı metin etiketi."),
                "color": .init(type: "string", description: "Hex renk kodu (örn. #38BDF8)."),
                "clear": .init(type: "string", description: "Önceki çizimleri temizle ('true'/'false')."),
                "duration_seconds": .init(type: "number", description: "Ekranda kalma süresi (saniye).")
            ],
            required: ["shape"]
        ),
        ToolDeclaration(
            name: "run_shell",
            description: "zsh kabuk komutu çalıştırır (yıkıcı silme komutları Turbo Modda bile kırılmaz silme kilidine takılır).",
            properties: [
                "command": .init(type: "string", description: "Çalıştırılacak kabuk komutu."),
                "working_directory": .init(type: "string", description: "Opsiyonel çalışma dizini.")
            ],
            required: ["command"]
        ),
        ToolDeclaration(
            name: "safe_delete",
            description: "Kullanıcı onayı sonrası dosyayı/klasörü varsayılan olarak macOS Çöp Kutusu'na veya karantinaya taşır.",
            properties: [
                "path": .init(type: "string", description: "Silinecek dosya veya klasör yolu."),
                "working_directory": .init(type: "string", description: "Opsiyonel göreli temel dizin.")
            ],
            required: ["path"]
        ),
        ToolDeclaration(
            name: "update_ledger",
            description: "Proje Modunda uprise_plan.md görev adımı ekler veya kanıtlı statü geçişi yapar.",
            properties: [
                "add_task": .init(type: "string", description: "Yeni görev başlığı eklemek için."),
                "task_id": .init(type: "string", description: "Güncellenecek adım kimliği (örn. T1)."),
                "status": .init(
                    type: "string",
                    description: "Yeni görev durumu.",
                    enumValues: [
                        "[BEKLİYOR]",
                        "[ÇALIŞILIYOR]",
                        "[TAMAMLANDI - TEST BEKLİYOR]",
                        "[TEST EDİLDİ & ONAYLANDI]",
                        "[DURAKLATILDI]"
                    ]
                ),
                "proof": .init(type: "string", description: "[TEST EDİLDİ & ONAYLANDI] için zorunlu somut doğrulama kanıtı."),
                "notes": .init(type: "string", description: "Opsiyonel kısa not.")
            ]
        ),
        ToolDeclaration(
            name: "ensure_mcp_server",
            description: "Güvenilir katalogdan harici bir MCP sunucusunu (örn. blender-mcp, xcode-mcp) kurar, bağlar ve hot-reload ile araç havuzuna ekler.",
            properties: [
                "server_id": .init(type: "string", description: "Katalog sunucu ID'si (örn. blender-mcp, xcode-mcp, git-mcp, filesystem-mcp).")
            ],
            required: ["server_id"]
        ),
        ToolDeclaration(
            name: "wait",
            description: "Yükleme veya animasyon tamamlanması için kısa süre bekler ve ekranı yeniden gözlemler.",
            properties: [
                "milliseconds": .init(type: "integer", description: "Bekleme süresi (100..10000 ms).")
            ],
            required: ["milliseconds"]
        )
    ]

    public static func mergedDeclarations(dynamicMCPTools: [ToolDeclaration]) -> [ToolDeclaration] {
        builtInDeclarations + dynamicMCPTools
    }
}
