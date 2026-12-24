# DONINK function and error reference

Use the [compiler ABIs](abi/) for parameter types, tuple order and custom errors. This covers the deployable contracts, inherited callbacks and operator scripts. Mocks and test harnesses are test fixtures. There are no web routes in this repository.

Anyone may read the getters below. Unless specified, reads have no business-rule reverts and unset mappings return zero fields. Any call can fail on malformed ABI data or insufficient gas. Only the two receive handlers and vault `donateNative` accept value. Unknown selectors revert on all three contracts. Constructors are unrestricted at creation.

## DoninkCharityVault

`constructor(registryAdmin_, poolManager_)` sets the first admin and permanent PoolManager. Either zero address gives `ZeroAddress`. The constructor does not verify manager code.

### Registry and binding

Only `registryAdmin()` can make these changes except for acceptance. Other callers get `NotRegistryAdmin`. A verified ID is registered and unrevoked. A valid wallet here excludes only zero and the vault itself (`InvalidWallet`).

| Function | Effect and rejection conditions |
| --- | --- |
| `transferRegistryAdmin(newAdmin)` | Replaces the nominee immediately. Zero cancels the nomination. The current admin retains authority. |
| `acceptRegistryAdmin()` | Only `pendingRegistryAdmin()` can take over and clear the nomination. Others get `NotPendingRegistryAdmin`. |
| `registerCharity(charityId,wallet,fallbackEligible,metadataHash)` | Sets a permanent valid wallet, evidence hash and eligibility. Rejects zero ID and any reused ID, even revoked. Evidence and wallet control are checked off chain. |
| `revokeCharity(charityId)` | Permanently revokes a verified ID and clears eligibility. Unknown or revoked gives `CharityNotVerified`. |
| `setFallbackEligible(charityId,eligible)` | Changes future fallback eligibility. Same verification check as revocation. |
| `bindPlugin(plugin_)` | Once only. Rejects zero, missing code, a failed `vault()` read or a pointer to another vault. Verify the code independently. |
| `setIntakePaused(paused)` | Sets the flag even if unchanged. Only opening and voluntary donations check it. |
| `bindClaimWallet(xUserId,wallet)` | Starts a 48-hour lock for a valid wallet across all campaigns of this profile. Rejects zero user ID and an existing pending or final bind. Requires neither an open campaign nor a registry entry. |
| `cancelPendingBind(xUserId)` | Deletes a pending bind. Missing gives `NoClaimBound`, at or after unlock gives `ClaimIsFinal`. Rebinding restarts the full delay. |
| `creditSurplus(id,currency)` | Assigns all unallocated holdings of one currency to an existing campaign and returns the amount. Zero surplus gives `NothingReceived`. See balance read failures below. Works during pause and after revocation. |

### Campaigns and transfers

Anyone can call each function in this table except the restricted ETH handler. All listed functions except `receive`, plus `creditSurplus`, share a guard (`Reentrancy`). Writes taking an existing campaign ID reject unknown IDs with `UnknownCampaign`. Opening and donating during pause give `IntakePaused`. Opening deploys a new receiver via CREATE2 and returns the sequential ID and receiver. Failed creation rolls back opening.

| Function | Effect and rejection conditions |
| --- | --- |
| `openDirectCampaign(charityId)` | Fixes the verified charity wallet as payee. Unverified gives `CharityNotVerified`. A wallet without code can receive vault payments but fails plugin launch. |
| `openXCampaign(xUserId,fallbackCharityId,sunsetDays)` | Fixes a verified, eligible fallback and deadline. Rejects zero user ID, unverified or ineligible fallback and days outside 90–180 except zero (default 90). Repeated profiles are allowed. |
| `donate(id,token,amount)` | Pulls tokens from caller under allowance. Zero token gives `UseDonateNative`. Returns the positive vault balance increase. |
| `donateNative(id)` | Credits exactly the ETH sent. Both donation methods reject revoked direct charities and zero receipts (`NothingReceived`). X donations have no sunset cutoff. |
| `receive()` | Accepts plain ETH only from a known receiver while the guard is entered, normally during forwarding. Otherwise `UnexpectedNative`. |
| `forward(id,currency,redeemClaims)` | Calls receiver `flush` and returns the vault balance increase. Empty forwards succeed and log zero. Receiver or balance failures revert the call. |
| `disburse(id,currency)` | Direct only. Sends to the original payee even after revocation. |
| `withdraw(id,currency)` | X only. Sends to the bound wallet. Missing bind gives `NoClaimBound`, early withdrawal gives `ClaimTimelocked(unlockAt)`. No sunset check. |
| `sweepToFallback(id,currency)` | X only. Sends to the original fallback. Rejects before sunset or while a pre-sunset bind exists, including a pending one. |

