# Upstream synchronization record

## November 2026

Branch `upstream-sync` merges `horizontalsystems/unstoppable-wallet-ios`
`master` through `1da5adb4d` (381 commits) onto Thwallet `master`. The Android
repository made the matching synchronization on its own `upstream-sync` branch.

### Maintainer decisions (2026-11-14)

- **Native THORChain swaps stay.** Upstream deleted its native THORChain and
  Maya swap providers and quotes both through its USwap backend. Thwallet keeps
  `ThorChainMultiSwapProvider` / `BaseThorChainMultiSwapProvider`, rebuilt on
  upstream's last native version and the current provider protocol, and
  registers it in `SwapProviderResolver` in place of the USwap THORChain entry.
  Quote requests still omit `affiliate` and `affiliate_bps`
  (`ThorChainAffiliatePolicy`). Maya follows upstream through USwap. A THORkit
  backend is expected to replace this path later.
- **XRP follows upstream.** Upstream's XRP Ledger integration (persisted UID
  `xrp`, `XrpKit`, issued tokens as `TokenType.xrpAsset`) is adopted. Thwallet's
  own `xrp-support` branch (`ripple|native`, hand-written codec) is superseded
  and must not be merged. Android made the same choice, so the identifier is
  equal on both platforms.
- **Robinhood Chain** uses upstream's first-class `.robinhood` type under the
  same `robinhood` UID and chain ID 4663; see `EVM_NETWORKS.md`.

### Thwallet hardening carried onto upstream's rewritten code

- EVM gas validation, the Mantle and OP-stack additional-fee handling and the
  value-plus-fee balance policy live in `EvmFeeEstimator` / `EvmSendHandler`.
  The legacy Rx fee services upstream removed as dead code are gone.
- WalletConnect EVM requests on the new stack (`WalletConnect/Requests/Evm/`):
  `from` must be the signing account; quantities, calldata, gas-price fields,
  `type` and access lists are parsed fail-closed; gas is validated against the
  chain cap before signing; a dApp-supplied gas limit still goes through the
  fee estimator and balance policy.
- USwap server-built EVM transactions are decoded by `USwapEvmSignableParser`:
  a present but malformed `value`, `gas` or `data` rejects the route.

### Dependency forks

| Fork | Pinned revision | Base |
| --- | --- | --- |
| `BitcoinCore.Swift` | `74331848b91ae39e90781872e2006665d3c4abf7` | upstream 3.2.0 (unchanged) |
| `DogecoinKit.Swift` | `a2e55ec94b406b9323cc6b38adf0f50a67b2b144` | HdWalletKit 1.3.2, HsToolKit 2.0.7 |
| `EvmKit.Swift` | `3171b644b0cd4b62adea1923cad47a53c8974d2a` | upstream 2.7.0 |
| `MarketKit.Swift` | `a91a596dd09930d3b3aa61b881d3734bb3d51247` | upstream 3.6.22 + X-API-Key + Dogecoin/EVM/Cosmos catalogs |
| `ThorChainKit.Swift` | `5d9bbc79ccd6916f549376d148d907d0a941094c` | upstream 1.2.2 + `Network.cosmosMainnet` (GAIA / ATOM) |

EvmKit 2.7.0 lets the app replace the transaction syncer list; the fork keeps
the RPC-only pending-transaction reconciler across `set(syncers:)`.

`Package.resolved` cannot be produced without Xcode. Run the CI workflow with
`refresh_package_resolved` enabled, download the `package-resolved` artifact and
commit it.

## December 2026 — THORChain Swap API v3 migration

Branch `upstream-sync` migrated the swap aggregator backend (matching Android)
from Unstoppable's `swap-api.unstoppable.money/v3` to THORChain's Swap API v3
(`https://api.thorchain.org/v3`, `thorchain/client/aggregator!4`) and switched
active THORChain swaps onto the same v3 pipeline.

- **All 14 active swap providers route through TC Aggregator v3.** Active
  THORChain swaps now route through `https://api.thorchain.org/v3` (`THORCHAIN`
  via `thorChainUSwapEntry` in `SwapProviderResolver` on iOS; `u_THORCHAIN` on
  Android), alongside `MAYACHAIN`, `NEAR`, `LIFI`, `CIRCLE`, `JUPITER`,
  `ONEINCH`, `BARTER`, `UNISWAP`, `PANCAKESWAP_API`, `STELLAR_DEX`,
  `AXELAR_ITS`, `HOUDINI_PRIVATE`, and **`THORCHAIN_MEMOLESS`** (scoped strictly
  to native ZEC sells so ZEC->THORChain swaps work without duplicating
  `THORCHAIN` on non-ZEC swaps). `THORCHAIN` and `THORCHAIN_MEMOLESS` batch into
  `USwapRateBatcher`'s `POST /v3/rate` requests. Removed Unstoppable providers
  live in `SwapProviderFactory.retiredProviderNames` for history rendering, and
  `PrivateSend` disables cleanly without `NEAR_CONFIDENTIAL` until an
  exact-output `privacy: "basic"` provider exists.
  `MultiSwapProviderManager.effectiveProviderIds(records:)` follows
  `/v3/providers` consistently for all 14 active providers (filtering
  `suspended: true` with no offline force-injection).
