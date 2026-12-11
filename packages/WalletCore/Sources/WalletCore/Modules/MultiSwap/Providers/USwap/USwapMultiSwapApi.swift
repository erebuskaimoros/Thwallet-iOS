import Alamofire
import Foundation
import HsToolKit
import ObjectMapper

public final class USwapMultiSwapApi {
    // Strictly parses a POSIX decimal string (no trailing junk, no locale commas, no NaN/Inf)
    // directly into 128-bit base-10 `Decimal` without passing through binary `Double`.
    static func parseDecimal(_ raw: String) -> Decimal? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        let bytes = Array(trimmed.utf8)
        var index = 0

        func isDigit(_ byte: UInt8) -> Bool {
            byte >= 0x30 && byte <= 0x39
        }

        if bytes[index] == 0x2B || bytes[index] == 0x2D { // '+' or '-'
            index += 1
        }

        let intStart = index
        while index < bytes.count, isDigit(bytes[index]) {
            index += 1
        }
        let hasIntDigits = index > intStart

        var hasFracDigits = false
        if index < bytes.count, bytes[index] == 0x2E { // '.'
            index += 1
            let fracStart = index
            while index < bytes.count, isDigit(bytes[index]) {
                index += 1
            }
            hasFracDigits = index > fracStart
            guard hasFracDigits else {
                return nil
            }
        }

        guard hasIntDigits || hasFracDigits else {
            return nil
        }

        if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 { // 'e' or 'E'
            index += 1
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D {
                index += 1
            }
            let expStart = index
            while index < bytes.count, isDigit(bytes[index]) {
                index += 1
            }
            guard index > expStart else {
                return nil
            }
        }

        guard index == bytes.count,
              let decimal = Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX")),
              !decimal.isNaN,
              decimal.isFinite
        else {
            return nil
        }

        return decimal
    }

    // Amounts arrive as decimal strings on the amount fields but as bare JSON numbers on
    // providerErrors.minimumAmount/maximumAmount, so both representations are accepted.
    static let decimalTransform = TransformOf<Decimal, Any>(
        fromJSON: { value in
            switch value {
            case let value as String:
                return USwapMultiSwapApi.parseDecimal(value)
            case let value as NSNumber:
                // JSON booleans bridge to CFBoolean (which is an NSNumber); never coerce true/false to 1/0.
                guard CFGetTypeID(value) != CFBooleanGetTypeID() else {
                    return nil
                }
                return USwapMultiSwapApi.parseDecimal(value.stringValue)
            default:
                return nil
            }
        },
        toJSON: { value in
            value?.description
        }
    )

    // Server timestamps (`expiresAt`) are millisecond epochs.
    static let millisecondsDateTransform = TransformOf<Date, Any>(
        fromJSON: { value in
            let milliseconds: Double? = switch value {
            case let value as NSNumber: value.doubleValue
            case let value as String: Double(value)
            default: nil
            }
            return milliseconds.map { Date(timeIntervalSince1970: $0 / 1000) }
        },
        toJSON: { value in
            value.map { $0.timeIntervalSince1970 * 1000 }
        }
    )

    // `execution.expiry` on `thorchain_deposit` is an epoch-SECONDS string (distinct from route `expiresAt` in ms).
    static let secondsDateTransform = TransformOf<Date, Any>(
        fromJSON: { value in
            let seconds: Double? = switch value {
            case let value as NSNumber: value.doubleValue
            case let value as String: Double(value)
            default: nil
            }
            return seconds.map { Date(timeIntervalSince1970: $0) }
        },
        toJSON: { value in
            value.map { $0.timeIntervalSince1970 }
        }
    )

    static let addressBlacklistedErrorCode = "addressBlacklisted"
    private static let providersCacheTTL: TimeInterval = 60

    private let baseURL: URL
    let headers: HTTPHeaders?
    let networkManager: NetworkManager
    private let providersLock = NSLock()
    private var cachedProviders: (descriptors: [ProviderDescriptor], fetchedAt: Date)?
    private var inFlightProvidersTask: (id: UUID, task: Task<[ProviderDescriptor], Error>)?

    public init(baseURL: URL, apiKey: String?, networkManager: NetworkManager) {
        self.baseURL = baseURL
        self.networkManager = networkManager
        var defaultHeaders: [HTTPHeader] = [
            HTTPHeader(name: "User-Agent", value: AppConfig.userAgent),
        ]
        if let apiKey, !apiKey.isEmpty {
            defaultHeaders.append(HTTPHeader(name: "X-API-Key", value: apiKey))
        }
        headers = HTTPHeaders(defaultHeaders)
    }

    public func tokens(providerId: String) async throws -> [Token] {
        let response: TokensResponse = try await fetchObject(
            path: "tokens",
            method: .get,
            parameters: ["provider": providerId],
            encoding: URLEncoding.default,
            maxRetries: 3
        )

        return response.tokens.map(\.token)
    }

    // GET /v3/providers answers with a top-level array, one entry per provider.
    // Coalesces concurrent requests and caches briefly in memory so MultiSwapProviderManager,
    // SwapProviderInfoManager, and ConfidentialProviderRegistry share one HTTP call on startup.
    public func providers(forceRefresh: Bool = false) async throws -> [ProviderDescriptor] {
        enum Lookup {
            case hit([ProviderDescriptor])
            case awaitTask(Task<[ProviderDescriptor], Error>)
        }

        let lookup: Lookup = providersLock.withLock {
            if !forceRefresh,
               let cached = cachedProviders,
               Date().timeIntervalSince(cached.fetchedAt) < Self.providersCacheTTL
            {
                return .hit(cached.descriptors)
            }

            if let inFlight = inFlightProvidersTask {
                return .awaitTask(inFlight.task)
            }

            let fetchId = UUID()
            let fetchTask = Task<[ProviderDescriptor], Error> { [weak self] in
                guard let self else {
                    throw CancellationError()
                }
                do {
                    let json = try await self.fetchJSON(
                        path: "providers",
                        method: .get,
                        parameters: [:],
                        encoding: URLEncoding.default,
                        sessionId: nil,
                        maxRetries: 3
                    )
                    let descriptors = try Self.parseProviderDescriptors(json: json)
                    self.providersLock.withLock {
                        self.cachedProviders = (descriptors, Date())
                        if self.inFlightProvidersTask?.id == fetchId {
                            self.inFlightProvidersTask = nil
                        }
                    }
                    return descriptors
                } catch {
                    self.providersLock.withLock {
                        if self.inFlightProvidersTask?.id == fetchId {
                            self.inFlightProvidersTask = nil
                        }
                    }
                    throw error
                }
            }
            inFlightProvidersTask = (fetchId, fetchTask)
            return .awaitTask(fetchTask)
        }

        switch lookup {
        case let .hit(descriptors):
            return descriptors
        case let .awaitTask(task):
            return try await task.value
        }
    }

    public func rate(_ request: RateRequest) async throws -> RateResult {
        do {
            let response: RateResponse = try await fetchObject(
                path: "rate",
                method: .post,
                parameters: request.parameters,
                encoding: JSONEncoding.default,
                sessionId: request.sessionId,
                maxRetries: 2
            )

            return RateResult(
                quotes: response.routes.map(\.quote),
                providerErrors: response.providerErrors.map(\.providerError)
            )
        } catch {
            // TC Aggregator v3 returns HTTP 404 { "providerErrors": [...] } when zero routes match.
            if Self.httpStatusCode(from: error) == 404 {
                let providerErrors = Self.rateProviderErrors(json: Self.responseJson(from: error))
                if !providerErrors.isEmpty {
                    return RateResult(quotes: [], providerErrors: providerErrors)
                }
            }
            throw error
        }
    }

    // No side effects: builds the route and returns it with a `previewToken` (no `uuid`). For transfer
    // providers the response carries no `execution` yet, only an optional `stubDepositAddress`.
    public func preview(_ request: SwapRequest) async throws -> SwapResponse {
        let response: SwapResponseMapping = try await fetchObject(
            path: "preview",
            method: .post,
            parameters: request.parameters,
            encoding: JSONEncoding.default,
            sessionId: request.sessionId,
            maxRetries: 2
        )

        return response.response
    }

    // The only call with side effects: creates the order for a previewed route.
    // `previewToken` is the idempotency key: retry on 409 `in_progress` and 502 with the SAME token
    // per TC Aggregator v3 (#5 §1 & §3C). Non-retryable refusals are rethrown as HttpResponseError
    // (`commitError(networkError:)` turns them into `CommitError`).
    public func commit(_ request: CommitRequest) async throws -> CommitResponse {
        let maxAttempts = 4

        for attempt in 0 ..< maxAttempts {
            try Task.checkCancellation()

            do {
                let response: CommitResponseMapping = try await fetchObject(
                    path: "commit",
                    method: .post,
                    parameters: request.parameters,
                    encoding: JSONEncoding.default,
                    sessionId: request.sessionId,
                    maxRetries: 0
                )

                let commit = response.response

                guard commit.status == "ok", let uuid = commit.uuid, !uuid.isEmpty else {
                    throw CommitError(httpStatus: nil, status: commit.status, reason: nil, providerError: nil)
                }

                return commit
            } catch {
                if error is CancellationError || error.isExplicitlyCancelled {
                    throw error
                }

                let retryable = Self.isRetryableCommitError(error)
                if retryable, attempt + 1 < maxAttempts {
                    let retryAfter = (error as? HttpResponseError)?.retryAfterSeconds
                    let statusCode = Self.httpStatusCode(from: error)
                    let delay: TimeInterval = if statusCode == 429 {
                        Self.retryDelay(statusCode: 429, retryAfter: retryAfter, attempt: attempt) ?? Self.backoffDelay(attempt: attempt)
                    } else {
                        Self.backoffDelay(attempt: attempt)
                    }
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }

                throw error
            }
        }

        throw CommitError(httpStatus: nil, status: nil, reason: nil, providerError: nil)
    }

    // Reports the inbound tx hash of a committed swap. Re-sending the same hash is a no-op;
    // retries on 503 (concurrent write) per TC Aggregator v3 (#5 §3E).
    public func signed(_ request: SignedRequest) async throws -> SignedResponse {
        let response: SignedResponseMapping = try await fetchObject(
            path: "signed",
            method: .post,
            parameters: request.parameters,
            encoding: JSONEncoding.default,
            sessionId: request.sessionId,
            maxRetries: 3
        )

        return response.response
    }

    func track(_ request: TrackRequest) async throws -> TrackResponse {
        let response: TrackResponseMapping = try await fetchObject(
            path: request.path,
            method: .post,
            parameters: request.parameters,
            encoding: JSONEncoding.default,
            sessionId: request.sessionId,
            maxRetries: 2
        )

        return response.response
    }

    func endpoint(_ path: String) -> String {
        baseURL.appendingPathComponent(path).absoluteString
    }

    func requestHeaders(sessionId: String?) -> HTTPHeaders? {
        var combined = headers ?? HTTPHeaders()
        if let sessionId, UUID(uuidString: sessionId) != nil {
            combined.update(name: "X-Session-Id", value: sessionId)
        }
        return combined.isEmpty ? nil : combined
    }

    func fetchObject<T: ImmutableMappable>(
        path: String,
        method: HTTPMethod,
        parameters: Parameters,
        encoding: ParameterEncoding,
        sessionId: String? = nil,
        maxRetries: Int = 0
    ) async throws -> T {
        let json = try await fetchJSON(
            path: path,
            method: method,
            parameters: parameters,
            encoding: encoding,
            sessionId: sessionId,
            maxRetries: maxRetries
        )

        return try T(JSONObject: json)
    }

    // Parses a `/v3/providers` JSON array tolerantly: rows missing `provider` or with a blank id
    // are dropped instead of failing the entire sync (Android `SwapProviderInfoManager` parity).
    static func parseProviderDescriptors(json: Any) throws -> [ProviderDescriptor] {
        guard let array = json as? [Any] else {
            throw MapError(key: "providers", currentValue: json, reason: "Expected array of providers")
        }

        return array.compactMap { item -> ProviderDescriptor? in
            guard let row = item as? [String: Any],
                  let response = try? ProviderDescriptorResponse(JSON: row)
            else {
                return nil
            }

            let trimmedId = response.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedId.isEmpty else {
                return nil
            }

            return response.descriptor
        }
    }

    func fetchArray<T: ImmutableMappable>(
        path: String,
        method: HTTPMethod,
        parameters: Parameters,
        encoding: ParameterEncoding,
        sessionId: String? = nil,
        maxRetries: Int = 0
    ) async throws -> [T] {
        let json = try await fetchJSON(
            path: path,
            method: method,
            parameters: parameters,
            encoding: encoding,
            sessionId: sessionId,
            maxRetries: maxRetries
        )

        return try Mapper<T>().mapArray(JSONObject: json)
    }

    private func fetchJSON(
        path: String,
        method: HTTPMethod,
        parameters: Parameters,
        encoding: ParameterEncoding,
        sessionId: String? = nil,
        maxRetries: Int
    ) async throws -> Any {
        let url = endpoint(path)
        let reqHeaders = requestHeaders(sessionId: sessionId)
        let attempts = max(1, maxRetries + 1)

        for attempt in 0 ..< attempts {
            try Task.checkCancellation()

            let dataResponse = await networkManager.session
                .request(url, method: method, parameters: parameters, encoding: encoding, headers: reqHeaders)
                .validate(statusCode: 200 ..< 400)
                .validate(contentType: ["application/json", "text/plain"])
                .serializingData(automaticallyCancelling: true)
                .response

            switch dataResponse.result {
            case let .success(data):
                return try JSONSerialization.jsonObject(with: data, options: .allowFragments)

            case let .failure(afError):
                if afError.isExplicitlyCancelled {
                    throw afError
                }

                if let httpResponse = dataResponse.response {
                    let statusCode = httpResponse.statusCode
                    let requestId = Self.headerValue(named: "X-Request-Id", in: httpResponse.allHeaderFields)
                    let retryAfter = Self.retryAfterSeconds(from: httpResponse.allHeaderFields)
                    let json = dataResponse.data.flatMap { try? JSONSerialization.jsonObject(with: $0, options: .allowFragments) }

                    let httpError = HttpResponseError(
                        statusCode: statusCode,
                        json: json,
                        rawData: dataResponse.data,
                        requestId: requestId,
                        retryAfterSeconds: retryAfter
                    )

                    if attempt + 1 < attempts, let delay = Self.retryDelay(statusCode: statusCode, retryAfter: retryAfter, attempt: attempt) {
                        print("[USwapMultiSwapApi] transient HTTP \(statusCode) path=\(path) requestId=\(requestId ?? "-") retrying in \(delay)s")
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        continue
                    }

                    if statusCode >= 400 {
                        print("[USwapMultiSwapApi] HTTP \(statusCode) path=\(path) requestId=\(requestId ?? "-")")
                    }

                    throw httpError
                }

                throw afError
            }
        }

        throw CancellationError()
    }
}

