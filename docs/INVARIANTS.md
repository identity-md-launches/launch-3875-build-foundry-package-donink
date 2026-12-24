# Invariants

These properties describe successful calls with well-formed inputs, sufficient gas, trusted dependencies and ordinary non-rebasing assets. Tests sample these conditions. Test files: `H` = `test/DoninkCharityHook.t.sol`,
`V` = `test/DoninkCharityVault.t.sol`, `I` = `test/DoninkVaultInvariant.t.sol`, `F` = `test/InkFork.t.sol`,
`S` = `test/Scripts.t.sol`.

## Plugin (DoninkCharityHook)

| # | Invariant | Test |
| --- | --- | --- |
| P1 | `onLaunch` succeeds only for a hook the ModuleRegistry's HookRegistry lists, whose address is `ctx.key.hooks`, with `ctx.poolId == keccak256(abi.encode(ctx.key))`. | H `test_onLaunch_revertsFor*`, `…WhenKeyNamesAnotherHook`, `…WhenPoolIdIsNotTheKeyHash`; F `test_fork_hookC_launchesAndSwaps_withDeclaredGas` |
| P2 | A (hook, poolId) pair launches once. Its target never changes afterwards. | H `test_onLaunch_isOneShotPerHookAndPool`, `test_afterSwap_keepsPayingTheLaunchTargetAfterRevocation` |
| P3 | Every callback after launch reverts unless `(msg.sender, poolId)` was launched. State is keyed by (hook, poolId). | H `test_afterSwap_stateIsKeyedByHookAndPool`, `test_unusedCallbacks_areAuthenticatedNoOpsWithExactShapes` |
| P4 | A pool's target is the vault's route for its campaign at launch: a verified charity's wallet (direct) or that campaign's own receiver (X). Never zero, the hook, the plugin, the vault, or an address without code. | H `test_onLaunch_rejects*` (eleven tests) |
| P5 | `afterSwapPlugin` returns rebate 0 and either no intent (allotment 0) or exactly one PAY of `min(available, 2^128 - 1)` to the pool's target. `rebate + sum(intents) <= available`. | H `testFuzz_afterSwap_neverRevertsAndStaysWithinAvailable` (1000 runs), `test_afterSwap_zeroAllotmentReturnsNoIntent` |
| P6 | `afterSwapPlugin` never reverts for a launched pool, whatever the context holds. | same fuzz test: varied contexts |
| P7 | `afterSwapPlugin` makes no external call and reads no other account. | H `test_afterSwap_makesNoExternalCall` |
| P8 | The charity share is not split: one intent, one target, the whole positive allotment within the P5 cap. | H `test_afterSwap_paysTheWholeAllotmentToTheTarget`, `testFuzz_feeModel_splitAndRounding` |
| P9 | `poolStats(hook, poolId).totalRouted` equals the sum of the amounts of every PAY the plugin returned for that pool modulo 2^192. The positive swap count wraps modulo 2^64. | H `testFuzz_afterSwap_countersEqualTheSumRouted`, `test_afterSwap_lifetimeCountersAccumulatePerPool` |
| P10 | Declared gas is at least twice the measured gas, at launch and at a pool's first (coldest) swap. | H `test_onLaunch_gasIsAtMostHalfTheDeclaredGas`, `test_afterSwap_gasIsAtMostHalfTheDeclaredGas`; F against the live registry |
| P11 | Return sizes are exact: launch 64 bytes; after-points 96 + 96n; guards 64; `beforeSwapPlugin` 160; initialize callbacks 0. | H `test_unusedCallbacks_…`, `test_afterSwap_paysTheWholeAllotment…`, `test_onLaunch_xMode_configuresPool` |
| P12 | The plugin requests no custody, has no owner and no payable function; `migrate` changes nothing. | H `test_holdsNoFunds_refusesEth`, `test_migrate_onlyTheModuleRegistry_andChangesNothing`, `test_e2e_xMode_usdg_swapToClaimWallet` |