- **Hardened `thorchain_deposit` across TRON, SOL, XRP & ZEC-memoless parity.**
  `USwapMultiSwapProvider.requiresThorChainDepositExecution` refuses missing or
  downgraded non-`thorchain_deposit` executions on `THORCHAIN`/`MAYACHAIN`;
  `ThorChainSwapMemo.validate` checks swap syntax and destination equality
  (including ZIP-320 single-case `tex1`); `USwapEvmFinalQuoteBuilder` validates
  EVM `depositWithExpiry` calldata (router/inbound target, selector
  `0x44bc937b`, vault address, native/ERC-20 asset and exact raw amount,
  overflow-safe memo bounds, and decoded memo equality); and
  `USwapThorChainFinalQuoteBuilder` resolves `cosmos_memo` `.send` vs
  `.deposit` paths cleanly while failing closed on empty non-`cosmos_memo`
  vaults. All 12 supported external THORChain chains + `THOR` now have buy and
  sell parity across iOS and Android (leaving only Cosmos Hub `GAIA`):
  - *XRP (`THORCHAIN` sell, zero kit fork):* local `XrpKit.sendXrp(..., memo:)`
    with XRPL `Memos` (`<= 999` UTF-8 bytes / 1024-byte serialized budget),
    native XRP only, classic untrimmed `r...` check rejecting tagged
    X-addresses, keeping `.transfer` strictly `destinationTag`-only.
  - *SOL (`THORCHAIN` sell, zero kit fork):* `ThorChainSolanaDeposit` builds a
    local Legacy wire tx (`SystemProgram.Transfer` + SPL Memo v2 `<= 566` UTF-8
    bytes) when `delivery.unsignedTx` is absent and strictly validates both
    local and server-built Legacy/V0 txs (zero ALTs, single signer =
    `sourceAddress`, strict `accountKeys` allowlist, exact UTF-8 memo bytes,
    and `ComputeBudget` priority-fee cap `<= 0.1 SOL` paired with
    `SetComputeUnitLimit`).
  - *TRON (`THORCHAIN` sell):* unblocked `.tron` in `supportsThorChainDeposit`;
    `ThorChainTronDeposit` validates `SHA256(raw_data_hex) == txID`, explicit
    `visible == false`, 32-bit-tag-bounded pure-Swift protobuf + JSON
    cross-checks (`ref_block_*`, `expiration`, `timestamp`, `fee_limit`,
    `Permission_id == 0`, empty `auths`/`scripts`, `raw_data.data` UTF-8 memo)
    for native TRX (`TransferContract`), live TRC-20 direct `transfer()`
    (`a9059cbb`), and router `depositWithExpiry` (`44bc937b`).
    `USwapTronFinalQuoteBuilder` normalizes omitted `call_value` to `0` on a
    fee-estimation copy only while preserving verbatim broadcast JSON and
    enforcing TRC-20 balance checks.
  - *ZEC (`THORCHAIN_MEMOLESS` sell + transparent buy guards):* direct
    `THORCHAIN` ZEC sells stay excluded (Zodl lacks transparent `OP_RETURN`;
    `MAYACHAIN` keeps ZEC sells via `shieldedMemoAddress`), while native ZEC
    sells route via `THORCHAIN_MEMOLESS` (`transfer`, transparent `t1...`
    `refundAddress`, `shouldIncludeSourceAddress: { _ in false }`, refuses any
    preview `execution`, unconditionally requires `commit.execution` with
    explicit `execution.amount` and exact 128-bit `ZcashSendService.exactZatoshi`
    -> `synchronizer.proposeTransfer(zatoshi:)`). Both `THORCHAIN` and
    `THORCHAIN_MEMOLESS` pin `acceptsUnifiedZcashRefund = false` and enforce
    transparent/TEX ZEC destinations even when `/v3/rate` or `/v3/preview` omits
    `addressRules`.
