# DONINK charity contracts for Hookit on Ink

Foundry package for DONINK, BananaLabs' charity platform on Ink L2 (chain 57073). Two contracts for the Hookit
Plugin SDK (plugin API v3), with tests, scripts and docs. Nothing here is deployed: the team deploys on Ink.

| Contract | What it is |
| --- | --- |
| `src/DoninkCharityHook.sol` | The Hookit plugin Master hook C calls. Pays the whole charity share by one PAY intent. Adminless, immutable, holds no funds. |
| `src/DoninkCharityVault.sol` | Verified Charity Registry, one-shot plugin binding, direct campaigns and the X-profile claim escrow. |
| `src/DoninkXEscrowReceiver.sol` | The CREATE2 deposit address of one campaign. Redeems PoolManager claims and forwards everything to the vault. |
| `src/base/HookPluginBase.sol` | Plugin base: authentication, one-shot launch per (hook, poolId), exact-shape no-ops. |

Further reading: [docs/INVARIANTS.md](docs/INVARIANTS.md), [docs/WORKSHOP_CHECKLIST.md](docs/WORKSHOP_CHECKLIST.md),
[docs/FRONTEND.md](docs/FRONTEND.md), [REVIEW.md](REVIEW.md).

## Status

- The offline suite covers deployment, manifest generation, vault and plugin behavior, fuzz cases and invariants.
  Five Ink fork tests use `INK_RPC_URL` and nine Ethereum fork tests use `MAINNET_RPC_URL` when configured.
- The fork tests were run against live Ink state through `https://rpc-gel.inkonchain.com` and passed, including the
  live ModuleRegistry accepting this plugin's declaration and the receiver redeeming real USDG and ETH claims on the
  live PoolManager.
- Factory C builder-hook launches are not enabled on Hookit yet, so no real pool has run this plugin. The package is
  review-ready, not production-proven. It has not had an independent audit: see [REVIEW.md](REVIEW.md).

## Live Ink addresses used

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

All have code on Ink except the Ledger, which is an account. `src/interfaces/IHookPlugin.sol` is the verified source
of the interface compiled into the live hook C (Sourcify, chain 57073), copied unchanged.

## How the money moves

```
swap on a Hookit pool
  └─ Master hook C takes the 1% base fee and splits it (Hookit's side):
       0.35% of volume  charity share  ─► this plugin's slot (ctx.available)
       0.35% of volume  BananaLabs     ─► paid by Hookit, outside these contracts
       0.30% of volume  Hookit
  └─ hook C calls DoninkCharityHook.afterSwapPlugin(ctx)
       returns one intent: PAY(target, ctx.available)       100%, no split, no rebate
  └─ hook C settles PAY itself: PoolManager ERC-6909 claims of the quote currency move to `target`

direct mode: target = the campaign's verified charity wallet
X mode:      target = the campaign's DoninkXEscrowReceiver
               └─ anyone: vault.forward(campaignId, currency, true)   claims redeemed, campaign credited
               └─ anyone: vault.withdraw(...)         to the bound claim wallet, 48 h after the bind
               └─ anyone: vault.sweepToFallback(...)  to the pre-named 501(c)(3)/DAF, after the sunset, if unclaimed
```

The plugin never holds, forwards or splits funds. How much reaches its slot is decided by Hookit's fee split and the
slot's `potBps` at launch; the plugin pays out all of it.

## DoninkCharityHook

Declaration (constants on the contract, repeated in the Workshop manifest):

| Field | Value |
| --- | --- |
| `hookitPluginApi()` | 3 |
| caps | `CAP_AFTER_SWAP \| CAP_PAY` = `0x10001` |
| hookApiMask | 2 |
| maxSurchargeBps | 0 (no surcharge) |
| launch gas (point 0) | 400,000 declared; 145,173 measured, all storage cold |
| afterSwap gas (point 8) | 100,000 declared; 33,074 measured on a pool's first swap, 15,991 after |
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

`afterSwapPlugin` authenticates, then returns `(0, [PAY(target, ctx.available)])`, or `(0, [])` when the allotment is
zero. It makes no external call, has no loop and cannot revert for a launched pool. It emits `CharityFeeRouted(hook,
poolId, charityId, quote, target, amount)` and keeps per-pool lifetime counters (`poolStats`). Every other callback is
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
  record. Example: Campaign #1, The Aark Wildlife Rehabilitation and Education Center Inc., EIN 23-2090486, with the
  wallet Endaoment gives for it.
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
| Registry admin (the Ledger) | register and revoke charities, set fallback eligibility, bind the plugin once, record a claim wallet (48 h timelock), cancel a pending bind, pause intake, credit unattributed surplus | withdraw, redirect or seize any credited balance; change a registered wallet, a campaign's payee, fallback or sunset, a final claim bind, or a launched pool's target |
| Anyone | open campaigns, donate, forward, disburse, withdraw, sweep | choose where a payout goes |
| The plugin | nothing in the vault | — |

What you trust the registry admin for: that the charities it registers are real, and that the claim wallet it records
for an X profile is that charity's. A wrong bind is public for 48 hours (`ClaimWalletBound`) before any money can
move, and only the admin can cancel it, so a compromised admin key is the main risk. Use the Ledger.

## Things that differ from the brief, or that you should know

1. **PAY is settled as ERC-6909 claims.** The verified hook C source settles a PAY intent with
   `poolManager.transfer(to, quote.toId(), amount)`: the target receives PoolManager claims, not USDG or ETH. The
   receiver therefore redeems its claims (unlock, burn, take) before forwarding. This was run against the live
   PoolManager in the fork tests.
2. **Direct mode needs a wallet that can use claims.** In direct mode the claims land on the charity wallet itself,
   as the brief asks. A Safe can move them (`PoolManager.transfer`); a wallet that cannot will hold claims it cannot
   spend. To turn them into tokens without trusting anyone, a wallet can transfer its claims to its direct campaign's
   receiver and call `forward` then `disburse`. Confirm with the charity, or Endaoment, before launching a
   direct-mode pool. If in doubt use X mode.
3. **`beforeSwapPlugin` returns five words, not four.** The brief describes a struct of four static words; the live
   interface's `BeforeSwapResult` has five fields and says "exactly 160 bytes". This package follows the live
   interface. The plugin does not declare `CAP_BEFORE_SWAP`, so hook C never calls it either way.
4. **Every campaign has a receiver**, direct ones too. It costs nothing extra and gives item 2 its way out.
5. **Revocation does not reach back.** Revoking a charity stops new campaigns, new launches and new donations for it.
   Balances already credited still go to the addresses fixed when their campaigns opened, and launched pools keep
   paying their target. That is what "no admin function may redirect funds" costs.
6. **The fee split is Hookit's.** The plugin cannot enforce 0.35%: it pays out what its slot is allotted. The slot's
   `potBps` and Hookit's base split have to be set so that 0.35% of volume reaches it.
7. **`HookPluginBase` is written here.** The SDK's base contract is not public; this one follows the brief's rules.

## Build and test

Everything needed is in the repository; no network is used.

```sh
forge build
forge test
forge fmt --check
```

Fork tests (Ink, live state; `INK_FORK_BLOCK` optionally pins a block):

```sh
INK_RPC_URL=https://rpc-gel.inkonchain.com forge test --match-contract InkForkTest -vv
```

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
