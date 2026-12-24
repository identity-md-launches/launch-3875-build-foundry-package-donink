# Hookit Workshop submission checklist

For the plugin `DoninkCharityHook`. "Done" items are met by the code and checked by the named test. "To do" items
need the deployed contract or a decision from BananaLabs or Hookit.

## Workshop rules

| Rule | Status | Where |
| --- | --- | --- |
| Authenticate first | Done. `onLaunch` checks the registered hook, `key.hooks` and the pool id before anything else; every other callback checks `(msg.sender, poolId)` first. | `src/base/HookPluginBase.sol`; `test_onLaunch_revertsFor*`, `test_unusedCallbacks_…` |
| State keyed by (hook, poolId) | Done. Launch flag, config and counters are `mapping(hook => mapping(poolId => …))`. | `test_afterSwap_stateIsKeyedByHookAndPool` |
| Bounded gas | Done. No loop and no external call in any swap-time callback. | `test_afterSwap_makesNoExternalCall` |
| Declared gas >= 2x measured | Done. Launch 400,000 declared, 145,173 measured. After-swap 100,000 declared, 33,074 measured on the first swap of a pool (all storage cold), 15,991 after. | `test_*_gasIsAtMostHalfTheDeclaredGas`; fork test against the live registry |
| Exact return shapes | Done. See the table below. | `test_unusedCallbacks_areAuthenticatedNoOpsWithExactShapes` |
| Intents within `ctx.available` | Done. One PAY of the allotment, capped at 2^128 - 1; rebate 0. | `testFuzz_afterSwap_neverRevertsAndStaysWithinAvailable` |
| Receivers have code on chain | Done. `onLaunch` rejects a payee without code. | `test_onLaunch_rejectsPayeeWithoutCode` |
| Never revert on valid swap input | Done. Every `AfterSwapCtx` field is fuzzed. | same fuzz test |
| No PoolManager call from a callback | Done. The plugin never calls the PoolManager. | `test_afterSwap_makesNoExternalCall` |
| PAY target never hook C, the PoolManager or a Hookit vault | Done for the hook, the plugin and the DONINK vault at launch. The target is a charity wallet or a DONINK receiver, so it cannot be a Hookit contract unless the registry admin registers one as a charity wallet. | `test_onLaunch_rejectsHookPluginOrVaultAsPayee` |

## Return shapes

| Point | Callback | Returndata |
| --- | --- | --- |
| 0 | `onLaunch` | 64 bytes: an empty `address[]` (no custody) |
| 1, 2 | `beforeInitializePlugin`, `afterInitializePlugin` | 0 bytes |
| 3, 5 | `beforeAddLiquidityPlugin`, `beforeRemoveLiquidityPlugin` | 64 bytes: `(uint8 0, uint16 0)` |
| 4, 6 | `afterAddLiquidityPlugin`, `afterRemoveLiquidityPlugin` | 96 bytes: `(0, [])` |
| 7 | `beforeSwapPlugin` | 160 bytes, all zero (the live interface's five-word `BeforeSwapResult`) |
| 8 | `afterSwapPlugin` | 96 bytes `(0, [])`, or 192 bytes `(0, [PAY(target, amount)])` |
| 9 | `beforeDonatePlugin` | 64 bytes: `(uint8 0, uint16 0)` |
| 10 | `afterDonatePlugin` | 96 bytes: `(0, [])` |

Only point 8 is subscribed. The others exist so the plugin implements the whole interface.

## Declaration for `ModuleRegistry.addModule`

| Argument | Value |
| --- | --- |
| `plugin` | the deployed `DoninkCharityHook` |
| `caps` | `65537` (`0x10001`): `CAP_PAY` (bit 0) and `CAP_AFTER_SWAP` (bit 16) |
| `hookApiMask` | `2` |
| `limits.launchGas` | `400000` |
| `limits.gas` | `[0,0,0,0,0,0,0,100000,0,0]` |
| `limits.maxIntents` | `[0,0,1,0]` |
| `maxPotBps` | proposed `10000`; Hookit may set it lower |
| `maxSurchargeBps` | `0` |
| `compat` | empty: no groups, no forbidden built-ins, no incompatibilities |
| `metadataHash` | Hookit's review hash |

The fork test `test_fork_liveRegistryAcceptsTheDeclaration` calls the live `addModule` with these values as the
registry's admin and it succeeds. At the time of that run the live HookRegistry reported `apiVersionMask() == 6`,
which includes bit 1.

## Before submitting

- [ ] Deploy with `script/DeployDonink.s.sol` (README, "Deployment") and verify both contracts on the explorer.
- [ ] The Ledger calls `vault.acceptRegistryAdmin()`.
- [ ] Generate the manifest from the deployed plugin: `script/WorkshopManifest.s.sol`. Check that `codehash` equals
      `cast codehash <plugin> --rpc-url https://rpc-gel.inkonchain.com`.
- [ ] Run the fork tests against Ink: `INK_RPC_URL=… forge test --match-contract InkForkTest`.
- [ ] Attach `docs/INVARIANTS.md`, `REVIEW.md` and the test output.
- [ ] Agree with Hookit how the slot's `potBps` and the base-fee split produce 0.35% of volume for the charity
      share, 0.35% for BananaLabs and 0.30% for Hookit. The plugin pays out whatever its slot is allotted.
- [ ] Tell Hookit that a PAY to a DONINK receiver is redeemed outside the swap, by `vault.forward`, with a nested
      `PoolManager.unlock`. It cannot run while the PoolManager is unlocked.
- [ ] Register at least one fallback-eligible charity and the direct charities before the first launch.
- [ ] For a direct-mode pool, confirm the charity wallet is a contract that can move ERC-6909 claims.
- [ ] Have the package reviewed by someone independent before real funds flow.

## Launch init data

`abi.encode(uint8 mode, uint256 campaignId, address payee)`, 96 bytes.

| Mode | `campaignId` | `payee` |
| --- | --- | --- |
| 1 direct | a direct campaign of the vault | `vault.campaign(id).payee` |
| 2 X | an X campaign of the vault | `vault.campaign(id).receiver` |

`vault.campaignRoute(campaignId)` returns the mode and the payee a launch must use.