- **Legacy native THORChain continuity and zero-affiliate guard intact.**
  Pre-migration `"THORCHAIN"` rows (`providerSwapId == nil` or blank, matched by
  `USwapTracker.usesLegacyThorNodeTracker`) continue tracking directly against
  THORNode `GET /thorchain/tx/status/{hash}` via `ThorNodeSwapTracker`
  (stripping leading `0x`/`0X`, preserving Solana base58 case, dividing
  `Coin.amount` strictly by `1e8`, separating `REFUND:` outbounds from user
  payouts, and never persisting `BLANK_TX_ID`), while new aggregator THORChain
  swaps track via `POST /v3/track { uuid, inboundTxHash? }`.
  `ThorChainMultiSwapProvider` / `BaseThorChainMultiSwapProvider`
  (`affiliate = nil`, `affiliateBps = nil`, `ThorChainAffiliatePolicy`) and
  `ThorChainAffiliatePolicyTests` / `ThorChainSwapQuoteTests` remain intact.
- **API key & cache migration.** `AppEnvironment.Config.dev` and `.prod` both
  default `swapApiUrl` to `https://api.thorchain.org` (optional `SwapApiUrl`
  override). `USWAP_API_KEY` remains empty in `Config.template.xcconfig` and is
  provisioned via local untracked `Config.xcconfig` (obtained via THORChain
  developer Discord). GRDB migration `"Migrate swap caches to THORChain
  Aggregator v3"` clears stale Unstoppable provider/token caches.
- **Protocol & rate-limit compliance.** Shared `Core.shared.uSwapApi`, batched
  `POST /v3/rate` (`USwapRateBatcher`), 20s quote-screen `/v3/rate` timer
  removed (confirmation `/v3/preview` refresh preserved), `X-Session-Id`
  propagation, `429 Retry-After` and `502`/`503`/`504` backoff, idempotent
  `/v3/commit` retry (`409 in_progress` and transient errors), removed
  `GET /v3/check-addresses` replaced by `403 addressBlacklisted`, strict
  `POST /v3/track { uuid, inboundTxHash? }` (60s poll), `Swap.Status.committing`
  and `.actionRequired` kept in `Swap.pendingStatuses` with all six
  `PauseReason`s, and route-level ZEC `addressRules`.

## December 2026 — Upstream 0.54.0 and kit mining

High-value upstream `0.54.0` (`develop`) bugfixes, security hardening, and kit
fixes were mined across `Wallet-iOS`, `Wallet` (Android), and all six forked
kit repositories while keeping current kit pins unchanged until the updated
forks are pushed.

- **App fixes (`Wallet-iOS` & Android parity):**
  - *Deadlock, security & deep-link hardening:* `ThorChainKitManager`
    re-entrant deadlock fix (`kitUpdatedRelay.accept(())` moved outside
    `queue.sync`); account-scoped temporary swap destinations
    (`DestinationHelper` + `USwapTemporaryDestinationCache`);
    `ZanoNodeUrlValidator` (`http`/`https` only); strict `AddressUri` amount
    bounds (reject negative and `> uint256` / `> 78`-digit values) +
    `BaseFiatService` overflow/NaN guards; `CoinDeepLinkMatcher.isValidUid` +
    `WidgetCoinEventHandler` `../` path-traversal guard; opaque URI regression
    coverage (matching Android `uri.isHierarchical` guard).
  - *Swap, fee, sync & v3 hygiene:* `FeePriority` (`.priority` for swaps,
    approvals/revokes, CrossPay, PrivateSend), `prioritizedLegacy` (+20%
    rounded up), and `BitcoinFeeRateProvider.recommendedRate`
    (`max(fastestFee, halfHourFee)`); monotonic `quoteGeneration` fence and
    `@MainActor` validation cancellation; strict preview `execution` parsing
    and exact-output `expectedSellAmount` (`exactOutputCost`) ranking;
    `SwapLegsBuilder` (`action_required` links, refund exclusion, `swap.txHash`
    fallback, persisted `isRefund`/`pauseReason`); `SwapHistoryManager`
    account-switch subscription and serialized sync; `MultiSwapDefaultPairResolver`
    / `MultiSwapPopularTokenResolver` guards and `MarketKit.Kit.freshCoinPrice`;
    `X-Session-Id` rotation, lowercase EVM `.eip20` catalog keys with load-time
    normalization, tolerant `/v3/providers` parsing; Copy Raw Data
    (`SwapRawData` + 10-minute clipboard expiry in all 9 locales);
    `@MainActor` commit & cancellation checks in `EvmTransactionService.sync()`
    / `UtxoTransactionService.sync()`; `ThorChainEndpointManager.hasEndpointChoice`;
    `Eip20AddressValidator` 32-byte ABI guard; 5-file Merkle syncer hardening;
    Sepolia Etherscan V2 URL & testnet default transaction source; and app /
    Widget / Intents Horizontal Systems `X-API-Key` migration.
  - *Corresponding Android mining:* uncertain-broadcast/swap-lock/double-tap &
    ZEC multi-tx transfer safety (`SendNodeFailover`, `ZcashSendFlow`,
    `MoneroNodeError`), launch privacy fix #10014 (`isInUseAtStartup()` +
    EVM Auto-Select), eager `EthereumKit.init()`, tx history pagination race
    fixes, Zcash endpoint URL/pinger & `LocalNetworkAccess`, Android EIP-1559
    `maxFeePerGas` fix, matching v3 swap hygiene, and app-side `X-API-Key`.
