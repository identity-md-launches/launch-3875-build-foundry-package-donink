# Hookit Workshop submission checklist

For the plugin `DoninkCharityHook`. "Done" items are met by the code and checked by the named test. "To do" items
need the deployed contract or a decision from BananaLabs or Hookit.

## Workshop rules

| Rule | Status | Where |
| --- | --- | --- |
| Authenticate first | Done. `onLaunch` checks the registered hook, `key.hooks` and the pool id before anything else; every other callback checks `(msg.sender, poolId)` first. | `src/base/HookPluginBase.sol`; `test_onLaunch_revertsFor*`, `test_unusedCallbacks_…` |
| State keyed by (hook, poolId) | Done. Launch flag, config and counters are `mapping(hook => mapping(poolId => …))`. | `test_afterSwap_stateIsKeyedByHookAndPool` |
| Bounded gas | Done. No loop and no external call in any swap-time callback. | `test_afterSwap_makesNoExternalCall` |
| Declared gas >= 2x measured | Local harness passed. Launch 400,000 declared, 147,820 measured. Swap 100,000 declared, 35,721 first and 18,638 subsequent. Repeat on the target fork. | `test_*_gasIsAtMostHalfTheDeclaredGas`; fork test against the live registry |
| Exact return shapes | Matches the bundled ABI. Two differences from the appendix need confirmation. | `test_unusedCallbacks_areAuthenticatedNoOpsWithExactShapes` |
| Intents within `ctx.available` | Zero rebate. One PAY for a positive allotment, capped at 2^128 - 1. | `testFuzz_afterSwap_neverRevertsAndStaysWithinAvailable` |
| Receivers have code on chain | Done. `onLaunch` rejects a payee without code. | `test_onLaunch_rejectsPayeeWithoutCode` |
| Never revert on valid swap input | Tested for launched pairs with sufficient gas and fuzzed contexts. | same fuzz test |
| No PoolManager call from a callback | Done. The plugin never calls the PoolManager. | `test_afterSwap_makesNoExternalCall` |
| PAY target never hook C, the PoolManager or a Hookit vault | Partial. Launch excludes the calling hook, plugin and DONINK vault. Review PoolManager and other infrastructure exclusions manually before registration. | `test_onLaunch_rejectsHookPluginOrVaultAsPayee` |

## Return shapes

| Point | Callback | Returndata |
| --- | --- | --- |
| 0 | `onLaunch` | 64 bytes: an empty `address[]` (no custody) |
| 1, 2 | `beforeInitializePlugin`, `afterInitializePlugin` | 0 bytes |
| 3, 5 | `beforeAddLiquidityPlugin`, `beforeRemoveLiquidityPlugin` | 64 bytes: `(uint8 0, uint16 0)` |
| 4, 6 | `afterAddLiquidityPlugin`, `afterRemoveLiquidityPlugin` | 96 bytes: `(0, [])` |
| 7 | `beforeSwapPlugin` | 160 bytes, all zero (the bundled interface’s five-word `BeforeSwapResult`) |
| 8 | `afterSwapPlugin` | 96 bytes `(0, [])`, or 192 bytes `(0, [PAY(target, amount)])` |
| 9 | `beforeDonatePlugin` | 64 bytes: `(uint8 0, uint16 0)` |
| 10 | `afterDonatePlugin` | 96 bytes: `(0, [])` |

Only point 8 is subscribed after launch. The others exist so the plugin implements the whole interface.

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

The fork test `test_fork_liveRegistryAcceptsTheDeclaration` impersonates the registry admin and exercises `addModule` on forked state. Only the authorized registry operator can complete actual registration. The manifest script does not submit anything.

## Reproduce the review

Run from the repository root. The gas numbers above are `MockHookC.lastGasUsed()` from the local gas tests with Forge 1.9.0 and this repository’s compiler settings. Compare the nested call measurements with 200,000 for launch and 50,000 for swap. Whole-test gas includes setup and assertions.

```sh
forge test --match-test gasIsAtMostHalfTheDeclaredGas -vvvv
forge test --match-contract ScriptsTest -vv
INK_RPC_URL=https://rpc-gel.inkonchain.com forge test --match-contract InkForkTest -vv
```

Record the fork block, compiler configuration, revision and trace. The Ink test replaces Hook C code with a harness using `vm.etch`. Check registration and API mask compatibility again on the intended chain. A skipped test supplies no evidence.

## Before submitting

- [ ] Confirm the five-word before-swap result and the two 96-byte liquidity-after returns with Hookit. The requested appendix specifies four words and zero bytes respectively.
- [ ] Require an independent review, including the late-bind payout race and the off-chain controls on admin-selected recipients.
- [ ] Confirm Factory C enablement before any real pool launch. Rehearse the actual factory and hook settlement path when available.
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
- [ ] Compare chain ID 57073, registry, plugin, vault, both runtime codehashes, empty custody, compatibility and all limits against independent reads. Supply the final metadata hash separately. The manifest contains a decimal string for caps and a padded hex form.
- [ ] Record the campaign opening receipt and confirm the receiver has code, the reverse mapping matches and the target can handle the selected quote currency.

## Launch init data

`abi.encode(uint8 mode, uint256 campaignId, address payee)`, 96 bytes.

| Mode | `campaignId` | `payee` |
| --- | --- | --- |
| 1 direct | a direct campaign of the vault | `vault.campaign(id).payee` |
| 2 X | an X campaign of the vault | `vault.campaign(id).receiver` |

Read `vault.campaignRoute(campaignId)` as `(kind, subject, target, active)`. Require active, match subject to the approved charity ID or X key, and encode only kind, campaign ID and target. Confirm the slot has both caps. An active X route alone says nothing about sunset, fallback revocation or claim status.
