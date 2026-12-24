# Invariants

Each line says what always holds and which test checks it. Test files: `H` = `test/DoninkCharityHook.t.sol`,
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
| P6 | `afterSwapPlugin` never reverts for a launched pool, whatever the context holds. | same fuzz test: every field is fuzzed |
| P7 | `afterSwapPlugin` makes no external call and reads no other account. | H `test_afterSwap_makesNoExternalCall` |
| P8 | The charity share is not split: one intent, one target, the whole allotment. | H `test_afterSwap_paysTheWholeAllotmentToTheTarget`, `testFuzz_feeModel_splitAndRounding` |
| P9 | `poolStats(hook, poolId).totalRouted` equals the sum of the amounts of every PAY the plugin returned for that pool. | H `testFuzz_afterSwap_countersEqualTheSumRouted`, `test_afterSwap_lifetimeCountersAccumulatePerPool` |
| P10 | Declared gas is at least twice the measured gas, at launch and at a pool's first (coldest) swap. | H `test_onLaunch_gasIsAtMostHalfTheDeclaredGas`, `test_afterSwap_gasIsAtMostHalfTheDeclaredGas`; F against the live registry |
| P11 | Return sizes are exact: launch 64 bytes; after-points 96 + 96n; guards 64; `beforeSwapPlugin` 160; initialize callbacks 0. | H `test_unusedCallbacks_…`, `test_afterSwap_paysTheWholeAllotment…`, `test_onLaunch_xMode_configuresPool` |
| P12 | The plugin holds no funds, has no owner and no payable function; `migrate` changes nothing. | H `test_holdsNoFunds_refusesEth`, `test_migrate_onlyTheModuleRegistry_andChangesNothing`, `test_e2e_xMode_usdg_swapToClaimWallet` |

## Vault (DoninkCharityVault)

| # | Invariant | Test |
| --- | --- | --- |
| V1 | For every currency, `totalLiabilities` equals the sum of the campaigns' `balanceOf`. | I `invariant_liabilitiesEqualCreditedBalances`; V `testFuzz_accounting_liabilitiesEqualCreditedBalances` |
| V2 | The vault holds at least its liabilities in every currency. The difference is `unattributedSurplus`. | I same |
| V3 | For every campaign and currency, `totalPaidOut <= totalCredited` and `balanceOf == totalCredited - totalPaidOut`. | I same; V same |
| V4 | A credit equals what arrived (balance difference), also for fee-on-transfer tokens and for forwards. | V `test_donate_feeOnTransferToken_creditsWhatArrived`, `test_forward_feeOnTransferToken_creditsNet`, `test_forward_nativeAndErc20_creditExactlyWhatArrived` |
| V5 | Funds leave only by `disburse`, `withdraw` and `sweepToFallback`, and only to the campaign's charity wallet, the profile's bound claim wallet, or the campaign's fallback wallet. The registry admin never receives anything. | I `invariant_fundsOnlyReachCharityClaimOrFallbackWallets`; V payout tests |
| V6 | A direct campaign's payee, and an X campaign's fallback wallet and sunset, never change after opening, whatever the registry does later. | V `test_openXCampaign_defaultsAndLocksFallbackAndSunset`, `test_disburse_payeeIsFixedAtOpening_evenAfterRevocation`, `test_sweep_fallbackStaysLockedWhenTheRegistryChanges` |
| V7 | A registered charity's wallet never changes; revocation is final. | V `test_registerCharity_rejections`, `test_revokeCharity_isFinal` |
| V8 | An X campaign's sunset is 90 to 180 days after opening. | V `testFuzz_openXCampaign_sunsetBounds` |
| V9 | `withdraw` pays only when a claim wallet is bound and 48 hours have passed since the bind. | V `test_claim_timelockThenWithdrawOnlyToTheBoundWallet` |
| V10 | A bind can be cancelled only by the admin and only inside its timelock. A final bind cannot be changed. | V `test_claim_adminCancelsAPendingBind_thenRebinds`, `test_claim_onceFinalNobodyCanChangeTheWallet` |
| V11 | `sweepToFallback` pays only from the sunset on, and only when no claim wallet was bound before the sunset. | V `test_sweep_*` (six tests) |
| V12 | The pause never blocks `forward`, `disburse`, `withdraw` or `sweepToFallback`. | V `test_pause_stopsIntakeOnly_neverCharityWithdrawals` |
| V13 | The plugin is bound once, and only a contract that points back at this vault. | V `test_bindPlugin_isOneShot`, `test_bindPlugin_rejections` |
| V14 | Every wei of ETH the vault accepts is attributed: plain ETH is refused unless a campaign receiver sends it during `forward`. | V `test_plainEthToTheVaultIsRefused` |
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
- That a revoked charity stops receiving. Revocation closes intake; it does not redirect what is owed.