- **Six forked kits (verified locally, ready to push & bump):**
  - `EvmKit.Swift` (`upstream-sync`, local `3171b64` -> `c447d04`, 7 commits):
    upstream `2.7.1`–`2.10.2` (Sepolia V2 / `coinType = 60` / stored
    `Chain.isMainNet` / 10M gas limit, `EIP1559GasPriceProvider.Priority`,
    custom HTTP headers / `X-API-Key`, `RpcNode` / `RpcSource.httpPool`
    failover + `isSafeToResend` + `HsToolKit 2.0.7`, `ApiRpcSyncer`
    duplicate-poll / rate-limit / start-sync fixes + `MonotonicClock`) plus
    Android `57bd0be` whole-phrase `RpcErrorClassifier.isAlreadyBroadcast`
    parity (rejects `"unknown transaction type"`).
  - `BitcoinCore.Swift` (`dogecoin-support`, local `74331848` -> `8c2c01b5`, 2
    commits): Blockchair silent-404 fix, cross-chain `BlockchairRequestScheduler`
    actor (250ms spacing, 4 attempts 1s/2s/4s backoff), `BlockchairApiSyncer`
    lock/generation guard & initial-restore `stopHeight: nil`, fail-loud
    missing block hashes, and `HsToolKit 2.0.7` floor (drop-in compatible with
    `DogecoinKit.Swift`).
  - `MarketKit.Swift` (`upstream-sync`, local `4270a46` -> `11524ca`, 1
    commit): `X-API-Key` on `HsProvider` and `HsNftProvider` (`758d155`,
    drop-in compatible).
  - *Android kits (uncommitted on `upstream-sync`, drop-in compatible with
    `Wallet`):* `ethereum-kit-android` (`57bd0be`, `838f055`, per-endpoint
    auth/`X-API-Key`, `UriFailover`), `bitcoin-kit-android` (Blockchair
    silent-404 + restore-robustness + `HsApi` `X-API-Key`), and
    `market-kit-android` (`X-API-Key`).
- **Deferred until kit pin bumps:**
  - *iOS (`Package.swift` / `Package.resolved` unchanged):* `EvmKit.Swift`
    `.high` EIP-1559 priority, custom `X-API-Key` headers on `EvmKit.RpcSource`,
    `.httpPool(nodes:)` / `RpcNode` Auto-Select failover + pattern updates in
    `EvmSyncSource.swift` and `TronKitManager.swift`, `isSafeToResend = false`
    on `MerkleSendRawTransactionJsonRpc` and `CancelTransactionJsonRpc`,
    Sepolia `coinType: 60` / `gasLimit: 10_000_000` / `isMainNet: false`,
    `TronKit.Swift` `1.7.0`/`1.8.0` (`X-API-Key` + `.httpPool` failover), and
    `MarketKit.Swift` / `BitcoinCore.Swift` bumps followed by CI
    `refresh_package_resolved`.
  - *Android (`gradle/libs.versions.toml` unchanged):* Tron/Monero/Zano
    kit-dependent failover, sweep, and pinger changes plus kit-side HS
    `X-API-Key` headers (`bitcoin-kit-android`, `fee-rate-kit-android`,
    `ethereum-kit-android`, `tron-kit-android`, `market-kit-android`).
- **Final verification:**
  - *iOS (`Wallet-iOS`):* **116/116** modified/new `.swift` files
    `swiftc -parse` clean + `plutil -lint` OK (`Intents/Info.plist` and all 9
    `Localizable.strings`) + static compiler, visibility, pinned-kit, and
    parity audit clean (GitHub Actions Xcode 26.4 CI build & test run pending
    push because Xcode is not installed on this Mac).
  - *Swift kits:* **35/35** modified/new `.swift` files `swiftc -parse` clean
    (`EvmKit.Swift` 26, `BitcoinCore.Swift` 6, `MarketKit.Swift` 3) +
    standalone Swift 6.3.3 runtime assertions.
  - *Android (`Wallet` & Android kits):* **95 suites, 788 tests, 0 failures** +
    `baseDebug`/`fdroidDebug` compilation + `app-base-debug.apk` built;
    `ethereum-kit-android` **43/43**, `bitcoin-kit-android` `dogecoinkit`
    **93/93** + `litecoinkit` **2/2**, and `market-kit-android` **20/20**.

