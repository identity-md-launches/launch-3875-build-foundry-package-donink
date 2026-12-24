# DONINK charity contracts for Hookit on Ink

DONINK is BananaLabs’ Foundry package for routing charity fees on Ink L2 (chain 57073).
Master Hook C calls a Hookit API v3 plugin that requests payment to a verified charity wallet or an X campaign receiver. The vault tracks donations, escrow and payouts.

**Review only. Do not use real funds.** No DONINK deployment or website ships here. Factory C builder launches are pending and the Ink swap test substitutes mock hook code. [REVIEW.md](REVIEW.md) is an earlier builder review. Independent review and a real launch test are outstanding.

- Direct recipients need to move PoolManager claims. An incompatible wallet can strand funds.
- The admin verifies identities off chain. The contracts do not exclude BananaLabs or ops from registered or bound wallets by address.
- A claim bound at or after sunset can compete with a fallback sweep once unlocked. The first successful payout sends the entire currency balance to its designated recipient.

## Build and test

From the repository root with Foundry (tested with Forge 1.9.0) and Solidity 0.8.26, run the following. The Solidity libraries are vendored. Install or cache that compiler before working offline. Leave RPC variables unset for local tests.

```sh
forge build
forge test
forge fmt --check
```

The local suite includes unit, fuzz, stateful invariant, script and wallet gas tests. Expect 14 fork skips without URLs. For optional fork coverage, use an Ink endpoint and, separately, set `MAINNET_RPC_URL` to an Ethereum archive endpoint before running the second command.

```sh
INK_RPC_URL=https://rpc-gel.inkonchain.com forge test --match-contract InkForkTest -vv
forge test --match-contract MainnetForkTest -vv
```

Ink uses latest unless `INK_FORK_BLOCK` is nonzero. Five tests cover dependency reads, a harness at Hook C, an impersonated registry admin, redemption and donations. Nine Ethereum tests use block 26,701,824 with mock Hookit contracts and real forked tokens and PoolManager. Neither suite launches through Factory C.

## Try a campaign locally

```sh
forge test --match-test test_e2e_xMode_usdg_swapToClaimWallet -vvvv
forge test --match-test test_directMode_claimsBecomeTokensThroughTheCampaignReceiver -vv
forge script script/DeployDonink.s.sol:DeployDonink
```

In the first trace, find two `CharityFeeRouted` amounts of 3,500,000 and 1,500,000. The mock USDG receiver forwards 5,000,000 base units. Look for one `Credited` and one `PaidOut` after simulated time advances. The second test exercises direct claim conversion. The last command rehearses deployment with local mocks in a fresh shell without DONINK overrides. No key or RPC is needed.

See the [function and error reference](docs/API.md), [accounting and security notes](docs/INVARIANTS.md), [Workshop checklist](docs/WORKSHOP_CHECKLIST.md) and [website integration guide](docs/FRONTEND.md).

## Package

| Contract | What it is |
| --- | --- |
| `src/DoninkCharityHook.sol` | The Hookit plugin Master hook C calls. Requests one capped PAY for positive availability. Adminless, immutable, no custody. |
| `src/DoninkCharityVault.sol` | Verified Charity Registry, one-shot plugin binding, direct campaigns and the X-profile claim escrow. |
| `src/DoninkXEscrowReceiver.sol` | The CREATE2 deposit address of one campaign. Redeems PoolManager claims and forwards everything to the vault. |
| `src/base/HookPluginBase.sol` | Plugin base: authentication, one-shot launch per (hook, poolId), exact-shape no-ops. |

## Ink integration addresses

These are target addresses for the team to verify before deployment. The Ledger is the intended nominee.

