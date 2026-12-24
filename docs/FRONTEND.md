# Frontend guide for the DONINK website

Chain: Ink, id 57073, RPC `https://rpc-gel.inkonchain.com`, explorer `https://explorer.inkonchain.com`.

ABIs: `docs/abi/DoninkCharityHook.json`, `docs/abi/DoninkCharityVault.json`, `docs/abi/DoninkXEscrowReceiver.json`,
`docs/abi/IHookPlugin.json`. They are the compiler's output for the sources in this repository; regenerate with
`forge inspect <Contract> abi --json`.

The plugin and vault addresses exist after deployment. Read them from your deployment record, never hard-code a
guess. Fixed Ink addresses: PoolManager `0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32`, hook C
`0x4b533C432516FC1Be4b0bAEFe6BFF0942AD87FfF`, USDG `0xe343167631d89B6Ffc58B88d6b7fB0228795491D` (6 decimals),
$DONINK `0x3a1C386C736e640f85D72A384C52A006Bd3b3Bb8`. Native ETH is the zero address everywhere.

## Keys

```ts
import { keccak256, toHex, encodeAbiParameters, stringToBytes } from "viem";

// X profile key: keccak256(abi.encodePacked(uint256 xUserId)). The id is the numeric X user id, not the handle.
const xKey = keccak256(toHex(1234567890123456789n, { size: 32 }));
// 0x7f79a8647b9e09ad97765c38e78ea29f92eebd7e906fb39283f9068751537b7f  (same as vault.xKeyOf(id))

// Charity id: any bytes32 the registry admin chose. Suggested convention:
const aarkId = keccak256(stringToBytes("EIN:23-2090486"));
// 0x84344459b0fcb283308c8fcfb1462f48357167f0d78d87736cffdd88496aa430

// Pool launch init data for the plugin's slot: mode 1 direct, 2 X
const initData = encodeAbiParameters(
  [{ type: "uint8" }, { type: "uint256" }, { type: "address" }],
  [2, campaignId, receiver],
);
```

A pool id is `keccak256(abi.encode(PoolKey))`; pools are addressed as `(hook, poolId)` with hook = hook C.

## Events

Plugin (`DoninkCharityHook`):

| Event | topic0 |
| --- | --- |
| `CharityPoolConfigured(address indexed hook, bytes32 indexed poolId, bytes32 indexed charityId, uint8 mode, uint256 campaignId, address quote, address token, address target)` | `0x6cec9963f28489d6ff1a43ff64ff45027367e883d91cea3450a2409f129eced7` |
| `CharityFeeRouted(address indexed hook, bytes32 indexed poolId, bytes32 indexed charityId, address quote, address target, uint256 amount)` | `0xd945106f47e4f9fc2fb494e7813c68512bb02aa3670e188fe1137a3e6707a61c` |

`charityId` is the registry's charity id in direct mode and the X profile key in X mode. `amount` is in the quote
currency's smallest unit. `CharityFeeRouted` is emitted once per swap that routed a non-zero fee.

Vault (`DoninkCharityVault`):