## December 2026 — Cosmos Hub (GAIA / ATOM) support

Added full native Cosmos Hub (`cosmoshub-4`, `GAIA.ATOM`, 6 decimals) wallet
and THORChain v3 swap (buy & sell) support with cross-platform parity to
Android (`Wallet`), completing coverage of all 13 external THORChain chains
plus `THOR` and `XMR`.

- **Kit forks pinned:** `MarketKit.Swift` at
  `a91a596dd09930d3b3aa61b881d3734bb3d51247` (`BlockchainType.cosmos`,
  `ThwalletCosmosCatalog` with `decimals = 6`, `CoinSyncer.currentVersion = 5`)
  and `ThorChainKit.Swift` at `5d9bbc79ccd6916f549376d148d907d0a941094c`
  (`Network.Chain.cosmos`, `Network.cosmosMainnet` with SLIP-44 coin type `118`,
  HRP `cosmos`, pinned `chainId = "cosmoshub-4"`, `/cosmos.bank.v1beta1.MsgSend`
  + `AuthInfo.fee.amount`, 7 live-verified `cosmoshub-4` module-account guards,
  strict vesting `@type` allowlist & canonical unsigned decimal parsing,
  bounded `/feemarket/v1/gas_prices` `[1_500, 500_000]` uatom rejecting
  oversized fees to fall back to `5_000 uatom`, and `CosmosRestHistoryProvider`
  over `/cosmos/tx/v1beta1/txs` with HTTP 429 failover and Bech32 query safety).
- **App wiring & security hardening (`Wallet-iOS`):**
  `CosmosEndpointConfigurationProvider` (`PublicNode`, `Polkachu`, `Keplr`,
  `LavenderFive`), `cosmosKitManager` with held-token auto-enable suppressed on
  `.cosmos` (native ATOM only), `AccountType.cosmosAddress` persisted and backed
  up as `"cosmos_address"`, Mintscan explorer links, `ThorChainEndpointManager`
  `blockchainTypeId` backup scoping, `ThorChainSwapBroadcaster` exact base-unit
  fee pinning (`maxApprovedFee`) rejecting submit-time fee spikes before
  signing, strict canonical lowercase `cosmos1...` & `execution.chain`
  validation in `USwapThorChainFinalQuoteBuilder` (supporting both
  `thorchain_deposit` `cosmos_memo` and `.transfer` routes while rejecting
  `MsgDeposit` across every layer), and `SwapProviderResolver` gating `.cosmos`
  to `THORCHAIN` only (excluded from `MAYACHAIN` and `THORCHAIN_MEMOLESS`).
- **Verification:** `ThorChainKit.Swift` `swift build --target ThorChainKit` (0
  errors, 0 warnings) + 60/60 + 121/121 compiled/executed unit tests under
  Swift 6.3.3 (golden `"abandon ... about"` `m/44'/118'/0'/0/0` →
  `cosmos19rl4cm2hmr8afy4kldpxz3fka4jguq0auqdal4` matches Android);
  `Wallet-iOS` 47/47 `.swift` files `swiftc -parse` clean + real WalletCore
  files compiled and executed against real `MarketKit` and `ThorChainKit`
  modules under Swift 6.3.3. Full Xcode 26.4 build & `AppTests` (plus
  `refresh_package_resolved` if `originHash` requires refresh) await GitHub
  Actions CI after push.

### Open cross-platform items (historical)

- The native THORChain provider refuses a non-transparent ZEC destination on
  iOS (`validateDestination`). Android gained the equivalent guard on
  2026-11-15 (`BaseThorChainProvider.validateDestination`); this item closes
  once that change is pushed.
- The WalletConnect EVM parsing rules above are iOS rules inherited from
  Thwallet's earlier hardening; Android has not been compared rule by rule.
- ~~The native THORChain provider is offered only while the swap backend's
  provider list includes `THORCHAIN` unsuspended~~ — resolved in December 2026:
  active `THORCHAIN` swaps now route through TC Aggregator v3
  (`thorChainUSwapEntry`), and
  `MultiSwapProviderManager.effectiveProviderIds(records:)` follows
  `/v3/providers` consistently for all 13 providers (filtering `suspended: true`
  with no offline force-injection), matching Android.