All three payouts reject the wrong campaign kind (`WrongCampaignKind`) and zero balance (`NothingToPay`). They return the full amount debited in that currency. A failed transfer rolls back the record and debit.

**Transfer errors.** A token needs code (`TokenHasNoCode`) and a successful balance query returning at least one word when measured. Transfers accept empty return data or a decoded true. Reverts, short nonempty returns or false give `TokenCallFailed`, including insufficient allowance or balance. Invalid boolean encoding can fail ABI decoding. ETH refusal gives `NativeTransferFailed`. Negative measured differences panic on subtraction.

### Vault reads

| Functions | Meaning and exceptions |
| --- | --- |
| `poolManager()`, `plugin()`, `registryAdmin()`, `pendingRegistryAdmin()`, `intakePaused()` | Redemption dependency, binding, current admin, nominee and intake flag. |
| `charity(id)`, `isVerifiedCharity(id)` | Registry record and current verification status. |
| `xKeyOf(xUserId)`, `claimOf(xKey)` | Hash a uint256 (even zero) and fetch the profile bind. |
| `campaignCount()`, `campaign(id)`, `campaignOfReceiver(receiver)` | Last assigned ID, campaign record and reverse lookup. Unknown kind or ID is zero. |
| `campaignRoute(id)` | Returns kind, subject, target, active. Unknown returns zeros and false. Direct activity follows verification. Existing X routes always return active. |
| `predictReceiver(id)` | Computes the address for any ID. No reservation or existence check. |
| `isWithdrawable(id)`, `isSweepable(id)` | X time and binding checks only. Both false for other kinds. Both can be true for late binds. |
| `balanceOf(id,currency)`, `totalCredited(id,currency)`, `totalPaidOut(id,currency)` | Outstanding, cumulative inflow and cumulative debit. |
| `totalLiabilities(currency)`, `unattributedSurplus(currency)` | Total owed and holdings less owed. Surplus can fail on token balance reads or underflow if holdings fall below liabilities. |
| `payoutCount(id)`, `payoutAt(id,index)` | Campaign history across currencies. Zero-based index at or above count panics, including for unknown IDs. |
| `KIND_DIRECT()`, `KIND_X()`, `NATIVE()` | 1, 2 and the zero address for ETH. |
| `CLAIM_TIMELOCK()`, `MIN_SUNSET_DAYS()`, `MAX_SUNSET_DAYS()`, `DEFAULT_SUNSET_DAYS()` | 172800 seconds, then 90, 180 and 90 days. |
| `SOURCE_DONATION()`, `SOURCE_RECEIVER()`, `SOURCE_SURPLUS()` | Credit codes 1, 2, 3. |
| `PAYOUT_DIRECT()`, `PAYOUT_CLAIM()`, `PAYOUT_FALLBACK()` | Payout codes 1, 2, 3. |

## DoninkXEscrowReceiver

- `constructor(poolManager_,campaignId_)` records the creator as vault without input checks. Read `vault()`, `poolManager()` and `campaignId()` and confirm the vault’s reverse mapping. Anyone can create an unrelated instance.
- `receive()` accepts ETH from anyone. It creates no credit until forwarding.
- `flush(currency,redeemClaims)` is vault-only (`NotVault`). True queries claims and unlocks the manager for a positive balance. Nonempty unlock output gives `UnexpectedUnlockResult`. False skips the manager. Both send all underlying funds of that currency to the vault and return the claim amount redeemed. Manager errors (including nested unlock) and transfer errors revert.
- `unlockCallback(data)` is PoolManager-only (`NotPoolManager`). It decodes `(address currency,uint256 amount)`, burns receiver claims, takes underlying to the receiver and returns empty bytes. Bad data or failed manager calls revert.