| Event | topic0 |
| --- | --- |
| `CharityRegistered(bytes32 indexed charityId, address indexed wallet, bool fallbackEligible, bytes32 metadataHash)` | `0xfb911a8b9f079025fa91fd46addfd25c06296625c588a200c787f2abac1b0800` |
| `CharityRevoked(bytes32 indexed charityId)` | `0x9e368d066c10419dd4e652adb11daa0330704c7f9437e79a732c716b590cf0ef` |
| `FallbackEligibilitySet(bytes32 indexed charityId, bool eligible)` | `0x9840e4a6add8fd559bbed63c42853cb250f11085d9f6ab8a99cbf13e288836fd` |
| `DirectCampaignOpened(uint256 indexed campaignId, bytes32 indexed charityId, address indexed payee, address receiver)` | `0x4d226156555861eea3de7247a98e5cf6be170473634320f50cd8da63b1a0077d` |
| `XCampaignOpened(uint256 indexed campaignId, bytes32 indexed xKey, uint256 xUserId, address receiver, bytes32 fallbackCharityId, address fallbackWallet, uint64 sunsetAt)` | `0xb46407b73eb835ef45a5607bb3909b4937ca974a0a861cf47f7ab2da44c46532` |
| `Credited(uint256 indexed campaignId, address indexed currency, address indexed from, uint256 amount, uint8 source)` | `0xa3c7f95daa2a96766952d6117f43019cb03e5a913b880bc8952986048e9659b4` |
| `ReceiverForwarded(uint256 indexed campaignId, address indexed currency, uint256 credited, uint256 claimsRedeemed, address caller)` | `0x34aeb5cad8b70220f7d721287a47d7517c7e15293310c904e3473b339a30627f` |
| `ClaimWalletBound(bytes32 indexed xKey, address indexed wallet, uint64 unlockAt)` | `0x3bc21416ea8f6a2812672027a1e8ca361d9a7e3e7f0fdc20877638421ec4c880` |
| `ClaimBindCancelled(bytes32 indexed xKey, address indexed wallet)` | `0xb44691e45b425738b97c2db740957811015246dff9ac44b7130878591da0163a` |
| `PaidOut(uint256 indexed campaignId, address indexed currency, address indexed to, uint256 amount, uint8 reason, uint256 recordIndex, address caller)` | `0xb1ef7efb5cff4cd5f5302d3e7e5104956e3f72e5cf07c01396331a063142c4d5` |
| `PluginBound(address indexed plugin)` | `0xae954bc83aecf7d73b25e01950a3fdb41727815deeaefcbb9c9e91c27b5436f7` |
| `IntakePauseSet(bool paused)` | `0xd4c45d6a34fc5e84d7f22344fd223211188f352c4d4bc02dce88df05e3aef16c` |
| `RegistryAdminTransferStarted(address indexed currentAdmin, address indexed pendingAdmin)` | `0xd55b30f940d5a28a7f1e7e54772cd4153efd090c6cec26fbcbf6a24e20b1e197` |
| `RegistryAdminTransferred(address indexed previousAdmin, address indexed newAdmin)` | `0xfb47f648a2ef042932f4309ee2a7221b4f222d7a9217520aac73cb75d8706ba6` |

`Credited.source`: 1 donation, 2 receiver forward, 3 surplus credited by the admin.
`PaidOut.reason`: 1 direct disbursement, 2 claim withdrawal, 3 fallback sweep.

## Reads

Impact dashboard:

| Number | Call |
| --- | --- |
| Charity fees a pool has routed | `hook.poolStats(hookC, poolId)` → `(totalRouted, routedSwaps)` |
| Where a pool's fees go | `hook.poolConfig(hookC, poolId)` → `(target, mode, launchedAt, charityId, campaignId, quote)` |
| Raised by a campaign, ever | `vault.totalCredited(campaignId, currency)` |
| Paid out by a campaign, ever | `vault.totalPaidOut(campaignId, currency)` |
| Held for a campaign now | `vault.balanceOf(campaignId, currency)` |
| Waiting on a receiver, not yet forwarded | `PoolManager.balanceOf(receiver, uint256(uint160(currency)))` (ERC-6909 claims), plus the receiver's own ETH or token balance |
| Payout history | `vault.payoutCount(campaignId)`, `vault.payoutAt(campaignId, i)` → `(currency, timestamp, reason, to, amount)` |
| Everything the vault owes in a currency | `vault.totalLiabilities(currency)` |

"Routed by the pool" and "credited to the campaign" differ by what is still waiting on the receiver. In direct mode
the pool pays the charity wallet itself, so nothing shows in the vault for it: use `poolStats` and the wallet's
PoolManager claim balance.

Campaign and claim pages:

| What | Call |
| --- | --- |
| Campaign | `vault.campaign(id)` → `(kind, openedAt, sunsetAt, receiver, subject, payee, fallbackWallet, fallbackCharityId)`; kind 1 direct, 2 X; `subject` is the charity id or the X key |
| Number of campaigns | `vault.campaignCount()`; ids start at 1 |
| Campaign of a receiver | `vault.campaignOfReceiver(address)` |
| Receiver address before opening | `vault.predictReceiver(nextId)` |
| Charity | `vault.charity(charityId)` → `(wallet, registered, revoked, fallbackEligible, registeredAt, metadataHash)`; `vault.isVerifiedCharity(charityId)` |
| Claim of an X profile | `vault.claimOf(xKey)` → `(wallet, boundAt, unlockAt)`; all zero when none |
| Can it be withdrawn now | `vault.isWithdrawable(campaignId)` |
| Can it be swept now | `vault.isSweepable(campaignId)` |
| Is intake paused | `vault.intakePaused()` |