## Vault (DoninkCharityVault)

| # | Invariant | Test |
| --- | --- | --- |
| V1 | For every currency, `totalLiabilities` equals the sum of the campaigns' `balanceOf`. | I `invariant_liabilitiesEqualCreditedBalances`; V `testFuzz_accounting_liabilitiesEqualCreditedBalances` |
| V2 | The vault holds at least its liabilities in every currency. The difference is `unattributedSurplus`. | I same |
| V3 | For every campaign and currency, `totalPaidOut <= totalCredited` and `balanceOf == totalCredited - totalPaidOut`. | I same; V same |
| V4 | A credit equals what arrived (balance difference), also for fee-on-transfer tokens and for forwards. | V `test_donate_feeOnTransferToken_creditsWhatArrived`, `test_forward_feeOnTransferToken_creditsNet`, `test_forward_nativeAndErc20_creditExactlyWhatArrived` |
| V5 | Funds leave only by `disburse`, `withdraw` and `sweepToFallback`, and only to the campaign's charity wallet, the profile's bound claim wallet, or the campaign's fallback wallet. The caller gets no special payout. The fixture uses recipients distinct from the admin. | I `invariant_fundsOnlyReachCharityClaimOrFallbackWallets`; V payout tests |
| V6 | A direct campaign's payee, and an X campaign's fallback wallet and sunset, never change after opening, whatever the registry does later. | V `test_openXCampaign_defaultsAndLocksFallbackAndSunset`, `test_disburse_payeeIsFixedAtOpening_evenAfterRevocation`, `test_sweep_fallbackStaysLockedWhenTheRegistryChanges` |
| V7 | A registered charity's wallet never changes; revocation is final. | V `test_registerCharity_rejections`, `test_revokeCharity_isFinal` |
| V8 | An X campaign's sunset is 90 to 180 days after opening. | V `testFuzz_openXCampaign_sunsetBounds` |
| V9 | `withdraw` pays only when a claim wallet is bound and 48 hours have passed since the bind. | V `test_claim_timelockThenWithdrawOnlyToTheBoundWallet` |
| V10 | A bind can be cancelled only by the admin and only inside its timelock. A final bind cannot be changed. | V `test_claim_adminCancelsAPendingBind_thenRebinds`, `test_claim_onceFinalNobodyCanChangeTheWallet` |
| V11 | `sweepToFallback` pays only from the sunset on, and only when no claim wallet was bound before the sunset. | V `test_sweep_*` (six tests) |
| V12 | The pause never blocks `forward`, `disburse`, `withdraw` or `sweepToFallback`. | V `test_pause_stopsIntakeOnly_neverCharityWithdrawals` |
| V13 | The plugin is bound once, and only a contract that points back at this vault. | V `test_bindPlugin_isOneShot`, `test_bindPlugin_rejections` |
| V14 | Voluntary ETH uses msg.value. Plain ETH requires a known receiver during a guarded call. Forced ETH can remain surplus. | V `test_plainEthToTheVaultIsRefused` |
| V15 | No guarded function can be re-entered. A recipient that refuses payment reverts the call and the balance stays credited. | V `test_reentrancy_claimWalletCannotReenter`, `test_refusingRecipient_revertsAndTheBalanceStaysCredited` |
| V16 | `creditSurplus` adds exactly the unattributed surplus to one campaign and changes no other balance. | V `test_creditSurplus_onlyAddsUnattributedFunds` |
| V17 | The registry admin changes only in two steps. | V `test_registryAdmin_twoStepTransfer`; S `test_deploy_vaultThenHook_bindsAndStartsTheHandover` |

## Receiver (DoninkXEscrowReceiver)