public extension USwapMultiSwapApi {
    // HTTP error carrying response headers (`X-Request-Id`, `Retry-After`) stripped by HsToolKit.
    // Deliberately does NOT conform to `UserFacingError` so raw server JSON never renders in UI.
    struct HttpResponseError: Error {
        public let statusCode: Int
        public let json: Any?
        public let rawData: Data?
        public let requestId: String?
        public let retryAfterSeconds: TimeInterval?

        public init(
            statusCode: Int,
            json: Any?,
            rawData: Data? = nil,
            requestId: String? = nil,
            retryAfterSeconds: TimeInterval? = nil
        ) {
            self.statusCode = statusCode
            self.json = json
            self.rawData = rawData
            self.requestId = requestId
            self.retryAfterSeconds = retryAfterSeconds
        }
    }

    static func headerValue(named target: String, in headers: [AnyHashable: Any]) -> String? {
        for (key, value) in headers {
            if let keyString = key as? String, keyString.caseInsensitiveCompare(target) == .orderedSame {
                if let str = value as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }
            }
        }
        return nil
    }

    static func retryAfterSeconds(from headers: [AnyHashable: Any], now: Date = Date()) -> TimeInterval? {
        guard let raw = headerValue(named: "Retry-After", in: headers) else {
            return nil
        }

        if let seconds = TimeInterval(raw), seconds >= 0 {
            return min(max(seconds, 0), 30)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        if let date = formatter.date(from: raw) {
            return min(max(date.timeIntervalSince(now), 0), 30)
        }

        return nil
    }

    static func backoffDelay(attempt: Int) -> TimeInterval {
        // Exponential backoff per TC Aggregator v3 (#5 §1): 1s, 2s, 4s...
        min(pow(2.0, Double(max(0, attempt))), 8.0)
    }

    static func retryDelay(statusCode: Int, retryAfter: TimeInterval?, attempt: Int) -> TimeInterval? {
        switch statusCode {
        case 429:
            return min(max(retryAfter ?? backoffDelay(attempt: attempt), 0.5), 30)
        case 502, 503, 504:
            return backoffDelay(attempt: attempt)
        default:
            return nil
        }
    }

    static func isRetryableCommitError(_ error: Error) -> Bool {
        guard let statusCode = httpStatusCode(from: error) else {
            return false
        }
        if statusCode == 429 || statusCode == 502 || statusCode == 503 || statusCode == 504 {
            return true
        }
        if statusCode == 409,
           let json = responseJson(from: error) as? [String: Any],
           let status = json["status"] as? String,
           status == "in_progress"
        {
            return true
        }
        return false
    }

    static func httpStatusCode(from error: Error) -> Int? {
        if let httpError = error as? HttpResponseError {
            return httpError.statusCode
        }
        if let responseError = error as? NetworkManager.ResponseError {
            return responseError.statusCode
        }
        if let commitError = error as? CommitError {
            return commitError.httpStatus
        }
        return nil
    }

    static func responseJson(from error: Error) -> Any? {
        if let httpError = error as? HttpResponseError {
            return httpError.json
        }
        if let responseError = error as? NetworkManager.ResponseError {
            return responseError.json
        }
        return nil
    }

    static func isAddressBlacklisted(_ error: Error) -> Bool {
        if let commitError = error as? CommitError {
            if commitError.providerError?.errorCode == addressBlacklistedErrorCode {
                return true
            }
            if commitError.httpStatus == 403,
               commitError.reason?.lowercased().contains("blacklist") == true
            {
                return true
            }
        }
        if let providerError = providerError(networkError: error),
           providerError.errorCode == addressBlacklistedErrorCode
        {
            return true
        }
        if httpStatusCode(from: error) == 403,
           let json = responseJson(from: error) as? [String: Any],
           (json["errorCode"] as? String) == addressBlacklistedErrorCode
        {
            return true
        }
        return false
    }

    struct AddressRulesError: Error, Equatable {
        public let message: String?
        public let field: String?
        public let addressRules: AddressRules

        public init(message: String?, field: String?, addressRules: AddressRules) {
            self.message = message
            self.field = field
            self.addressRules = addressRules
        }
    }

    static func addressRulesError(networkError: Error) -> AddressRulesError? {
        guard httpStatusCode(from: networkError) == 400,
              let json = responseJson(from: networkError) as? [String: Any],
              let rulesJson = json["addressRules"] as? [String: Any],
              let rulesMapping = try? AddressRulesMapping(JSON: rulesJson)
        else {
            return nil
        }

        return AddressRulesError(
            message: json["message"] as? String,
            field: json["field"] as? String,
            addressRules: rulesMapping.rules
        )
    }

    struct RouteFee: Equatable {
        public let type: String
        public let protocolName: String
        public let chain: String
        public let asset: String
        public let amount: Decimal

        public init(type: String, protocolName: String, chain: String, asset: String, amount: Decimal) {
            self.type = type
            self.protocolName = protocolName
            self.chain = chain
            self.asset = asset
            self.amount = amount
        }
    }

    struct Accuracy: Equatable {
        public let matched: Int
        public let total: Int
        public let avgDeviation: Decimal?

        public init(matched: Int, total: Int, avgDeviation: Decimal?) {
            self.matched = matched
            self.total = total
            self.avgDeviation = avgDeviation
        }
    }

    struct RateLock: Equatable {
        public let id: String
        public let floating: Bool

        public init(id: String, floating: Bool) {
            self.id = id
            self.floating = floating
        }
    }

    struct AddressRules: Equatable {
        public struct UnifiedRule: Equatable {
            public let receivers: [String]
            public let requiresOneOf: [String]

            public init(receivers: [String], requiresOneOf: [String]) {
                self.receivers = receivers
                self.requiresOneOf = requiresOneOf
            }
        }

        public struct FieldRule: Equatable {
            public let unified: UnifiedRule?
            public let transparent: Bool?
            public let tex: Bool?
            public let sameAsRefund: Bool?

            public var prefersUnified: Bool {
                unified != nil
            }

            public var allowsTransparent: Bool {
                transparent == true || unified == nil
            }

            public init(unified: UnifiedRule? = nil, transparent: Bool? = nil, tex: Bool? = nil, sameAsRefund: Bool? = nil) {
                self.unified = unified
                self.transparent = transparent
                self.tex = tex
                self.sameAsRefund = sameAsRefund
            }
        }

        public let destination: FieldRule?
        public let refund: FieldRule?
        public let source: FieldRule?

        public init(destination: FieldRule? = nil, refund: FieldRule? = nil, source: FieldRule? = nil) {
            self.destination = destination
            self.refund = refund
            self.source = source
        }
    }

    struct RouteMeta: Equatable {
        public struct ThorChainMeta: Equatable {
            public struct MemolessMeta: Equatable {
                public let requestedAmount: Decimal?
                public let quotedAmount: Decimal?
                public let maxReduction: Decimal?
                public let reference: String?
                public let registrationHash: String?

                public init(
                    requestedAmount: Decimal? = nil,
                    quotedAmount: Decimal? = nil,
                    maxReduction: Decimal? = nil,
                    reference: String? = nil,
                    registrationHash: String? = nil
                ) {
                    self.requestedAmount = requestedAmount
                    self.quotedAmount = quotedAmount
                    self.maxReduction = maxReduction
                    self.reference = reference
                    self.registrationHash = registrationHash
                }
            }

            public let slippageBps: Int?
            public let totalBps: Int?
            public let memoless: MemolessMeta?

            public init(slippageBps: Int?, totalBps: Int?, memoless: MemolessMeta? = nil) {
                self.slippageBps = slippageBps
                self.totalBps = totalBps
                self.memoless = memoless
            }
        }

        public struct NearMeta: Equatable {
            public let exactOutput: Bool
            public let minSellAmount: Decimal?

            public init(exactOutput: Bool, minSellAmount: Decimal?) {
                self.exactOutput = exactOutput
                self.minSellAmount = minSellAmount
            }
        }

        public struct HoudiniMeta: Equatable {
            public let swapName: String?
            public let min: Decimal?
            public let max: Decimal?
            public let requiresRefundAddress: Bool?

            public init(swapName: String?, min: Decimal?, max: Decimal?, requiresRefundAddress: Bool?) {
                self.swapName = swapName
                self.min = min
                self.max = max
                self.requiresRefundAddress = requiresRefundAddress
            }
        }

        public struct PancakeSwapMeta: Equatable {
            public let venues: [String]

            public init(venues: [String]) {
                self.venues = venues
            }
        }

        public let thorchain: ThorChainMeta?
        public let near: NearMeta?
        public let houdini: HoudiniMeta?
        public let pancakeswap: PancakeSwapMeta?

        public init(
            thorchain: ThorChainMeta? = nil,
            near: NearMeta? = nil,
            houdini: HoudiniMeta? = nil,
            pancakeswap: PancakeSwapMeta? = nil
        ) {
            self.thorchain = thorchain
            self.near = near
            self.houdini = houdini
            self.pancakeswap = pancakeswap
        }
    }

    struct Token {
        public let chain: String
        public let chainId: String
        public let address: String?
        public let identifier: String
        public let ticker: String?

        public init(chain: String, chainId: String, address: String?, identifier: String, ticker: String? = nil) {
            self.chain = chain
            self.chainId = chainId
            self.address = address
            self.identifier = identifier
            self.ticker = ticker
        }
    }

    // /v3/rate and /v3/preview take exactly one of sellAmount / buyAmount — neither or both is a 400.
    enum AmountSpec: Equatable {
        case sell(Decimal)
        case buy(Decimal)

        public var value: Decimal {
            switch self {
            case let .sell(value), let .buy(value): return value
            }
        }

        public var isExactOutput: Bool {
            if case .buy = self { return true }
            return false
        }

        fileprivate var parameters: Parameters {
            switch self {
            case let .sell(value): return ["sellAmount": value.description]
            case let .buy(value): return ["buyAmount": value.description]
            }
        }
    }

    // TC Aggregator v3 `privacy` filter: subset of ["none", "basic"].
    // Legacy string values ("exclude" | "only" | "include") and empty arrays return 400.
    enum Privacy: String, Equatable, Hashable {
        case none
        case basic
    }

    struct RateRequest {
        public let sellAsset: String
        public let buyAsset: String
        public let amount: AmountSpec
        public let slippage: Decimal
        public let chainId: String?
        public let providerIds: [String]
        public let privacy: [Privacy]?
        public let guaranteedOnly: Bool?
        public let streamingInterval: Int?
        public let streamingQuantity: Int?
        public let sessionId: String?

        public init(
            sellAsset: String,
            buyAsset: String,
            amount: AmountSpec,
            slippage: Decimal,
            chainId: String?,
            providerIds: [String],
            privacy: [Privacy]? = nil,
            guaranteedOnly: Bool? = nil,
            streamingInterval: Int? = nil,
            streamingQuantity: Int? = nil,
            sessionId: String? = nil
        ) {
            self.sellAsset = sellAsset
            self.buyAsset = buyAsset
            self.amount = amount
            self.slippage = slippage
            self.chainId = chainId
            self.providerIds = providerIds
            self.privacy = privacy
            self.guaranteedOnly = guaranteedOnly
            self.streamingInterval = streamingInterval
            self.streamingQuantity = streamingQuantity
            self.sessionId = sessionId
        }

        public init(
            sellAsset: String,
            buyAsset: String,
            sellAmount: Decimal,
            slippage: Decimal,
            chainId: String?,
            providerIds: [String],
            privacy: [Privacy]? = nil,
            guaranteedOnly: Bool? = nil,
            streamingInterval: Int? = nil,
            streamingQuantity: Int? = nil,
            sessionId: String? = nil
        ) {
            self.init(
                sellAsset: sellAsset,
                buyAsset: buyAsset,
                amount: .sell(sellAmount),
                slippage: slippage,
                chainId: chainId,
                providerIds: providerIds,
                privacy: privacy,
                guaranteedOnly: guaranteedOnly,
                streamingInterval: streamingInterval,
                streamingQuantity: streamingQuantity,
                sessionId: sessionId
            )
        }

        internal var parameters: Parameters {
            var parameters: Parameters = [
                "sellAsset": sellAsset,
                "buyAsset": buyAsset,
                "slippage": slippage,
            ]

            parameters.merge(amount.parameters) { _, new in new }

            // An explicit provider list overrides the privacy filter server-side, so only one of
            // the two is ever sent. When sent, `privacy` MUST be a non-empty array of ["none", "basic"].
            if providerIds.isEmpty {
                if let privacy, !privacy.isEmpty {
                    parameters["privacy"] = privacy.map(\.rawValue)
                }
            } else {
                parameters["providers"] = providerIds
            }

            if let chainId {
                parameters["chainId"] = chainId
            }
            if let guaranteedOnly {
                parameters["guaranteedOnly"] = guaranteedOnly
            }
            if let streamingInterval {
                parameters["streamingInterval"] = streamingInterval
            }
            if let streamingQuantity {
                parameters["streamingQuantity"] = streamingQuantity
            }
            return parameters
        }
    }

    struct RateQuote {
        public let expectedBuyAmount: Decimal
        public let minBuyAmount: Decimal?
        public let buyAsset: String?
        public let estimatedTime: TimeInterval?
        public let approvalSpender: String?
        public let providerId: String
        // In exact-output mode `sellAmount` is the deposit ceiling (with slippage buffer), while
        // `expectedSellAmount` is the expected input used to rank exact-output routes ascending.
        public let sellAmount: Decimal?
        public let expectedSellAmount: Decimal?
        public let minSellAmount: Decimal?
        public let exactOutput: Bool
        public let expiresAt: Date?
        public let fees: [RouteFee]
        public let addressRules: AddressRules?
        public let amlPolicy: String?
        public let accuracy: Accuracy?
        public let rate: RateLock?
        public let meta: RouteMeta?

        public init(
            expectedBuyAmount: Decimal,
            minBuyAmount: Decimal?,
            buyAsset: String?,
            estimatedTime: TimeInterval?,
            approvalSpender: String?,
            providerId: String = "",
            sellAmount: Decimal? = nil,
            minSellAmount: Decimal? = nil,
            exactOutput: Bool = false,
            expectedSellAmount: Decimal? = nil,
            expiresAt: Date? = nil,
            fees: [RouteFee] = [],
            addressRules: AddressRules? = nil,
            amlPolicy: String? = nil,
            accuracy: Accuracy? = nil,
            rate: RateLock? = nil,
            meta: RouteMeta? = nil
        ) {
            self.expectedBuyAmount = expectedBuyAmount
            self.minBuyAmount = minBuyAmount
            self.buyAsset = buyAsset
            self.estimatedTime = estimatedTime
            self.approvalSpender = approvalSpender
            self.providerId = providerId
            self.sellAmount = sellAmount
            self.expectedSellAmount = expectedSellAmount
            self.minSellAmount = minSellAmount
            self.exactOutput = exactOutput
            self.expiresAt = expiresAt
            self.fees = fees
            self.addressRules = addressRules
            self.amlPolicy = amlPolicy
            self.accuracy = accuracy
            self.rate = rate
            self.meta = meta
        }

        /// What ranks exact-output routes against each other: `sellAmount` is the most a
        /// venue may take, and a buffered ceiling would lose to a fixed price that costs more.
        /// The ceiling stands in only for a route that states no usable expectation.
        public var exactOutputCost: Decimal? {
            if let expectedSellAmount, expectedSellAmount > 0 {
                return expectedSellAmount
            }
            return sellAmount
        }
    }

    struct ProviderError {
        // Tracking / diagnostics only — never shown in the UI.
        public let providerId: String
        public let message: String?
        public let errorCode: String?
        public let minimumAmount: Decimal?
        public let maximumAmount: Decimal?

        public init(providerId: String, message: String?, errorCode: String?, minimumAmount: Decimal?, maximumAmount: Decimal?) {
            self.providerId = providerId
            self.message = message
            self.errorCode = errorCode
            self.minimumAmount = minimumAmount
            self.maximumAmount = maximumAmount
        }
    }

    struct RateResult {
        public let quotes: [RateQuote]
        public let providerErrors: [ProviderError]

        public init(quotes: [RateQuote], providerErrors: [ProviderError]) {
            self.quotes = quotes
            self.providerErrors = providerErrors
        }
    }

    // A failed /v3/rate answers 200 with `{ routes, providerErrors }`; a failed /v3/preview (and a
    // `provider_error` /v3/commit) answers a non-2xx with the provider error *itself* as the body —
    // `{ error, provider, errorCode?, minimumAmount?, maximumAmount? }`, the same field set. Parsing it here keeps
    // both surfaces on one wire mapping, and hands the caller only structured fields, never the body.
    //
    // Explicitly internal despite the public extension: the only caller is PrivateSendService, in this
    // module — the same reason `track(_:)` is left internal in the class body above.
    internal static func providerError(networkError: Error) -> ProviderError? {
        guard let json = responseJson(from: networkError) as? [String: Any],
              // Mapper.map(JSON:) is not throwing for any BaseMappable flavour — it reports failure as
              // nil — so there is nothing here to `try`.
              let response = Mapper<ProviderErrorResponse>().map(JSON: json)
        else {
            return nil
        }

        // A body with none of the provider-error markers is some other failure wearing the same
        // envelope (an auth rejection, a proxy page). Reporting nil lets the caller fall back on the
        // status code instead of inventing a route-level reason from it.
        guard response.errorCode != nil || response.minimumAmount != nil || response.maximumAmount != nil else {
            return nil
        }

        return response.providerError
    }

    // A refused /v3/rate answers 404 (or non-2xx) carrying the same { routes?, providerErrors } envelope
    internal static func rateProviderErrors(json: Any?) -> [ProviderError] {
        guard let json = json as? [String: Any], let response = Mapper<RateResponse>().map(JSON: json) else {
            return []
        }

        return response.providerErrors.map(\.providerError)
    }

    // The outcome of a failed /v3/commit. `status` is the server's discriminator
    // (in_progress | refresh_required | rate_changed | provider_error) when the body carried one; nil
    // for a transport failure, a 2xx that was not `ok`, or an unrecognisable body.
    struct CommitError: Error {
        public let httpStatus: Int?
        public let status: String?
        public let reason: String?
        public let providerError: ProviderError?

        public init(httpStatus: Int?, status: String?, reason: String?, providerError: ProviderError?) {
            self.httpStatus = httpStatus
            self.status = status
            self.reason = reason
            self.providerError = providerError
        }
    }

    // Turns whatever `commit(_:)` threw into a `CommitError`: parses the non-2xx body
    // (`{ status, reason | error | message, provider?, errorCode?, ... }`) and falls back to the HTTP
    // status alone when the body is unusable. A `CommitError` passes through unchanged.
    internal static func commitError(networkError: Error) -> CommitError {
        if let commitError = networkError as? CommitError {
            return commitError
        }

        guard let statusCode = httpStatusCode(from: networkError) else {
            return CommitError(httpStatus: nil, status: nil, reason: nil, providerError: nil)
        }

        let json = responseJson(from: networkError) as? [String: Any]
        let status = json?["status"] as? String
        let reason = (json?["reason"] as? String) ?? (json?["error"] as? String) ?? (json?["message"] as? String)

        // `provider_error` carries the provider refusal as the body even without the marker fields
        // `providerError(networkError:)` insists on, so it is mapped unconditionally there.
        let providerError: ProviderError? = if status == "provider_error" {
            json.flatMap { Mapper<ProviderErrorResponse>().map(JSON: $0) }?.providerError
        } else {
            providerError(networkError: networkError)
        }

        return CommitError(
            httpStatus: statusCode,
            status: status,
            reason: reason,
            providerError: providerError
        )
    }

    // The user's fee setting for the sell chain, sent with the preview so the returned transaction is
    // already priced as it will be signed. Must match the sell asset's chain (otherwise a 400).
    enum NetworkFee: Equatable {
        case legacy(gasPrice: String) // wei, decimal or 0x-hex string
        case eip1559(maxFeePerGas: String, maxPriorityFeePerGas: String) // wei, decimal or 0x-hex strings
        case utxo(feeRate: Int) // sat/vB (BTC/LTC/BCH/DOGE/DASH/ZEC)
        case solana(computeUnitPrice: Int) // micro-lamports/CU

        var parameters: Parameters {
            switch self {
            case let .legacy(gasPrice):
                return ["kind": "legacy", "gasPrice": gasPrice]
            case let .eip1559(maxFeePerGas, maxPriorityFeePerGas):
                return ["kind": "eip1559", "maxFeePerGas": maxFeePerGas, "maxPriorityFeePerGas": maxPriorityFeePerGas]
            case let .utxo(feeRate):
                return ["kind": "utxo", "feeRate": feeRate]
            case let .solana(computeUnitPrice):
                return ["kind": "solana", "computeUnitPrice": computeUnitPrice]
            }
        }
    }

    struct CommitRequest {
        public let previewToken: String
        public let inboundTxHash: String?
        public let sessionId: String?

        public init(previewToken: String, inboundTxHash: String? = nil, sessionId: String? = nil) {
            self.previewToken = previewToken
            self.inboundTxHash = inboundTxHash
            self.sessionId = sessionId
        }

        internal var parameters: Parameters {
            var params: Parameters = ["previewToken": previewToken]
            if let inboundTxHash, !inboundTxHash.isEmpty {
                params["inboundTxHash"] = inboundTxHash
            }
            return params
        }
    }

    struct CommitResponse {
        public let status: String
        public let uuid: String?
        // Transfer providers: the committed order is a fresh quote, so these may differ from the preview
        public let sellAmount: Decimal?
        public let expectedSellAmount: Decimal?
        public let expectedBuyAmount: Decimal?
        public let minBuyAmount: Decimal?
        public let expiresAt: Date?
        public let replayed: Bool
        // Only for transfer providers (the deposit address exists once the order does); absent when the
        // preview already carried the transaction
        public let execution: Execution?
        public let meta: [String: Any]?
        public let memolessMeta: RouteMeta.ThorChainMeta.MemolessMeta?

        public init(
            status: String,
            uuid: String?,
            sellAmount: Decimal?,
            expectedBuyAmount: Decimal?,
            minBuyAmount: Decimal?,
            expiresAt: Date?,
            replayed: Bool,
            execution: Execution?,
            expectedSellAmount: Decimal? = nil,
            meta: [String: Any]? = nil,
            memolessMeta: RouteMeta.ThorChainMeta.MemolessMeta? = nil
        ) {
            self.status = status
            self.uuid = uuid
            self.sellAmount = sellAmount
            self.expectedSellAmount = expectedSellAmount
            self.expectedBuyAmount = expectedBuyAmount
            self.minBuyAmount = minBuyAmount
            self.expiresAt = expiresAt
            self.replayed = replayed
            self.execution = execution
            self.meta = meta
            self.memolessMeta = memolessMeta
        }
    }

    struct SignedRequest {
        public let uuid: String
        public let inboundTxHash: String
        public let sessionId: String?

        public init(uuid: String, inboundTxHash: String, sessionId: String? = nil) {
            self.uuid = uuid
            self.inboundTxHash = inboundTxHash
            self.sessionId = sessionId
        }

        internal var parameters: Parameters {
            ["uuid": uuid, "inboundTxHash": inboundTxHash]
        }
    }

    struct SignedResponse {
        public let uuid: String
        public let status: String
        public let hash: String?

        public init(uuid: String, status: String, hash: String?) {
            self.uuid = uuid
            self.status = status
            self.hash = hash
        }
    }

    struct ProviderDescriptor {
        public let id: String
        public let executionType: String
        // "none" | "basic" (or legacy "split")
        public let privacy: String
        public let confidential: Bool
        public let quotes: Bool
        public let exactOutput: Bool
        public let splitSwaps: Bool
        public let suspended: Bool
        public let suspensions: [SwapSuspension]
        public let amlPolicy: String?
        public let supportedChainIds: [String]
        public let accuracy: Accuracy?
        let contacts: SwapProviderInfoManager.Contacts?

        public init(
            id: String,
            executionType: String,
            privacy: String,
            confidential: Bool,
            suspended: Bool,
            amlPolicy: String?,
            supportedChainIds: [String],
            quotes: Bool = true,
            exactOutput: Bool = false,
            splitSwaps: Bool = false,
            suspensions: [SwapSuspension] = [],
            accuracy: Accuracy? = nil
        ) {
            self.init(
                id: id,
                executionType: executionType,
                privacy: privacy,
                confidential: confidential,
                suspended: suspended,
                amlPolicy: amlPolicy,
                supportedChainIds: supportedChainIds,
                quotes: quotes,
                exactOutput: exactOutput,
                splitSwaps: splitSwaps,
                suspensions: suspensions,
                accuracy: accuracy,
                contacts: nil
            )
        }

        internal init(
            id: String,
            executionType: String,
            privacy: String,
            confidential: Bool,
            suspended: Bool,
            amlPolicy: String?,
            supportedChainIds: [String],
            quotes: Bool = true,
            exactOutput: Bool = false,
            splitSwaps: Bool = false,
            suspensions: [SwapSuspension] = [],
            accuracy: Accuracy? = nil,
            contacts: SwapProviderInfoManager.Contacts?
        ) {
            self.id = id
            self.executionType = executionType
            self.privacy = privacy
            self.confidential = confidential
            self.quotes = quotes
            self.exactOutput = exactOutput
            self.splitSwaps = splitSwaps
            self.suspended = suspended
            self.suspensions = suspensions
            self.amlPolicy = amlPolicy
            self.supportedChainIds = supportedChainIds
            self.accuracy = accuracy
            self.contacts = contacts
        }
    }

    struct SwapRequest {
        public let sellAsset: String
        public let buyAsset: String
        public let amount: AmountSpec
        public let slippage: Decimal
        public let chainId: String?
        public let providerId: String
        public let destinationAddress: String
        public let sourceAddress: String?
        public let refundAddress: String?
        public let networkFee: NetworkFee?
        public let destinationMemo: String?
        public let generateQR: Bool?
        public let guaranteedOnly: Bool?
        public let streamingInterval: Int?
        public let streamingQuantity: Int?
        public let sessionId: String?

        public init(
            sellAsset: String,
            buyAsset: String,
            amount: AmountSpec,
            slippage: Decimal,
            chainId: String?,
            providerId: String,
            destinationAddress: String,
            sourceAddress: String?,
            refundAddress: String?,
            networkFee: NetworkFee? = nil,
            destinationMemo: String? = nil,
            generateQR: Bool? = nil,
            guaranteedOnly: Bool? = nil,
            streamingInterval: Int? = nil,
            streamingQuantity: Int? = nil,
            sessionId: String? = nil
        ) {
            self.sellAsset = sellAsset
            self.buyAsset = buyAsset
            self.amount = amount
            self.slippage = slippage
            self.chainId = chainId
            self.providerId = providerId
            self.destinationAddress = destinationAddress
            self.sourceAddress = sourceAddress
            self.refundAddress = refundAddress
            self.networkFee = networkFee
            self.destinationMemo = destinationMemo
            self.generateQR = generateQR
            self.guaranteedOnly = guaranteedOnly
            self.streamingInterval = streamingInterval
            self.streamingQuantity = streamingQuantity
            self.sessionId = sessionId
        }

        public init(
            sellAsset: String,
            buyAsset: String,
            sellAmount: Decimal,
            slippage: Decimal,
            chainId: String?,
            providerId: String,
            destinationAddress: String,
            sourceAddress: String?,
            refundAddress: String?,
            networkFee: NetworkFee? = nil,
            destinationMemo: String? = nil,
            generateQR: Bool? = nil,
            guaranteedOnly: Bool? = nil,
            streamingInterval: Int? = nil,
            streamingQuantity: Int? = nil,
            sessionId: String? = nil
        ) {
            self.init(
                sellAsset: sellAsset,
                buyAsset: buyAsset,
                amount: .sell(sellAmount),
                slippage: slippage,
                chainId: chainId,
                providerId: providerId,
                destinationAddress: destinationAddress,
                sourceAddress: sourceAddress,
                refundAddress: refundAddress,
                networkFee: networkFee,
                destinationMemo: destinationMemo,
                generateQR: generateQR,
                guaranteedOnly: guaranteedOnly,
                streamingInterval: streamingInterval,
                streamingQuantity: streamingQuantity,
                sessionId: sessionId
            )
        }

        internal var parameters: Parameters {
            var parameters: Parameters = [
                "sellAsset": sellAsset,
                "buyAsset": buyAsset,
                "slippage": slippage,
                "provider": providerId,
                "destinationAddress": destinationAddress,
            ]

            parameters.merge(amount.parameters) { _, new in new }

            if let chainId {
                parameters["chainId"] = chainId
            }
            if let sourceAddress {
                parameters["sourceAddress"] = sourceAddress
            }
            if let refundAddress {
                parameters["refundAddress"] = refundAddress
            }
            if let networkFee {
                parameters["networkFee"] = networkFee.parameters
            }
            if let destinationMemo, !destinationMemo.isEmpty {
                parameters["destinationMemo"] = destinationMemo
            }
            if let generateQR {
                parameters["generateQR"] = generateQR
            }
            if let guaranteedOnly {
                parameters["guaranteedOnly"] = guaranteedOnly
            }
            if let streamingInterval {
                parameters["streamingInterval"] = streamingInterval
            }
            if let streamingQuantity {
                parameters["streamingQuantity"] = streamingQuantity
            }
            return parameters
        }
    }

    struct TrackRequest {
        public let path: String
        public let parameters: [String: Any]
        public let sessionId: String?

        public init(path: String, parameters: [String: Any], sessionId: String? = nil) {
            self.path = path
            self.parameters = parameters
            self.sessionId = sessionId
        }

        // Strict TC Aggregator v3 /v3/track schema: ONLY `uuid` and optional `inboundTxHash`
        // (max 255 chars). Any extra key returns 400.
        public static func swap(
            uuid: String?,
            inboundTxHash: String?,
            sessionId: String? = nil
        ) -> Self {
            var parameters = [String: Any]()
            if let uuid, !uuid.isEmpty {
                parameters["uuid"] = uuid
            }
            if let inboundTxHash {
                let trimmed = inboundTxHash.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    parameters["inboundTxHash"] = String(trimmed.prefix(255))
                }
            }

            return .init(path: "track", parameters: parameters, sessionId: sessionId)
        }

        // The whole split by its `splitUuid`: the aggregate status plus every output's track body
        public static func split(
            splitUuid: String?,
            inboundTxHash: String?,
            sessionId: String? = nil
        ) -> Self {
            var parameters = [String: Any]()
            parameters.appendNotNil(key: "splitUuid", splitUuid)
            parameters.appendNotNil(key: "inboundTxHash", inboundTxHash)

            return .init(path: "split/track", parameters: parameters, sessionId: sessionId)
        }
    }

    struct SwapResponse {
        public let expectedBuyAmount: Decimal
        public let minBuyAmount: Decimal?
        public let buyAsset: String?
        public let estimatedTime: TimeInterval?
        public let execution: Execution?
        public let uuid: String?
        public let approvalSpender: String?
        public let sellAmount: Decimal?
        public let expectedSellAmount: Decimal?
        public let minSellAmount: Decimal?
        public let exactOutput: Bool
        // v3 preview: opaque token to pass to `commit`; nil on a v2-style (shim) result
        public let previewToken: String?
        // v3 preview of a transfer provider: a ready-to-receive account on the sell chain to estimate the
        // network fee against. Never a destination to send to.
        public let stubDepositAddress: String?
        public let expiresAt: Date?
        public let fees: [RouteFee]
        public let addressRules: AddressRules?
        public let amlPolicy: String?
        public let accuracy: Accuracy?
        public let rate: RateLock?
        public let meta: RouteMeta?

        public init(
            expectedBuyAmount: Decimal,
            minBuyAmount: Decimal?,
            buyAsset: String?,
            estimatedTime: TimeInterval?,
            execution: Execution?,
            uuid: String?,
            approvalSpender: String?,
            sellAmount: Decimal? = nil,
            minSellAmount: Decimal? = nil,
            exactOutput: Bool = false,
            previewToken: String? = nil,
            stubDepositAddress: String? = nil,
            expiresAt: Date? = nil,
            expectedSellAmount: Decimal? = nil,
            fees: [RouteFee] = [],
            addressRules: AddressRules? = nil,
            amlPolicy: String? = nil,
            accuracy: Accuracy? = nil,
            rate: RateLock? = nil,
            meta: RouteMeta? = nil
        ) {
            self.expectedBuyAmount = expectedBuyAmount
            self.minBuyAmount = minBuyAmount
            self.buyAsset = buyAsset
            self.estimatedTime = estimatedTime
            self.execution = execution
            self.uuid = uuid
            self.approvalSpender = approvalSpender
            self.sellAmount = sellAmount
            self.expectedSellAmount = expectedSellAmount
            self.minSellAmount = minSellAmount
            self.exactOutput = exactOutput
            self.previewToken = previewToken
            self.stubDepositAddress = stubDepositAddress
            self.expiresAt = expiresAt
            self.fees = fees
            self.addressRules = addressRules
            self.amlPolicy = amlPolicy
            self.accuracy = accuracy
            self.rate = rate
            self.meta = meta
        }

        // The previewed route completed by its commit: the order's `uuid`, and for transfer providers
        // the execution (deposit address) and the committed amounts, which may differ from the preview.
        public func merging(commit: CommitResponse) -> SwapResponse {
            let mergedMeta: RouteMeta?
            if let commitMemoless = commit.memolessMeta {
                let existingThor = meta?.thorchain
                let existingMemoless = existingThor?.memoless
                let combinedMemoless = RouteMeta.ThorChainMeta.MemolessMeta(
                    requestedAmount: commitMemoless.requestedAmount ?? existingMemoless?.requestedAmount,
                    quotedAmount: commitMemoless.quotedAmount ?? existingMemoless?.quotedAmount,
                    maxReduction: commitMemoless.maxReduction ?? existingMemoless?.maxReduction,
                    reference: commitMemoless.reference ?? existingMemoless?.reference,
                    registrationHash: commitMemoless.registrationHash ?? existingMemoless?.registrationHash
                )
                mergedMeta = RouteMeta(
                    thorchain: RouteMeta.ThorChainMeta(
                        slippageBps: existingThor?.slippageBps,
                        totalBps: existingThor?.totalBps,
                        memoless: combinedMemoless
                    ),
                    near: meta?.near,
                    houdini: meta?.houdini,
                    pancakeswap: meta?.pancakeswap
                )
            } else {
                mergedMeta = meta
            }

            return SwapResponse(
                expectedBuyAmount: commit.expectedBuyAmount ?? expectedBuyAmount,
                minBuyAmount: commit.minBuyAmount ?? minBuyAmount,
                buyAsset: buyAsset,
                estimatedTime: estimatedTime,
                execution: commit.execution ?? execution,
                uuid: commit.uuid,
                approvalSpender: approvalSpender,
                sellAmount: commit.sellAmount ?? sellAmount,
                minSellAmount: minSellAmount,
                exactOutput: exactOutput,
                // consumed by the commit; the stub must never be mistaken for the deposit address once
                // the execution carries the real one
                previewToken: nil,
                stubDepositAddress: nil,
                expiresAt: commit.expiresAt ?? expiresAt,
                expectedSellAmount: commit.expectedSellAmount ?? expectedSellAmount,
                fees: fees,
                addressRules: addressRules,
                amlPolicy: amlPolicy,
                accuracy: accuracy,
                rate: rate,
                meta: mergedMeta
            )
        }
    }

    enum Attachment: Equatable {
        case text(String)
        case destinationTag(String)
        case unknown(type: String, value: String)

        public var text: String? {
            if case let .text(value) = self { return value }
            return nil
        }

        init?(json: [String: Any]?) {
            guard let json, let type = json["type"] as? String else {
                return nil
            }

            let value = (json["value"] as? String) ?? (json["value"] as? NSNumber)?.stringValue ?? ""

            switch type {
            case "text": self = .text(value)
            case "destination_tag": self = .destinationTag(value)
            default: self = .unknown(type: type, value: value)
            }
        }

        // Only a text memo can be carried by the plain deposit transactions this app builds, and
        // only on a chain where that memo actually reaches the deposit-address owner. Anything else
        // must fail the route rather than be dropped: the provider matches the incoming deposit to
        // the order by this identifier, and a deposit it cannot match is typically unrecoverable.
        //
        // `memoType` is mandatory on purpose — it is what a caller must have decided BEFORE it can
        // read the memo out, so no new deposit builder can forget the question. Pass the chain's
        // BlockchainType.memoType, or the finer IPreSendHandler.memoType(address:) where the
        // destination address is known.
        public static func memo(_ attachment: Attachment?, memoType: MemoType) throws -> String? {
            switch attachment {
            case .none: return nil
            case let .some(.text(value)):
                guard memoType.deliversAttachment else { throw AttachmentError.undeliverable }
                return value
            case .some: throw AttachmentError.unsupported
            }
        }

        // The mirror of `memo` for the chains whose crediting identifier is a numeric field of
        // the transaction rather than a memo (XRP's Payment.DestinationTag). A text attachment is
        // refused here for the same reason a tag is refused above: it would have to ride a memo the
        // provider never reads, and an unmatched deposit is typically unrecoverable.
        public static func destinationTag(_ attachment: Attachment?) throws -> UInt32? {
            switch attachment {
            case .none: return nil
            case let .some(.destinationTag(value)):
                // the wire value is a string even when the server sends a JSON number
                guard let tag = XrpDestinationTag.parse(value) else { throw AttachmentError.outOfRange }
                return tag
            case .some: throw AttachmentError.unsupported
            }
        }

        public enum AttachmentError: Error {
            // A destination tag or an attachment kind this app does not know how to carry.
            case unsupported
            // A numeric identifier the chain's field cannot hold; truncating it would credit
            // somebody else's order.
            case outOfRange
            // A text memo the transaction could technically hold, but which would never reach the
            // provider on this chain (local-only or encrypted on-chain).
            case undeliverable
        }
    }

    enum Execution {
        case signedTransaction(chain: String, transactions: [SignableTx], approval: Approval?)
        // `amount` is the committed transfer amount (honored for transfer commits when <= previewed amount);
        // `unsignedTx` is kept for parsing fidelity only and is never signed for transfers.
        case transfer(chain: String, depositAddress: String, amount: Decimal?, attachment: Attachment?, unsignedTx: SignableTx?)
        // `inboundAddress` is empty when the server names no vault (a settlement-native sell such as
        // RUNE / CACAO / a secured asset, `delivery.kind == "cosmos_memo"`): it is then a MsgDeposit
        // carrying the memo, with no deposit address to display or send to.
        case thorchainDeposit(
            chain: String,
            inboundAddress: String,
            memo: String,
            delivery: Delivery,
            protocolName: String? = nil,
            amount: Decimal? = nil,
            asset: String? = nil,
            expiry: Date? = nil
        )

        var isTransfer: Bool {
            if case .transfer = self {
                return true
            }
            return false
        }

        var primarySignable: SignableTx? {
            switch self {
            case let .signedTransaction(_, transactions, _): transactions.first
            // a transfer is always built locally from `depositAddress` + `attachment`; the server's `unsignedTx` is never signed
            case .transfer: nil
            case let .thorchainDeposit(_, _, _, delivery, _, _, _, _): delivery.unsignedTx
            }
        }

        public var depositAddress: String? {
            switch self {
            case .signedTransaction: nil
            case let .transfer(_, depositAddress, _, _, _): depositAddress
            case let .thorchainDeposit(_, inboundAddress, _, _, _, _, _, _): inboundAddress.isEmpty ? nil : inboundAddress
            }
        }

        public var chain: String? {
            switch self {
            case let .signedTransaction(chain, _, _): return chain
            case let .transfer(chain, _, _, _, _): return chain
            case let .thorchainDeposit(chain, _, _, _, _, _, _, _): return chain
            }
        }

        func depositInstruction() -> (address: String, attachment: Attachment?)? {
            switch self {
            case let .transfer(_, depositAddress, _, attachment, _):
                return (depositAddress, attachment)
            case let .thorchainDeposit(_, inboundAddress, memo, _, _, _, _, _):
                // no vault: a MsgDeposit has no deposit address
                return inboundAddress.isEmpty ? nil : (inboundAddress, .text(memo))
            case .signedTransaction:
                return nil
            }
        }
    }

    struct SignableTx {
        public let kind: String
        public let json: [String: Any]
        public let innerTx: Any?
        public let message: String?
        public let psbt: String?
        public let xdr: String?

        public init(kind: String, json: [String: Any], innerTx: Any?, message: String?, psbt: String?, xdr: String?) {
            self.kind = kind
            self.json = json
            self.innerTx = innerTx
            self.message = message
            self.psbt = psbt
            self.xdr = xdr
        }
    }

    struct Approval {
        public let spender: String

        public init(spender: String) {
            self.spender = spender
        }
    }

    struct Delivery {
        public let kind: String
        public let router: String?
        public let approval: Approval?
        public let shieldedMemoAddress: String?
        public let unsignedTx: SignableTx?

        public init(kind: String, router: String?, approval: Approval?, shieldedMemoAddress: String?, unsignedTx: SignableTx?) {
            self.kind = kind
            self.router = router
            self.approval = approval
            self.shieldedMemoAddress = shieldedMemoAddress
            self.unsignedTx = unsignedTx
        }
    }

    struct TrackResponse {
        public let status: String
        // Absent on the v3 pre-observation body (`signed` / `not_started`, `legs: []`)
        public let fromAsset: String?
        public let toAsset: String?
        public let toAmount: Decimal?
        public let legs: [Leg]
        public let provider: String?
        public let pauseReason: String?
        // The inbound tx hash the server holds (reported through `signed`), when any
        public let hash: String?
        // /v3/split/track only: every recipient's own track body, in recipient order
        public let outputs: [Output]?

        public init(
            status: String,
            fromAsset: String?,
            toAsset: String?,
            toAmount: Decimal?,
            legs: [Leg],
            provider: String?,
            pauseReason: String?,
            hash: String? = nil,
            outputs: [Output]? = nil
        ) {
            self.status = status
            self.fromAsset = fromAsset
            self.toAsset = toAsset
            self.toAmount = toAmount
            self.legs = legs
            self.provider = provider
            self.pauseReason = pauseReason
            self.hash = hash
            self.outputs = outputs
        }

        public struct Output {
            public let index: Int
            public let status: String
            public let toAddress: String?
            public let fromAmount: Decimal?
            public let toAmount: Decimal?
            public let legs: [Leg]

            public init(index: Int, status: String, toAddress: String?, fromAmount: Decimal?, toAmount: Decimal?, legs: [Leg]) {
                self.index = index
                self.status = status
                self.toAddress = toAddress
                self.fromAmount = fromAmount
                self.toAmount = toAmount
                self.legs = legs
            }
        }

        public struct Leg {
            public let status: String
            public let type: String
            public let chainId: String
            public let txHash: String
            public let fromAsset: String
            public let toAsset: String
            public let isRefund: Bool?
            public let pauseReason: String?

            public init(
                status: String,
                type: String,
                chainId: String,
                txHash: String,
                fromAsset: String,
                toAsset: String,
                isRefund: Bool? = nil,
                pauseReason: String? = nil
            ) {
                self.status = status
                self.type = type
                self.chainId = chainId
                self.txHash = txHash
                self.fromAsset = fromAsset
                self.toAsset = toAsset
                self.isRefund = isRefund
                self.pauseReason = pauseReason
            }
        }
    }
}