| Name | Address |
| --- | --- |
| ModuleRegistry | `0x91f1622D49a09Ce2904E8f98650393eB3dAA2470` |
| Master hook C | `0x4b533C432516FC1Be4b0bAEFe6BFF0942AD87FfF` |
| Factory C | `0x145c3F3560c23fDA93eA79f2EfeB7f33D8A9Ff3e` |
| PoolManager (Uniswap v4) | `0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32` |
| Factory v3 | `0x8098eD381d8145682618Eb2de779dB0d06d4050a` |
| USDG (6 decimals) | `0xe343167631d89B6Ffc58B88d6b7fB0228795491D` |
| $DONINK | `0x3a1C386C736e640f85D72A384C52A006Bd3b3Bb8` |
| BananaLabs Ledger (registry admin) | `0x506AEC168001d147af25844cCa71d53ca8235C52` |

## How the money moves

The approved fee model below depends on Hookit configuration. Confirm it before launch. DONINK implements the plugin call and vault flows. It has no ops or champion split.

```
swap on a Hookit pool
  └─ Master hook C takes the 1% base fee and splits it (Hookit's side):
       0.35% of volume  charity share  ─► this plugin's slot (ctx.available)
       0.35% of volume  BananaLabs     ─► paid by Hookit, outside these contracts
       0.30% of volume  Hookit
  └─ hook C calls DoninkCharityHook.afterSwapPlugin(ctx)
       returns one intent: PAY(target, min(ctx.available, 2^128 - 1)) if positive
  └─ hook C settles PAY itself: PoolManager ERC-6909 claims of the quote currency move to `target`

direct mode: target = the campaign's verified charity wallet
X mode:      target = the campaign's DoninkXEscrowReceiver
               └─ anyone: vault.forward(campaignId, currency, true)   claims redeemed, campaign credited
               └─ anyone: vault.withdraw(...)         to the bound claim wallet, 48 h after the bind
               └─ anyone: vault.sweepToFallback(...)  to the pre-named 501(c)(3)/DAF, from sunset without a pre-sunset bind
```

The plugin has no custody or recovery path. Never transfer tokens to it. How much reaches its slot is decided by Hookit's fee split and the
slot's `potBps` at launch; the plugin requests the full amount up to the uint128 cap. Any excess lies outside the intent.

## DoninkCharityHook

Declaration (constants on the contract, repeated in the Workshop manifest):

| Field | Value |
| --- | --- |
| `hookitPluginApi()` | 3 |
| caps | `CAP_AFTER_SWAP \| CAP_PAY` = `0x10001` |
| hookApiMask | 2 |
| maxSurchargeBps | 0 (no surcharge) |
| launch gas (point 0) | 400,000 declared |
| afterSwap gas (point 8) | 100,000 declared |
| max intents at point 8 | 1 |
| custody | none |

Launch init data is `abi.encode(LaunchConfig)`, exactly 96 bytes:

```solidity
struct LaunchConfig { uint8 mode; uint256 campaignId; address payee; }   // mode 1 direct, 2 X
```

