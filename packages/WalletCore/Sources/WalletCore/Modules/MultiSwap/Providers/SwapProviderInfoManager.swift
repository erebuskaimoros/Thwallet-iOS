import Alamofire
import Combine
import Foundation
import HsToolKit
import ObjectMapper

public class SwapProviderInfoManager {
    private let api: USwapMultiSwapApi
    private var cache: [String: ProviderInfo]?
    private var syncTask: Task<Void, Never>?
    private let providerInfoUpdatedSubject = PassthroughSubject<Void, Never>()

    public var hasCache: Bool {
        cache != nil
    }

    var providerInfoUpdatedPublisher: AnyPublisher<Void, Never> {
        providerInfoUpdatedSubject.eraseToAnyPublisher()
    }

    init(api: USwapMultiSwapApi) {
        self.api = api
    }

    convenience init(networkManager: NetworkManager, apiKey: String?) {
        let baseURL = URL(string: "\(AppConfig.swapApiUrl)/v3")!
        let api = USwapMultiSwapApi(baseURL: baseURL, apiKey: apiKey, networkManager: networkManager)
        self.init(api: api)
    }

    func info(providerId: String) async -> ProviderInfo? {
        await preload()

        return cachedInfo(providerId: providerId)
    }

    func contacts(providerId: String) -> Contacts? {
        cachedInfo(providerId: providerId)?.contacts
    }

    func preload() async {
        guard cache == nil else {
            return
        }

        startPreload()

        if let syncTask {
            await syncTask.value
        }
    }

    public func startPreload() {
        guard cache == nil, syncTask == nil else {
            return
        }

        let syncTask = Task { [weak self] in
            guard let self else {
                return
            }

            await sync()
            self.syncTask = nil
        }
        self.syncTask = syncTask
    }

    private func cachedInfo(providerId: String) -> ProviderInfo? {
        let providerName = providerId.stripping(prefix: "u_").uppercased()
        return cache?[providerName]
    }

    private func sync() async {
        do {
            let descriptors = try await api.providers()
            cache = Self.index(descriptors: descriptors)
            providerInfoUpdatedSubject.send()
        } catch {
            print(error)
        }
    }

    /// Indexes provider info by upper-cased id, dropping rows without a usable id instead of failing sync.
    static func index(descriptors: [USwapMultiSwapApi.ProviderDescriptor]) -> [String: ProviderInfo] {
        var indexed = [String: ProviderInfo]()
        for descriptor in descriptors {
            let id = descriptor.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else {
                continue
            }
            let key = id.uppercased()
            if indexed[key] == nil {
                indexed[key] = ProviderInfo(provider: id, contacts: descriptor.contacts)
            }
        }
        return indexed
    }
}

extension SwapProviderInfoManager {
    struct ProviderInfo {
        let provider: String
        let contacts: Contacts?
    }

    struct Contacts {
        let email: String?
        let telegram: String?
        let twitter: String?
        let website: String?
    }

    struct ProviderResponse: ImmutableMappable {
        let provider: String
        let contacts: Contacts?

        init(map: Map) throws {
            provider = try map.value("provider")
            contacts = try? Contacts(map: map)
        }
    }
}

extension SwapProviderInfoManager.Contacts: ImmutableMappable {
    init(map: Map) throws {
        email = try? map.value("contacts.email")
        telegram = try? map.value("contacts.telegram")
        twitter = try? map.value("contacts.twitter")
        website = try? map.value("contacts.website")
    }
}