extension USwapMultiSwapApi {
    struct TokensResponse: ImmutableMappable {
        let tokens: [TokenResponse]

        init(map: Map) throws {
            tokens = try map.value("tokens")
        }
    }

    struct TokenResponse: ImmutableMappable {
        let chain: String
        let chainId: String
        let address: String?
        let identifier: String
        let ticker: String?

        init(map: Map) throws {
            chain = try map.value("chain")
            chainId = try map.value("chainId")
            address = try? map.value("address")
            identifier = try map.value("identifier")
            ticker = try? map.value("ticker")
        }

        var token: Token {
            Token(
                chain: chain,
                chainId: chainId,
                address: address,
                identifier: identifier,
                ticker: ticker
            )
        }
    }

    struct RouteFeeMapping: ImmutableMappable {
        let fee: RouteFee

        init(map: Map) throws {
            let type: String = try map.value("type")
            let protocolName: String = (try? map.value("protocol")) ?? ""
            let chain: String = (try? map.value("chain")) ?? ""
            let asset: String = (try? map.value("asset")) ?? ""
            let amount: Decimal = try map.value("amount", using: USwapMultiSwapApi.decimalTransform)
            fee = RouteFee(type: type, protocolName: protocolName, chain: chain, asset: asset, amount: amount)
        }
    }

