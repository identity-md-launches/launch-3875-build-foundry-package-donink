# Review

This is the builder's own adversarial pass over the finished code, not an independent audit. Passing tests are not a
security audit either. These contracts will hold and route other people's money: have an independent reviewer go
through them before a pool with real volume uses them.

## What was run

| Check | Result |
| --- | --- |
| `forge build` (solc 0.8.26, cancun, optimizer 200 runs) | compiles; lint notes only |
| `forge test`, offline, on a clean copy of the tree, with the job's fuzz seed | 90 passed, 0 failed, 5 skipped (the fork tests, no RPC) |
| `forge test` with a second fuzz seed | 90 passed |
| Invariants: 2 properties, 64 runs of 80 calls each | 5,120 handler calls, no revert, no violation |
| `forge fmt --check` | clean |
| Ink fork tests, `INK_RPC_URL=https://rpc-gel.inkonchain.com`, latest block (64,636,3xx at the time) | 5 passed |
| Slither 0.11.6, high severity | 0 results |
| Slither 0.11.6, medium severity | 1 result, in vendored `lib/v4-core/src/libraries/CustomRevert.sol` (divide-before-multiply in Uniswap's word rounding); not in this package's code |
| Deploy script on an Ink fork, no broadcast, with a fresh unfunded key | the script ran and printed both addresses and the plugin codehash; forge's follow-up on-chain simulation then stopped at "lack of funds", as it must for an account with no ETH |
| Deploy script on another chain | reverts `WrongChain(31337)` |
| Contract sizes | hook 5,751 B, vault 14,593 B, receiver 2,539 B (limit 24,576 B) |

What the fork tests showed on live Ink state:

- hook C is registered in the HookRegistry the ModuleRegistry points at; `apiVersionMask()` was 6, which includes
  the plugin's `hookApiMask` of 2; USDG has 6 decimals.
- With the harness code standing at hook C's address, `onLaunch` and `afterSwapPlugin` pass the live registry's
  authentication with exactly the declared gas and return 64 and 192 bytes.
- The live `ModuleRegistry.addModule`, called as its admin on the fork, accepts the plugin with the declared caps,
  hook api mask, gas limits and intent limits.
- A receiver holding real USDG claims and real ETH claims on the live PoolManager redeems them through
  `vault.forward`, the campaign is credited with exactly the amount, and `withdraw` pays the bound wallet.
- A direct campaign takes a live USDG donation and disburses it.

Not run: a real launch through Factory C (builder-hook launches are not enabled), any broadcast, a long fuzzing
campaign, Mythril or other symbolic tools, an explorer verification.

## Findings from this pass

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| 1 | High (design) | Hook C settles a PAY intent as ERC-6909 claims on the PoolManager, not as tokens (verified hook C source, `PluginCallLib.settleIntents`). A receiver that only handled ETH and ERC-20 would have collected claims it could never move. | Fixed in the design: the receiver redeems claims (unlock, burn, take) in `flush`. Proven on the live PoolManager in the fork tests. |
| 2 | Medium (operational) | In direct mode the claims land on the charity wallet itself. A wallet that cannot call the PoolManager cannot use them. | Open, by the brief's design. `onLaunch` requires the payee to have code; the README says how a wallet turns claims into tokens through its campaign receiver. Confirm with each direct charity before launch, or use X mode. |
| 3 | Low | The brief describes `beforeSwapPlugin` as returning four static words; the live interface returns five (160 bytes). | The live interface is implemented. The callback is unreachable: `CAP_BEFORE_SWAP` is not declared. Raise it with Hookit if their SDK differs from the deployed hook. |
| 4 | High (tooling) | Slither reported `uninitialized-state` for the payout records because they were pushed through a local storage pointer. The verifier rejects any high finding. | Fixed: the push is written on the mapping directly. |
| 5 | Medium (tooling) | Slither reported `write-after-write` on a flag that marked the receiver being flushed. | Removed by design: `receive()` now accepts ETH only from a known campaign receiver while a guarded function is running. No flag is written. |
| 6 | Low | A claim bind is final after 48 hours. If the charity later loses that wallet, nobody can re-point the profile. | Accepted: any way to change it would be a way to redirect funds. Bind a wallet the charity controls durably (a Safe). |
| 7 | Low | Revoking a charity does not stop a launched pool from paying it, nor a credited balance from reaching it. | Accepted, documented: the alternative is an admin power to redirect. |
| 8 | Low | A recipient that refuses ETH, or is blocked by a token, makes that campaign's payout in that currency revert until it accepts again. | Accepted: nothing else is affected and the balance stays credited. Check wallets before registering or binding them. |
| 9 | Low | A registry admin who binds a wrong claim wallet and is not noticed for 48 hours sends that profile's funds to it. Only the admin can cancel. | Trust assumption. The bind emits `ClaimWalletBound`; watch it. Keep the admin on the Ledger. |
| 10 | Info | `isRegisteredHook` is true for deprecated hooks too, so a deprecated hook could still launch a pool on this plugin. | As the brief specifies. Hookit's factory decides which hooks launch. |
| 11 | Info | Anyone can open campaigns, so campaign ids and receivers can be created in bulk. | No effect on other campaigns: there is no loop over campaigns and each has its own balances. |
| 12 | Info | A token that lies about balances can be "donated" and gets its own meaningless ledger. | No effect on any other currency: every balance and liability is per currency. |

## Checked and found sound

- **Access.** Every state-changing function was read for who may call it. Admin functions: nine, all
  `onlyRegistryAdmin`. Money-out functions: three, permissionless, destination read from storage fixed earlier.
  `receive()` on the vault refuses everything but a receiver mid-forward. The receiver's `flush` is vault-only and
  its `unlockCallback` PoolManager-only.
- **Reentrancy.** Every vault function that moves value or calls out is `nonReentrant`; payouts write state and emit
  before the transfer. A wallet that re-enters on payment is refused and paid once (tested).
- **Tokens.** Transfers go through low-level calls that accept an empty return, reject `false` and reject an address
  without code. Credits are balance differences. `transferFrom` is only ever called with `msg.sender` as the source.
- **Arithmetic.** No division anywhere in the contracts. The only unchecked block is the plugin's two counters,
  which need 2^64 swaps of 2^128 wei to wrap. Timestamps are stored as uint64.
- **Time.** Boundaries are tested at the exact second: withdraw opens at `unlockAt`, sweep at `sunsetAt`, cancel
  closes at `unlockAt`, a bind at exactly `sunsetAt` does not block the sweep.
- **Gas.** No function checks `gasleft()`, forwards a fixed amount of gas or catches a failed call, so there is no
  path that succeeds with its work skipped.
- **Upgradability.** None. No proxy, no delegatecall, no selfdestruct, no initializer. The plugin has no owner.
- **Constructor arguments.** Vault: first registry admin and the PoolManager. Plugin: the ModuleRegistry and the
  vault. All are addresses the brief gives for Ink or that the deploy script produces. Neither constructor calls
  another contract.

## Open items for the team

1. Independent review before real funds.
2. Agree the fee split and the slot's `potBps` with Hookit so the charity share is 0.35% of volume.
3. Decide, per direct charity, whether its wallet can handle ERC-6909 claims.
4. The Ledger must accept the registry admin after deployment; until then the deployer key is the admin.
5. Explorer verification after deployment.
6. Re-run the fork tests when Hookit enables Factory C builder launches, and add a test of a real launch.