`onLaunch` authenticates first (registered hook, `key.hooks == msg.sender`, `poolId == keccak256(abi.encode(key))`,
once per (hook, poolId)), then rejects: a wrong length, a mode other than 1 or 2, a zero payee, the hook, the plugin
or the vault as payee, a slot without both capabilities, a vault not bound to this plugin, an unknown campaign, a mode
that is not the campaign's, a direct campaign whose charity is not verified, a payee that is not the campaign's route
(the verified wallet, or the campaign's own receiver), and a payee without code.

`afterSwapPlugin` authenticates, then returns `(0, [PAY(target, min(ctx.available, 2^128 - 1))])`, or `(0, [])` when the allotment is
zero. It makes no external call, has no loop and has no further explicit revert for well-formed calls with sufficient gas. For positive amounts it emits `CharityFeeRouted(hook,
poolId, charityId, quote, target, amount)` and keeps per-pool lifetime counters (`poolStats`). Every other post-launch pool callback is
an authenticated no-op with the exact return shape. `predecessor()` is zero; `migrate` accepts only the ModuleRegistry
and changes nothing.

A pool's target is fixed at launch. Nobody, including the registry admin, can re-point a launched pool.

## DoninkCharityVault

**Registry.** `registerCharity(charityId, wallet, fallbackEligible, metadataHash)`, `revokeCharity`,
`setFallbackEligible`. A charity's wallet is fixed at registration and revocation is final: a new wallet is a new id.
Suggested id: `keccak256("EIN:23-2090486")`. The registry admin changes hands in two steps
(`transferRegistryAdmin`, `acceptRegistryAdmin`).

**Campaigns.** Anyone can open one; each gets its own CREATE2 receiver (`predictReceiver(id)` gives the address in
advance) and its own balances.

- `openDirectCampaign(charityId)`: the payee is the charity's registered wallet, fixed at opening.
  `disburse(campaignId, currency)` is permissionless, pays the whole balance to that wallet and stores a payout
  record. Proposed first campaign (no ID reserved), The Aark Wildlife Rehabilitation and Education Center Inc., EIN 23-2090486, using a wallet to be confirmed by Endaoment.
- `openXCampaign(xUserId, fallbackCharityId, sunsetDays)`: a claim escrow for the X profile with that numeric id,
  keyed by `keccak256(abi.encodePacked(xUserId))` (`xUserId` as a uint256). `sunsetDays` is 90 to 180, zero meaning
  90. The fallback must be verified and fallback-eligible. Fallback wallet and sunset are fixed at opening.

**Claim flow (X).** The registry admin records the verified charity's Ink claim wallet with
`bindClaimWallet(xUserId, wallet)`. Withdrawals open 48 hours later. Until then the admin can `cancelPendingBind`
(hijack protection); after that the bind is final and nobody can change it. `withdraw(campaignId, currency)` is
permissionless and pays only the bound wallet.

**Sunset (X).** From the campaign's sunset on, `sweepToFallback(campaignId, currency)` is permissionless and pays an
unclaimed campaign's balance to the fallback wallet named at opening. A claim wallet bound before the sunset keeps the
campaign out of the sweep; one bound at or after the sunset does not, so a late bind cannot stall it.

**Money in.** `donate(campaignId, token, amount)` and `donateNative(campaignId)` for donors;
`forward(campaignId, currency, redeemClaims)` for what a receiver holds. Credits are balance differences, so a
fee-on-transfer token is credited net. Plain ETH sent to the vault is refused; plain ETH sent to a receiver is fine.

**Pause.** `setIntakePaused(true)` stops opening campaigns and `donate` / `donateNative`. It never blocks `forward`,
`disburse`, `withdraw` or `sweepToFallback`.

**Surplus.** Tokens sent straight to the vault, or forced ETH, belong to no campaign. The admin can credit that
surplus, and only that surplus, to a campaign with `creditSurplus`. It cannot touch a credited balance.

## Roles and trust

| Who | Can | Cannot |
| --- | --- | --- |
| Registry admin (Ledger after acceptance) | register and revoke charities, set fallback eligibility, bind the plugin once, record a claim wallet (48 h timelock), cancel a pending bind, pause intake, credit unattributed surplus | use a privileged withdrawal or change a registered wallet, a campaign's payee, fallback or sunset, a final claim bind, or a launched pool's target |
| Anyone | open campaigns, select an eligible fallback at opening, donate, forward, disburse, withdraw, sweep | supply an arbitrary recipient at payout |
| The plugin | read the vault route at launch | spend vault balances by special authority |

The registry admin verifies charity identity, X ownership and wallet control off chain. Monitor `ClaimWalletBound` during the 48-hour challenge window. Only the current admin can cancel an incorrect bind.

## Differences from the brief and integration limits

1. **PAY delivers ERC-6909 claims.** The [builder review](REVIEW.md) describes Hook C settling via `poolManager.transfer(to, quote.toId(), amount)`. The receiver redeems claims through unlock, burn and take before forwarding. The Ink fork suite tests redemption separately from swap routing.
2. **Direct wallets must handle claims.** Confirm the charity can move claims before launch. To convert them into tokens, the wallet can transfer its claims to the campaign receiver. Anyone can then call `forward` with redemption enabled followed by `disburse`. Both campaign kinds deploy a receiver at opening.
3. **Two callback shapes differ.** The [bundled interface](src/interfaces/IHookPlugin.sol) uses five static words (160 bytes) for `beforeSwapPlugin`. The appendix specifies four. Both liquidity-after callbacks return zero and empty intents (96 bytes) where the appendix requests zero bytes. Confirm compatibility with Hookit. Only after-swap is subscribed after launch. The repository supplies its own `HookPluginBase`.
4. **Revocation has limited scope.** It blocks new direct campaigns, direct launches and voluntary direct donations for that ID, plus new fallback selections. Existing X campaigns, forwarding, payouts and launched routes continue.
5. **Hookit controls the fee split.** The plugin cannot enforce the 0.35% share. It requests the slot allotment up to the uint128 limit. Confirm the base split, rounding and `potBps` with Hookit.
6. **Recipient restrictions depend on review.** Registry and claim wallet validation excludes only zero and the vault. The admin must independently exclude ops, BananaLabs and unrelated contracts. The [security notes](docs/INVARIANTS.md) explain the late-bind race and asset risks.

## Deployment

Run the four deployment transactions in Forge's local EVM from a fresh shell. This dry run needs neither an RPC nor
a private key.

```sh
forge script script/DeployDonink.s.sol:DeployDonink
```

The script creates the vault with the deployer as its first admin, creates the hook with that vault, binds the hook,
then nominates the Ledger with `transferRegistryAdmin`. It checks both pointers, the external dependencies and the
pending admin. Forge prints the vault address, hook address, hook codehash and nominee. The simulation state expires
when the command exits.

### Parameters

Set `DONINK_CHAIN_ID` explicitly to select a network deployment. The script compares it with the EVM chain ID before
reading the key. Ink has a checked-in profile. Other network deployments require all three address overrides.
The public profile and local defaults are in [DoninkDefaults.sol](script/config/DoninkDefaults.sol).

| Input | Default for the local dry run | Network deployment or manifest |
| --- | --- | --- |
| `DONINK_CHAIN_ID` | Unset selects the dry-run profile on chain 31337 | Required for deployment. Set to `57073` for Ink. |
| `DONINK_MODULE_REGISTRY` | A fresh local ModuleRegistry pointing to a local HookRegistry | Ink defaults to `0x91f1622D49a09Ce2904E8f98650393eB3dAA2470`. Both registries must have code. |
| `DONINK_POOL_MANAGER` | A fresh local PoolManager mock | Ink defaults to `0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32`. The address must have code. |
| `DONINK_LEDGER` | The BananaLabs Ledger | Ink defaults to `0x506AEC168001d147af25844cCa71d53ca8235C52`. This address accepts the registry admin role. |
| `DEPLOYER_PRIVATE_KEY` | Unused. Forge supplies the simulated sender, configurable with `--sender`. | Required for an explicit deployment target. The script reads the key from this variable. Its account must hold enough native currency for the four transactions. |
| `INK_RPC_URL` | Unset | RPC passed to Forge with `--rpc-url`. The operator commands below use the Ink public endpoint. |
| `DONINK_HOOK` | The deployment prints the simulated address. Manifest tests pass the instance directly. | Required by the standalone manifest script. Use the deployed plugin address on the selected RPC. |
| `DONINK_MAX_POT_BPS` | `10000` | Optional Workshop ceiling in basis points, from 0 to 10000. The launch sets the actual slot share. |

The script sends zero ETH with each transaction. The hook supplies its API, capabilities, surcharge, gas and intent
limits to the manifest. Deployment has no fee or campaign parameters.

### Ink dry run and operator broadcast

In Bash, set the target and RPC, then enter the funded deployer's 0x-prefixed key at the hidden prompt.

```bash
export DONINK_CHAIN_ID=57073
export INK_RPC_URL=https://rpc-gel.inkonchain.com
read -rsp 'Deployer private key: ' DEPLOYER_PRIVATE_KEY
echo
export DEPLOYER_PRIVATE_KEY
```

Simulate against Ink and review the sender, constructor arguments, plugin binding and Ledger nomination.

```sh
forge script script/DeployDonink.s.sol:DeployDonink --rpc-url "$INK_RPC_URL" -vvvv
```

For the team's authorized deployment, the following command broadcasts and waits for each confirmation in order.

```sh
forge script script/DeployDonink.s.sol:DeployDonink --rpc-url "$INK_RPC_URL" --slow --broadcast
unset DEPLOYER_PRIVATE_KEY
```

Use the confirmed creation receipts for the deployed addresses. If the run stops after a confirmation, inspect
the receipts and use Forge's `--resume` with the same broadcast settings to continue the recorded transaction list.
Verify both contracts on the [Ink explorer](https://explorer.inkonchain.com). Use constructor arguments
`(deployer, poolManager)` for the vault and `(moduleRegistry, vault)` for the plugin.

### After deployment

| Step | Who | Call |
| --- | --- | --- |
| Accept the registry admin | Ledger `0x506A…5C52` | `vault.acceptRegistryAdmin()`. Until then the deployer is still admin. |
| Register charities | Ledger | `vault.registerCharity(id, wallet, fallbackEligible, metadataHash)`: Aark with the wallet Endaoment gives; Endaoment's DAF wallet with `fallbackEligible = true`. |
| Generate the Workshop manifest | anyone | see below |
| Submit the plugin to Hookit | BananaLabs | [docs/WORKSHOP_CHECKLIST.md](docs/WORKSHOP_CHECKLIST.md) |
| Open campaigns | anyone | `openDirectCampaign` / `openXCampaign` |
| Record a claim wallet | Ledger | `vault.bindClaimWallet(xUserId, wallet)`, after verifying the X profile |

## Workshop manifest

Use the RPC for the confirmed deployment and the hook address from its creation receipt. This read-only script
checks the vault's binding and reads the runtime codehashes from that chain. The shell uses `jq` to save the JSON
object from Forge's output.

```bash
read -rp 'Deployed DONINK plugin address: ' DONINK_HOOK
export DONINK_HOOK
set -o pipefail
forge script script/WorkshopManifest.s.sol:WorkshopManifest --rpc-url "$INK_RPC_URL" --json \
  | jq -e '.logs[0] | fromjson' > workshop-manifest.json
```

The manifest includes the chain ID, plugin and vault addresses and hashes, ModuleRegistry, plugin API, caps, hook API
mask, pot ceiling, surcharge, compatibility fields, custody, gas limits, intent limits and packed limits word.
Compare `.codehash` with `cast codehash "$DONINK_HOOK" --rpc-url "$INK_RPC_URL"` before submission. For an offline
check of the same fields against a freshly bound hook, run `forge test --match-contract ScriptsTest`.

## Limits

- Rebasing tokens are not supported: balances are tracked as amounts.
- A wallet that refuses ETH, or is blocked by a token, makes that one payout revert. The balance stays credited and
  nothing else is affected. Check that a wallet can receive before registering or binding it.
- A token that charges a fee on outgoing transfers pays the recipient less than the recorded amount.
- X user ids are numbers, not handles. The key is `keccak256` of the id as a 32-byte big-endian word.

## Third-party code

`lib/forge-std` (MIT or Apache-2.0) and ten files of `lib/v4-core` (MIT, the types and interfaces `PoolKey` needs).
`src/interfaces/IHookPlugin.sol` is Hookit's (MIT), from the verified source of hook C.