    struct AccuracyMapping: ImmutableMappable {
        let accuracy: Accuracy

        init(map: Map) throws {
            let matched: Int = try map.value("matched")
            let total: Int = try map.value("total")
            let avgDeviation: Decimal? = try? map.value("avgDeviation", using: USwapMultiSwapApi.decimalTransform)
            accuracy = Accuracy(matched: matched, total: total, avgDeviation: avgDeviation)
        }
    }

    struct RateLockMapping: ImmutableMappable {
        let rate: RateLock

        init(map: Map) throws {
            let id: String = try map.value("id")
            let floating: Bool = (try? map.value("floating")) ?? false
            rate = RateLock(id: id, floating: floating)
        }
    }

    struct AddressRulesMapping: ImmutableMappable {
        struct UnifiedRuleMapping: ImmutableMappable {
            let rule: AddressRules.UnifiedRule

            init(map: Map) throws {
                let receivers: [String] = (try? map.value("receivers")) ?? []
                let requiresOneOf: [String] = (try? map.value("requiresOneOf")) ?? []
                rule = AddressRules.UnifiedRule(receivers: receivers, requiresOneOf: requiresOneOf)
            }
        }

        struct FieldRuleMapping: ImmutableMappable {
            let rule: AddressRules.FieldRule

            init(map: Map) throws {
                let unified: UnifiedRuleMapping? = try? map.value("unified")
                let transparent: Bool? = try? map.value("transparent")
                let tex: Bool? = try? map.value("tex")
                let sameAsRefund: Bool? = try? map.value("sameAsRefund")
                rule = AddressRules.FieldRule(
                    unified: unified?.rule,
                    transparent: transparent,
                    tex: tex,
                    sameAsRefund: sameAsRefund
                )
            }
        }