| # | Invariant | Test |
| --- | --- | --- |
| R1 | Only the vault can call `flush`; everything it moves goes to the vault. | V `test_receiver_onlyTheVaultFlushes_onlyThePoolManagerCallsBack` |
| R2 | Only the PoolManager can call `unlockCallback`; redeemed currency lands on the receiver. | V same; F `test_fork_receiverRedeemsLiveClaims_usdgAndNative` |
| R3 | A receiver's address is `predictReceiver(campaignId)`, known before the campaign opens. | V `test_openDirectCampaign`, `test_openXCampaign_defaultsAndLocksFallbackAndSunset` |

## What is not an invariant

- That 0.35% of volume reaches the plugin. Hook C and the launch configuration decide the allotment.
- That a charity wallet can spend ERC-6909 claims (direct mode). See the README.
- That a revoked charity stops receiving. Revocation blocks voluntary direct donations. Existing receivers can still forward, X routes remain active and payouts retain their recipients.

## Security assumptions and boundary cases

**Timing.** Compare the block timestamp in seconds with each campaign’s own sunset. A bind is shared across the profile, including campaigns opened later. A deadline never triggers a transaction automatically.

| Current profile bind | Withdrawal | Fallback sweep |
| --- | --- | --- |
| None | Closed | From sunset |
| Bound before sunset | From unlock | Closed even while pending, unless cancelled |
| Bound exactly at or after sunset | From unlock | Open from sunset, including after unlock |

At exactly `unlockAt`, cancellation closes. In the last row both payout methods can succeed against a funded campaign after unlock. The first successful transaction empties that currency. The other fails with `NothingToPay` until more funds arrive. A payout never closes the campaign. See `test_lateBind_theBalanceIsPaidOnce` in [DoninkEdgeCases.t.sol](../test/DoninkEdgeCases.t.sol).

**Verification.** The admin can register or bind any nonzero wallet except the vault, including its own address. A fallback flag is an attestation by the admin. The contracts do not validate nonprofit status, X ownership or separation from BananaLabs. Confirm evidence, control, asset support and recipient independence before registration or binding. Monitor `ClaimWalletBound` immediately. Only the current admin can cancel, strictly before unlock. Lost access or a permanently refusing recipient can strand funds. There is no general rescue, upgrade or beneficiary replacement.

**Accounting.** For each currency, reconcile at the end of a transaction. Sum campaign balances and compare with liabilities. Add surplus to liabilities to recover vault holdings. Exclude unredeemed claims and funds on receivers. During a payout the vault clears the balance, reduces liabilities and appends the record before transferring. A revert undoes all three changes. The guard covers the paths listed in the [API reference](API.md). Registry changes are separately role-gated.

- A balance increase during forwarding is attributed to that campaign. Pre-existing forced ETH stays outside the difference. Direct ERC-20 transfers to the vault also lack campaign attribution. The admin chooses where to credit the entire surplus of each currency.
- Inbound transfer taxes reduce credit. Outbound taxes may reduce net proceeds below `PaidOut.amount`. Tokens with dishonest balances, negative rebases, extra sender charges or success without transfer can invalidate solvency or receipt assumptions. Restrict displayed currencies to reviewed assets.
- The fee model test floors volume × 100 / 10000, then floors 3500 / 10000 of that fee for each of charity and BananaLabs. Hookit receives the remainder in the model. A tiny swap can yield zero. Production split and rounding require separate confirmation. The plugin trusts the launched caller’s quote and availability.
- A positive intent is a routing request. Settlement depends on Hook C and redemption depends on the immutable PoolManager. Forced ETH or tokens sent to the plugin have no recovery path.

## Additional evidence

[System invariants](../test/DoninkSystemInvariant.t.sol) reconcile routing, claims, ledgers and payout records across mock pools. [Wallet gas tests](../test/DoninkWalletGas.t.sol) exercise low-gas boundaries. [Ethereum fork tests](../test/MainnetFork.t.sol) cover missing token returns, blocked recipients and nested unlocks. These tests cannot verify an intended charity’s real wallet capabilities or the production Factory C launch.