Suggested claim status for an X campaign: no claim → "Unclaimed, sunset on `sunsetAt`"; claim with
`now < unlockAt` → "Claim pending, opens at `unlockAt`"; claim with `now >= unlockAt` → "Claimed by `wallet`".

## Writes

Everything below can be sent by any wallet. None of them lets the sender choose where money goes.

| Action | Call | Notes |
| --- | --- | --- |
| Donate an ERC-20 | `token.approve(vault, amount)` then `vault.donate(campaignId, token, amount)` | USDG first needs the approval. Returns what was credited. |
| Donate ETH | `vault.donateNative(campaignId)` with value | Do not send plain ETH to the vault: it reverts. |
| Move a receiver's funds into the vault | `vault.forward(campaignId, currency, true)` | `true` redeems PoolManager claims first. Call once per currency. |
| Pay a direct campaign's charity | `vault.disburse(campaignId, currency)` | |
| Pay a claimed X campaign | `vault.withdraw(campaignId, currency)` | Needs `isWithdrawable`. |
| Sweep an unclaimed X campaign | `vault.sweepToFallback(campaignId, currency)` | Needs `isSweepable`. |
| Open a campaign | `vault.openDirectCampaign(charityId)`, `vault.openXCampaign(xUserId, fallbackCharityId, sunsetDays)` | `sunsetDays` 0 or 90 to 180. |

Registry admin only (the Ledger): `registerCharity`, `revokeCharity`, `setFallbackEligible`, `bindClaimWallet`,
`cancelPendingBind`, `setIntakePaused`, `creditSurplus`, `transferRegistryAdmin`.

## Errors worth a message

| Selector | Error | Say |
| --- | --- | --- |
| `0x9c2bf029` | `IntakePaused()` | Donations are paused. |
| `0xa7896331` | `CharityNotVerified()` | This charity is not verified. |
| `0x1540211f` | `FallbackNotEligible()` | That charity cannot be a fallback. |
| `0xbfd521af` | `SunsetOutOfRange()` | The sunset must be 90 to 180 days. |
| `0x2d593862` | `UnknownCampaign()` | No such campaign. |
| `0x0730bb6f` | `WrongCampaignKind()` | That action is for the other kind of campaign. |
| `0xb6ade5c2` | `NoClaimBound()` | Nobody has claimed this profile yet. |
| `0x7832f39f` | `ClaimTimelocked(uint64 unlockAt)` | The claim opens at `unlockAt`. |
| `0x397027a2` | `SunsetNotReached(uint64 sunsetAt)` | The sunset is at `sunsetAt`. |
| `0xcb3b8d1b` | `ClaimedBeforeSunset()` | This campaign was claimed; it cannot be swept. |
| `0x4d63c252` | `NothingToPay()` | Nothing to pay in that currency. |
| `0xb5c74a27` | `NothingReceived()` | The amount is zero. |
| `0x03106d0d` | `UnexpectedNative()` | Use "Donate ETH"; do not send ETH to the vault address. |
| `0x3f409f9a` | `TokenCallFailed()` | The token refused the transfer (allowance or balance). |
| `0xf4b3b1bc` | `NativeTransferFailed()` | The recipient wallet refused ETH. |

## Example

```ts
import { createPublicClient, http, parseAbiItem } from "viem";

const client = createPublicClient({ transport: http("https://rpc-gel.inkonchain.com") });

const routed = await client.getLogs({
  address: hookAddress,
  event: parseAbiItem(
    "event CharityFeeRouted(address indexed hook, bytes32 indexed poolId, bytes32 indexed charityId, address quote, address target, uint256 amount)",
  ),
  args: { poolId },
  fromBlock: deploymentBlock,
});

const [totalRouted, routedSwaps] = await client.readContract({
  address: hookAddress, abi: hookAbi, functionName: "poolStats", args: [hookC, poolId],
});
```