        let rules: AddressRules

        init(map: Map) throws {
            let destination: FieldRuleMapping? = try? map.value("destination")
            let refund: FieldRuleMapping? = try? map.value("refund")
            let source: FieldRuleMapping? = try? map.value("source")
            rules = AddressRules(
                destination: destination?.rule,
                refund: refund?.rule,
                source: source?.rule
            )
        }
    }

    struct RouteMetaMapping: ImmutableMappable {
        let meta: RouteMeta

        static func parseMemolessMeta(json: [String: Any]) -> RouteMeta.ThorChainMeta.MemolessMeta {
            let requestedAmount = USwapMultiSwapApi.decimalTransform.transformFromJSON(json["requestedAmount"])
            let quotedAmount = USwapMultiSwapApi.decimalTransform.transformFromJSON(json["quotedAmount"])
            let maxReduction = USwapMultiSwapApi.decimalTransform.transformFromJSON(json["maxReduction"])
            let reference: String? = if let str = json["reference"] as? String {
                str
            } else if let num = json["reference"] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                num.stringValue
            } else {
                nil
            }
            let registrationHash = json["registrationHash"] as? String

            return RouteMeta.ThorChainMeta.MemolessMeta(
                requestedAmount: requestedAmount,
                quotedAmount: quotedAmount,
                maxReduction: maxReduction,
                reference: reference,
                registrationHash: registrationHash
            )
        }