## DoninkCharityHook and HookPluginBase

`constructor(moduleRegistry_,vault_)` rejects zero pointers (`ZeroModuleRegistry`, `ZeroVault`). Both are immutable. Plain ETH reverts.

- `onLaunch(ctx,initData)` requires a registered caller (`NotRegisteredHook`), matching key hook (`HookMismatch`), matching key hash (`PoolIdMismatch`) and unused pair (`AlreadyLaunched`). External registry or vault reads may revert. The [launch encoding](WORKSHOP_CHECKLIST.md#launch-init-data) must decode cleanly in 96 bytes. Rejects missing capabilities, bad mode, zero payee, caller/plugin/vault payees, missing vault binding, unknown campaign, wrong kind, inactive charity, mismatched target or no payee code. Success fixes the route and returns empty custody. Failure leaves the pair unused.
- Every [callback at points 1–10](WORKSHOP_CHECKLIST.md#return-shapes) requires a launched `(msg.sender,ctx.poolId)` or reverts `NotLaunched`. The table names each callback and its exact output. Only `afterSwapPlugin` changes state. It returns zero rebate and for positive availability counts and emits one PAY capped at uint128 maximum. No further registry check or transfer occurs.
- `migrate(bytes)` ignores data and changes nothing. Only the ModuleRegistry may call it (`NotModuleRegistry`).

| Public reads | Meaning |
| --- | --- |
| `moduleRegistry()`, `vault()`, `hookitPluginApi()`, `predecessor()` | Dependencies, API 3 and zero predecessor. |
| `isLaunched(hook,poolId)`, `poolConfig(hook,poolId)`, `poolStats(hook,poolId)` | Launch flag, fixed route, cumulative intent amount and positive swap count. |
| `MODE_DIRECT()`, `MODE_X()`, `CAPS()`, `HOOK_API_MASK()`, `MAX_SURCHARGE_BPS()` | 1, 2, 65537, 2 and 0. |
| `LAUNCH_GAS()`, `AFTER_SWAP_GAS()`, `MAX_INTENTS_AFTER_SWAP()` | 400000, 100000 and 1. |
| `declaredLimits()`, `limitsWord()` | Launch gas plus gas and intent arrays. Packed word contains only the arrays, ten 20-bit gas fields then four 4-bit counts from least significant bit upward. |

## Forge scripts

These are operator helpers with no caller role. Run in Forge using the [README parameters](../README.md#parameters). Missing required or malformed environment inputs fail parsing.

- `DeployDonink.LOCAL_CHAIN_ID()`, `INK_CHAIN_ID()`, `INK_MODULE_REGISTRY()`, `INK_POOL_MANAGER()`, `LEDGER_REGISTRY_ADMIN()` expose the local and Ink defaults. `inkConfig(deployer)` combines the supplied address with Ink defaults without validation.
- `DeployDonink.run()` selects the profile and sender, then returns vault and plugin. Mismatched chain gives `WrongChain`. Implicit local mode outside a dry run gives `TargetChainRequired`. Explicit targets require a valid deployer key.
- `DeployDonink.deploy(cfg)` performs creation, binding and nomination. Missing registry, hook registry or manager code, zero deployer or zero nominee gives `BadConfig`. Registry reads may fail. The effective sender must be the configured first admin for binding. Failed pointer, role or API checks give `PostDeployCheckFailed`.
- `WorkshopManifest.PROPOSED_MAX_POT_BPS()` returns 10000. `build(hook)` uses that ceiling. `build(hook,maxPotBps)` accepts up to 10000. Both return JSON. Excess gives `InvalidMaxPotBps`, absent plugin code gives `HookHasNoCode`, missing vault code or inconsistent binding gives `HookNotBound`. Incompatible getters can revert.
- `WorkshopManifest.run()` reads the plugin and optional ceiling, builds, logs and returns JSON with the same failures. It reports the connected chain without enforcing Ink.