        init(map: Map) throws {
            let thorchain: RouteMeta.ThorChainMeta?
            if let thorchainJson = map.JSON["thorchain"] as? [String: Any] {
                let slippageBps: Int? = try? map.value("thorchain.slippageBps")
                let totalBps: Int? = try? map.value("thorchain.totalBps")
                let memoless = (thorchainJson["memoless"] as? [String: Any]).map(Self.parseMemolessMeta(json:))
                thorchain = RouteMeta.ThorChainMeta(slippageBps: slippageBps, totalBps: totalBps, memoless: memoless)
            } else {
                thorchain = nil
            }

            let near: RouteMeta.NearMeta?
            if map.JSON["near"] is [String: Any] {
                let exactOutput: Bool = (try? map.value("near.exactOutput")) ?? false
                let minSellAmount: Decimal? = try? map.value("near.minSellAmount", using: USwapMultiSwapApi.decimalTransform)
                near = RouteMeta.NearMeta(exactOutput: exactOutput, minSellAmount: minSellAmount)
            } else {
                near = nil
            }

            let houdini: RouteMeta.HoudiniMeta?
            if map.JSON["houdini"] is [String: Any] {
                let swapName: String? = try? map.value("houdini.swapName")
                let min: Decimal? = try? map.value("houdini.min", using: USwapMultiSwapApi.decimalTransform)
                let max: Decimal? = try? map.value("houdini.max", using: USwapMultiSwapApi.decimalTransform)
                let requiresRefundAddress: Bool? = try? map.value("houdini.requiresRefundAddress")
                houdini = RouteMeta.HoudiniMeta(swapName: swapName, min: min, max: max, requiresRefundAddress: requiresRefundAddress)
            } else {
                houdini = nil
            }

            let pancakeswap: RouteMeta.PancakeSwapMeta?
            if map.JSON["pancakeswap"] is [String: Any] {
                let venues: [String] = (try? map.value("pancakeswap.venues")) ?? []
                pancakeswap = RouteMeta.PancakeSwapMeta(venues: venues)
            } else {
                pancakeswap = nil
            }

            meta = RouteMeta(thorchain: thorchain, near: near, houdini: houdini, pancakeswap: pancakeswap)
        }
    }

    struct ProviderDescriptorResponse: ImmutableMappable {
        private static let confidentialPrivacyValues: Set<String> = ["basic", "split"]

        let id: String
        let executionType: String
        let privacy: String
        let confidential: Bool
        let quotes: Bool
        let exactOutput: Bool
        let splitSwaps: Bool
        let suspended: Bool
        let suspensions: [SwapSuspension]
        let amlPolicy: String?
        let supportedChainIds: [String]
        let accuracy: Accuracy?
        let contacts: SwapProviderInfoManager.Contacts?

        init(map: Map) throws {
            id = try map.value("provider")
            // Absent on `quotes: false` entries
            executionType = (try? map.value("executionType")) ?? ""
            privacy = (try? map.value("privacy")) ?? "none"
            confidential = Self.confidentialPrivacyValues.contains(privacy)
            quotes = (try? map.value("quotes")) ?? true
            exactOutput = (try? map.value("exactOutput")) ?? false
            splitSwaps = (try? map.value("splitSwaps")) ?? false
            suspended = (try? map.value("suspended")) ?? false
            suspensions = (try? map.value("suspensions")) ?? []
            amlPolicy = try? map.value("amlPolicy")
            supportedChainIds = (try? map.value("supportedChainIds")) ?? []
            let accuracyMapping: AccuracyMapping? = try? map.value("accuracy")
            accuracy = accuracyMapping?.accuracy
            contacts = try? SwapProviderInfoManager.Contacts(map: map)
        }

        var descriptor: ProviderDescriptor {
            ProviderDescriptor(
                id: id,
                executionType: executionType,
                privacy: privacy,
                confidential: confidential,
                suspended: suspended,
                amlPolicy: amlPolicy,
                supportedChainIds: supportedChainIds,
                quotes: quotes,
                exactOutput: exactOutput,
                splitSwaps: splitSwaps,
                suspensions: suspensions,
                accuracy: accuracy,
                contacts: contacts
            )
        }
    }

    struct RateResponse: ImmutableMappable {
        let routes: [RateQuoteResponse]
        let providerErrors: [ProviderErrorResponse]

        init(map: Map) throws {
            // A full refusal may omit routes (or send null) and carry only providerErrors; malformed routes still fail
            routes = map.JSON["routes"] == nil || map.JSON["routes"] is NSNull ? [] : try map.value("routes")
            providerErrors = (try? map.value("providerErrors")) ?? []
        }
    }

    struct ProviderErrorResponse: ImmutableMappable {
        let providerId: String
        let message: String?
        let errorCode: String?
        let minimumAmount: Decimal?
        let maximumAmount: Decimal?

        init(map: Map) throws {
            providerId = ((try? map.value("provider")) ?? (try? map.value("providerId"))) ?? ""
            // The documented key is "error" on both surfaces; "message" is accepted first for server errors.
            message = (try? map.value("message")) ?? (try? map.value("error"))
            errorCode = try? map.value("errorCode")
            minimumAmount = try? map.value("minimumAmount", using: USwapMultiSwapApi.decimalTransform)
            maximumAmount = try? map.value("maximumAmount", using: USwapMultiSwapApi.decimalTransform)
        }

        var providerError: ProviderError {
            ProviderError(
                providerId: providerId,
                message: message,
                errorCode: errorCode,
                minimumAmount: minimumAmount,
                maximumAmount: maximumAmount
            )
        }
    }

    struct RateQuoteResponse: ImmutableMappable {
        let expectedBuyAmount: Decimal
        let minBuyAmount: Decimal?
        let buyAsset: String?
        let estimatedTime: TimeInterval?
        let execution: ExecutionResponse?
        let approvalSpender: String?
        let providerId: String
        let sellAmount: Decimal?
        let expectedSellAmount: Decimal?
        let minSellAmount: Decimal?
        let exactOutput: Bool
        let expiresAt: Date?
        let fees: [RouteFee]
        let addressRules: AddressRules?
        let amlPolicy: String?
        let accuracy: Accuracy?
        let rate: RateLock?
        let meta: RouteMeta?

        init(map: Map) throws {
            expectedBuyAmount = try map.value("expectedBuyAmount", using: USwapMultiSwapApi.decimalTransform)
            minBuyAmount = try? map.value("minBuyAmount", using: USwapMultiSwapApi.decimalTransform)
            buyAsset = try? map.value("buyAsset")
            estimatedTime = try? map.value("estimatedTime.total")
            execution = try? map.value("execution")
            approvalSpender = (try? map.value("approvalSpender")) ?? execution?.approvalSpender
            providerId = ((try? map.value("providers") as [String]) ?? []).first ?? ""
            sellAmount = try? map.value("sellAmount", using: USwapMultiSwapApi.decimalTransform)
            expectedSellAmount = try? map.value("expectedSellAmount", using: USwapMultiSwapApi.decimalTransform)
            minSellAmount = try? map.value("meta.near.minSellAmount", using: USwapMultiSwapApi.decimalTransform)
            exactOutput = (try? map.value("meta.near.exactOutput")) ?? false
            expiresAt = try? map.value("expiresAt", using: USwapMultiSwapApi.millisecondsDateTransform)
            let feeMappings: [RouteFeeMapping] = (try? map.value("fees")) ?? []
            fees = feeMappings.map(\.fee)
            let rulesMapping: AddressRulesMapping? = try? map.value("addressRules")
            addressRules = rulesMapping?.rules
            amlPolicy = try? map.value("amlPolicy")
            let accuracyMapping: AccuracyMapping? = try? map.value("accuracy")
            accuracy = accuracyMapping?.accuracy
            let rateMapping: RateLockMapping? = try? map.value("rate")
            rate = rateMapping?.rate
            let metaMapping: RouteMetaMapping? = try? map.value("meta")
            meta = metaMapping?.meta
        }

        var quote: RateQuote {
            RateQuote(
                expectedBuyAmount: expectedBuyAmount,
                minBuyAmount: minBuyAmount,
                buyAsset: buyAsset,
                estimatedTime: estimatedTime,
                approvalSpender: approvalSpender,
                providerId: providerId,
                sellAmount: sellAmount,
                minSellAmount: minSellAmount,
                exactOutput: exactOutput,
                expectedSellAmount: expectedSellAmount,
                expiresAt: expiresAt,
                fees: fees,
                addressRules: addressRules,
                amlPolicy: amlPolicy,
                accuracy: accuracy,
                rate: rate,
                meta: meta
            )
        }
    }

    struct SwapResponseMapping: ImmutableMappable {
        let expectedBuyAmount: Decimal
        let minBuyAmount: Decimal?
        let buyAsset: String?
        let estimatedTime: TimeInterval?
        let execution: ExecutionResponse?
        let uuid: String?
        let approvalSpender: String?
        let sellAmount: Decimal?
        let expectedSellAmount: Decimal?
        let minSellAmount: Decimal?
        let exactOutput: Bool
        let previewToken: String?
        let stubDepositAddress: String?
        let expiresAt: Date?
        let fees: [RouteFee]
        let addressRules: AddressRules?
        let amlPolicy: String?
        let accuracy: Accuracy?
        let rate: RateLock?
        let meta: RouteMeta?

        init(map: Map) throws {
            expectedBuyAmount = try map.value("expectedBuyAmount", using: USwapMultiSwapApi.decimalTransform)
            minBuyAmount = try? map.value("minBuyAmount", using: USwapMultiSwapApi.decimalTransform)
            buyAsset = try? map.value("buyAsset")
            estimatedTime = try? map.value("estimatedTime.total")
            // A present execution is parsed strictly, as commit does: a malformed one must fail the
            // preview rather than read as "no execution" and pass for a transfer awaiting its address.
            execution = map.JSON["execution"] == nil || map.JSON["execution"] is NSNull ? nil : try map.value("execution")
            uuid = try? map.value("uuid")
            approvalSpender = (try? map.value("approvalSpender")) ?? execution?.approvalSpender
            sellAmount = try? map.value("sellAmount", using: USwapMultiSwapApi.decimalTransform)
            expectedSellAmount = try? map.value("expectedSellAmount", using: USwapMultiSwapApi.decimalTransform)
            minSellAmount = try? map.value("meta.near.minSellAmount", using: USwapMultiSwapApi.decimalTransform)
            exactOutput = (try? map.value("meta.near.exactOutput")) ?? false
            previewToken = try? map.value("previewToken")
            stubDepositAddress = try? map.value("stubDepositAddress")
            expiresAt = try? map.value("expiresAt", using: USwapMultiSwapApi.millisecondsDateTransform)
            let feeMappings: [RouteFeeMapping] = (try? map.value("fees")) ?? []
            fees = feeMappings.map(\.fee)
            let rulesMapping: AddressRulesMapping? = try? map.value("addressRules")
            addressRules = rulesMapping?.rules
            amlPolicy = try? map.value("amlPolicy")
            let accuracyMapping: AccuracyMapping? = try? map.value("accuracy")
            accuracy = accuracyMapping?.accuracy
            let rateMapping: RateLockMapping? = try? map.value("rate")
            rate = rateMapping?.rate
            let metaMapping: RouteMetaMapping? = try? map.value("meta")
            meta = metaMapping?.meta
        }

        var response: SwapResponse {
            SwapResponse(
                expectedBuyAmount: expectedBuyAmount,
                minBuyAmount: minBuyAmount,
                buyAsset: buyAsset,
                estimatedTime: estimatedTime,
                execution: execution?.execution,
                uuid: uuid,
                approvalSpender: approvalSpender,
                sellAmount: sellAmount,
                minSellAmount: minSellAmount,
                exactOutput: exactOutput,
                previewToken: previewToken,
                stubDepositAddress: stubDepositAddress,
                expiresAt: expiresAt,
                expectedSellAmount: expectedSellAmount,
                fees: fees,
                addressRules: addressRules,
                amlPolicy: amlPolicy,
                accuracy: accuracy,
                rate: rate,
                meta: meta
            )
        }
    }

    struct CommitResponseMapping: ImmutableMappable {
        let status: String
        let uuid: String?
        let sellAmount: Decimal?
        let expectedSellAmount: Decimal?
        let expectedBuyAmount: Decimal?
        let minBuyAmount: Decimal?
        let expiresAt: Date?
        let replayed: Bool
        let execution: ExecutionResponse?
        let meta: [String: Any]?
        let memolessMeta: RouteMeta.ThorChainMeta.MemolessMeta?

        init(map: Map) throws {
            status = try map.value("status")
            uuid = try? map.value("uuid")
            sellAmount = try? map.value("sellAmount", using: USwapMultiSwapApi.decimalTransform)
            expectedSellAmount = try? map.value("expectedSellAmount", using: USwapMultiSwapApi.decimalTransform)
            expectedBuyAmount = try? map.value("expectedBuyAmount", using: USwapMultiSwapApi.decimalTransform)
            minBuyAmount = try? map.value("minBuyAmount", using: USwapMultiSwapApi.decimalTransform)
            expiresAt = try? map.value("expiresAt", using: USwapMultiSwapApi.millisecondsDateTransform)
            replayed = (try? map.value("replayed")) ?? false
            meta = try? map.value("meta")
            if let thorchainJson = meta?["thorchain"] as? [String: Any],
               let memolessJson = thorchainJson["memoless"] as? [String: Any]
            {
                memolessMeta = RouteMetaMapping.parseMemolessMeta(json: memolessJson)
            } else {
                memolessMeta = nil
            }
            // Absent means "execute as previewed"; present must parse — a malformed execution that
            // silently became nil would send the preview's stub build.
            if map["execution"].currentValue != nil {
                let parsed: ExecutionResponse = try map.value("execution")
                execution = parsed
            } else {
                execution = nil
            }
        }

        var response: CommitResponse {
            CommitResponse(
                status: status,
                uuid: uuid,
                sellAmount: sellAmount,
                expectedBuyAmount: expectedBuyAmount,
                minBuyAmount: minBuyAmount,
                expiresAt: expiresAt,
                replayed: replayed,
                execution: execution?.execution,
                expectedSellAmount: expectedSellAmount,
                meta: meta,
                memolessMeta: memolessMeta
            )
        }
    }

    struct SignedResponseMapping: ImmutableMappable {
        let uuid: String
        let status: String
        let hash: String?

        init(map: Map) throws {
            uuid = try map.value("uuid")
            status = try map.value("status")
            hash = try? map.value("hash")
        }

        var response: SignedResponse {
            SignedResponse(uuid: uuid, status: status, hash: hash)
        }
    }

    struct TrackResponseMapping: ImmutableMappable {
        let status: String
        let fromAsset: String?
        let toAsset: String?
        let toAmount: Decimal?
        let legs: [LegMapping]
        let provider: String?
        let pauseReason: String?
        let hash: String?
        let index: Int?
        let toAddress: String?
        let fromAmount: Decimal?
        let outputs: [TrackResponseMapping]?

        init(map: Map) throws {
            status = try map.value("status")
            index = try? map.value("index")
            toAddress = try? map.value("toAddress")
            fromAmount = try? map.value("fromAmount", using: USwapMultiSwapApi.decimalTransform)

            // /v3/split/track: the top-level status is the aggregate (least-finished output); the
            // split reads as one swap whose amount out is the sum of the outputs and whose legs are theirs
            if map.JSON["splitUuid"] != nil, map.JSON["outputs"] != nil {
                let outputs: [TrackResponseMapping] = try map.value("outputs")
                let toAmounts = outputs.compactMap(\.toAmount)

                fromAsset = outputs.first?.fromAsset
                toAsset = outputs.first?.toAsset
                toAmount = !outputs.isEmpty && toAmounts.count == outputs.count ? toAmounts.reduce(0, +) : nil
                legs = outputs.flatMap(\.legs)
                provider = (try? map.value("providers") as [String])?.first
                pauseReason = outputs.first(where: { $0.status == "action_required" })?.pauseReason
                hash = try? map.value("hash")
                self.outputs = outputs
                return
            }

            // Before the deposit is observed /v3/track answers `{ uuid, status, providers, hash?, legs: [] }`
            // with no assets, so only `status` is required.
            fromAsset = try? map.value("fromAsset")
            toAsset = try? map.value("toAsset")
            toAmount = try? map.value("toAmount", using: USwapMultiSwapApi.decimalTransform)
            legs = (try? map.value("legs")) ?? []
            provider = (try? map.value("providers") as [String])?.first
            pauseReason = try? map.value("meta.pauseReason")
            hash = try? map.value("hash")
            outputs = nil
        }

        var response: TrackResponse {
            TrackResponse(
                status: status,
                fromAsset: fromAsset,
                toAsset: toAsset,
                toAmount: toAmount,
                legs: legs.map(\.leg),
                provider: provider,
                pauseReason: pauseReason,
                hash: hash,
                outputs: outputs?.enumerated().map { position, output in
                    TrackResponse.Output(
                        index: output.index ?? position,
                        status: output.status,
                        toAddress: output.toAddress,
                        fromAmount: output.fromAmount,
                        toAmount: output.toAmount,
                        legs: output.legs.map(\.leg)
                    )
                }
            )
        }

        struct LegMapping: ImmutableMappable {
            let status: String
            let type: String
            let chainId: String
            let txHash: String
            let fromAsset: String
            let toAsset: String
            let isRefund: Bool?
            let pauseReason: String?

            init(map: Map) throws {
                status = try map.value("status")
                type = try map.value("type")
                chainId = try map.value("chainId")
                txHash = (try? map.value("hash")) ?? ""
                fromAsset = try map.value("fromAsset")
                toAsset = try map.value("toAsset")
                isRefund = try? map.value("meta.refund")
                pauseReason = try? map.value("meta.pauseReason")
            }

            var leg: TrackResponse.Leg {
                TrackResponse.Leg(
                    status: status,
                    type: type,
                    chainId: chainId,
                    txHash: txHash,
                    fromAsset: fromAsset,
                    toAsset: toAsset,
                    isRefund: isRefund,
                    pauseReason: pauseReason
                )
            }
        }
    }

    enum ExecutionResponse: ImmutableMappable {
        case signedTransaction(chain: String, transactions: [SignableTxResponse], approval: ApprovalResponse?)
        case transfer(chain: String, depositAddress: String, amount: Decimal?, attachment: Attachment?, unsignedTx: SignableTxResponse?)
        case thorchainDeposit(
            chain: String,
            inboundAddress: String,
            memo: String,
            delivery: DeliveryResponse,
            protocolName: String?,
            amount: Decimal?,
            asset: String?,
            expiry: Date?
        )

        init(map: Map) throws {
            let method: String = try map.value("method")
            switch method {
            case "signed_transaction":
                self = try .signedTransaction(
                    chain: map.value("chain"),
                    transactions: (try? map.value("transactions")) ?? [],
                    approval: try? map.value("approval")
                )
            case "transfer":
                let rawAttachment = map.JSON["attachment"]
                let attachment: Attachment?
                if rawAttachment == nil || rawAttachment is NSNull {
                    attachment = nil
                } else if let attachmentJson = rawAttachment as? [String: Any],
                          let parsed = Attachment(json: attachmentJson)
                {
                    attachment = parsed
                } else {
                    throw MapError(key: "attachment", currentValue: rawAttachment, reason: "Malformed transfer attachment")
                }

                self = try .transfer(
                    chain: map.value("chain"),
                    depositAddress: map.value("depositAddress"),
                    amount: try? map.value("amount", using: USwapMultiSwapApi.decimalTransform),
                    attachment: attachment,
                    unsignedTx: try? map.value("unsignedTx")
                )
            case "thorchain_deposit":
                self = try .thorchainDeposit(
                    chain: map.value("chain"),
                    // absent for a settlement-native sell (`delivery.kind == "cosmos_memo"`)
                    inboundAddress: (try? map.value("inboundAddress")) ?? "",
                    memo: map.value("memo"),
                    delivery: map.value("delivery"),
                    protocolName: try? map.value("protocol"),
                    amount: try? map.value("amount", using: USwapMultiSwapApi.decimalTransform),
                    asset: try? map.value("asset"),
                    expiry: try? map.value("expiry", using: USwapMultiSwapApi.secondsDateTransform)
                )
            default:
                throw MapError(key: "method", currentValue: method, reason: "Unsupported execution method")
            }
        }

        var approvalSpender: String? {
            switch self {
            case let .signedTransaction(_, _, approval):
                approval?.spender
            case .transfer:
                nil
            case let .thorchainDeposit(_, _, _, delivery, _, _, _, _):
                delivery.approval?.spender
            }
        }

        var execution: Execution {
            switch self {
            case let .signedTransaction(chain, transactions, approval):
                .signedTransaction(
                    chain: chain,
                    transactions: transactions.map(\.signableTx),
                    approval: approval?.approval
                )
            case let .transfer(chain, depositAddress, amount, attachment, unsignedTx):
                .transfer(
                    chain: chain,
                    depositAddress: depositAddress,
                    amount: amount,
                    attachment: attachment,
                    unsignedTx: unsignedTx?.signableTx
                )
            case let .thorchainDeposit(chain, inboundAddress, memo, delivery, protocolName, amount, asset, expiry):
                .thorchainDeposit(
                    chain: chain,
                    inboundAddress: inboundAddress,
                    memo: memo,
                    delivery: delivery.delivery,
                    protocolName: protocolName,
                    amount: amount,
                    asset: asset,
                    expiry: expiry
                )
            }
        }
    }

    struct SignableTxResponse: ImmutableMappable {
        let kind: String
        let json: [String: Any]
        let innerTx: Any?
        let message: String?
        let psbt: String?
        let xdr: String?

        init(map: Map) throws {
            kind = try map.value("kind")
            json = (try? map.value("json")) ?? map.JSON
            innerTx = try? map.value("tx")
            message = try? map.value("message")
            psbt = try? map.value("psbt")
            xdr = try? map.value("xdr")
        }

        var signableTx: SignableTx {
            SignableTx(
                kind: kind,
                json: json,
                innerTx: innerTx,
                message: message,
                psbt: psbt,
                xdr: xdr
            )
        }
    }

    struct ApprovalResponse: ImmutableMappable {
        let spender: String

        init(map: Map) throws {
            spender = try map.value("spender")
        }

        var approval: Approval {
            Approval(spender: spender)
        }
    }

    struct DeliveryResponse: ImmutableMappable {
        let kind: String
        let router: String?
        let approval: ApprovalResponse?
        let shieldedMemoAddress: String?
        let unsignedTx: SignableTxResponse?

        init(map: Map) throws {
            kind = try map.value("kind")
            router = try? map.value("router")
            approval = try? map.value("approval")
            shieldedMemoAddress = try? map.value("shieldedMemoAddress")
            unsignedTx = try? map.value("unsignedTx")
        }

        var delivery: Delivery {
            Delivery(
                kind: kind,
                router: router,
                approval: approval?.approval,
                shieldedMemoAddress: shieldedMemoAddress,
                unsignedTx: unsignedTx?.signableTx
            )
        }
    }
}
