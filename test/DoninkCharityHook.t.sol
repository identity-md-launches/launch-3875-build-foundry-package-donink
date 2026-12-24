// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IHookPlugin} from "../src/interfaces/IHookPlugin.sol";
import {HookPluginBase} from "../src/base/HookPluginBase.sol";
import {DoninkCharityHook} from "../src/DoninkCharityHook.sol";
import {DoninkCharityVault} from "../src/DoninkCharityVault.sol";
import {MockHookC} from "./mocks/Mocks.sol";
import {DoninkBase} from "./Base.t.sol";

contract DoninkCharityHookTest is DoninkBase {
    event CharityPoolConfigured(
        address indexed hook,
        PoolId indexed poolId,
        bytes32 indexed charityId,
        uint8 mode,
        uint256 campaignId,
        Currency quote,
        address token,
        address target
    );
    event CharityFeeRouted(
        address indexed hook,
        PoolId indexed poolId,
        bytes32 indexed charityId,
        Currency quote,
        address target,
        uint256 amount
    );

    // ───────────── declaration ─────────────

    function test_declaration() public view {
        assertEq(hook.hookitPluginApi(), 3);
        assertEq(hook.CAPS(), (uint64(1) << 16) | 1, "CAP_AFTER_SWAP | CAP_PAY");
        assertEq(hook.HOOK_API_MASK(), 2);
        assertEq(hook.MAX_SURCHARGE_BPS(), 0);
        assertEq(hook.predecessor(), address(0));
        assertEq(hook.moduleRegistry(), address(moduleRegistry));
        assertEq(address(hook.vault()), address(vault));
        (uint32 launchGas, uint32[10] memory gas, uint8[4] memory maxIntents) = hook.declaredLimits();
        assertEq(launchGas, LAUNCH_GAS);
        for (uint256 p = 0; p < 10; ++p) {
            assertEq(gas[p], p == 7 ? SWAP_GAS : 0, "only point 8 is subscribed");
        }
        for (uint256 k = 0; k < 4; ++k) {
            assertEq(maxIntents[k], k == 2 ? 1 : 0, "one intent, at point 8");
        }
        // the registry's own bounds: 10,000..1,000,000 gas at a subscribed point, at most 8 intents
        assertGe(launchGas, 10_000);
        assertLe(launchGas, 1_000_000);
        assertGe(SWAP_GAS, 10_000);
        assertLe(SWAP_GAS, 1_000_000);
        assertEq(hook.limitsWord(), (uint256(SWAP_GAS) << 140) | (uint256(1) << 208));
    }

    function test_constructor_rejectsZero() public {
        vm.expectRevert(HookPluginBase.ZeroModuleRegistry.selector);
        new DoninkCharityHook(address(0), address(vault));
        vm.expectRevert(DoninkCharityHook.ZeroVault.selector);
        new DoninkCharityHook(address(moduleRegistry), address(0));
    }

    // ───────────── onLaunch: success ─────────────

    function test_onLaunch_xMode_configuresPool() public {
        (uint256 cid, address receiver) = _openX();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, address(usdg));
        vm.expectEmit(true, true, true, true, address(hook));
        emit CharityPoolConfigured(
            address(hookC), ctx.poolId, vault.xKeyOf(X_USER), 2, cid, ctx.quote, launchToken, receiver
        );
        address[] memory custody = hookC.launch(address(hook), ctx, _initData(2, cid, receiver), LAUNCH_GAS);
        assertEq(custody.length, 0, "no custody: the plugin holds nothing");
        assertEq(hookC.lastReturnSize(), 64, "empty address[] is exactly 64 bytes");

        DoninkCharityHook.PoolConfig memory cfg = hook.poolConfig(address(hookC), ctx.poolId);
        assertEq(cfg.target, receiver);
        assertEq(cfg.mode, 2);
        assertEq(cfg.charityId, vault.xKeyOf(X_USER));
        assertEq(cfg.campaignId, cid);
        assertEq(Currency.unwrap(cfg.quote), address(usdg));
        assertEq(cfg.launchedAt, block.timestamp);
        assertTrue(hook.isLaunched(address(hookC), ctx.poolId));
    }

    function test_onLaunch_directMode_configuresPool() public {
        (uint256 cid,) = _openDirect();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, NATIVE);
        vm.expectEmit(true, true, true, true, address(hook));
        emit CharityPoolConfigured(address(hookC), ctx.poolId, AARK, 1, cid, ctx.quote, launchToken, aark);
        hookC.launch(address(hook), ctx, _initData(1, cid, aark), LAUNCH_GAS);
        DoninkCharityHook.PoolConfig memory cfg = hook.poolConfig(address(hookC), ctx.poolId);
        assertEq(cfg.target, aark);
        assertEq(cfg.mode, 1);
        assertEq(cfg.charityId, AARK);
    }

    function test_onLaunch_gasIsAtMostHalfTheDeclaredGas() public {
        (uint256 cid, address receiver) = _openX();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, address(usdg));
        hookC.launch(address(hook), ctx, _initData(2, cid, receiver), LAUNCH_GAS);
        assertLe(hookC.lastGasUsed() * 2, LAUNCH_GAS, "declared launch gas >= 2x measured");
    }

    // ───────────── onLaunch: authentication ─────────────

    function test_onLaunch_revertsForUnregisteredHook() public {
        MockHookC rogue = new MockHookC(pm);
        (uint256 cid, address receiver) = _openX();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(rogue, launchToken, address(usdg));
        vm.expectRevert(HookPluginBase.NotRegisteredHook.selector);
        rogue.launch(address(hook), ctx, _initData(2, cid, receiver), LAUNCH_GAS);
    }

    function test_onLaunch_revertsForDirectCaller() public {
        (uint256 cid, address receiver) = _openX();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, address(usdg));
        vm.prank(stranger);
        vm.expectRevert(HookPluginBase.NotRegisteredHook.selector);
        hook.onLaunch(ctx, _initData(2, cid, receiver));
    }

    function test_onLaunch_revertsWhenKeyNamesAnotherHook() public {
        MockHookC other = new MockHookC(pm);
        hookRegistry.setRegistered(address(other), true);
        (uint256 cid, address receiver) = _openX();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, address(usdg)); // key.hooks = hookC
        vm.expectRevert(HookPluginBase.HookMismatch.selector);
        other.launch(address(hook), ctx, _initData(2, cid, receiver), LAUNCH_GAS);
    }

    function test_onLaunch_revertsWhenPoolIdIsNotTheKeyHash() public {
        (uint256 cid, address receiver) = _openX();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, address(usdg));
        ctx.poolId = PoolId.wrap(bytes32(uint256(PoolId.unwrap(ctx.poolId)) ^ 1));
        vm.expectRevert(HookPluginBase.PoolIdMismatch.selector);
        hookC.launch(address(hook), ctx, _initData(2, cid, receiver), LAUNCH_GAS);
    }

    function test_onLaunch_isOneShotPerHookAndPool() public {
        (uint256 cid, address receiver) = _openX();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, address(usdg));
        hookC.launch(address(hook), ctx, _initData(2, cid, receiver), LAUNCH_GAS);
        vm.expectRevert(HookPluginBase.AlreadyLaunched.selector);
        hookC.launch(address(hook), ctx, _initData(2, cid, receiver), LAUNCH_GAS);
        // a second launch cannot re-point the pool either
        (uint256 cid2,) = _openDirect();
        vm.expectRevert(HookPluginBase.AlreadyLaunched.selector);
        hookC.launch(address(hook), ctx, _initData(1, cid2, aark), LAUNCH_GAS);
        assertEq(hook.poolConfig(address(hookC), ctx.poolId).target, receiver);
    }

    // ───────────── onLaunch: init data ─────────────

    function _expectLaunchRevert(bytes4 selector, bytes memory initData) internal {
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, address(usdg));
        vm.expectRevert(selector);
        hookC.launch(address(hook), ctx, initData, LAUNCH_GAS);
        assertFalse(hook.isLaunched(address(hookC), ctx.poolId), "a failed launch leaves nothing behind");
    }

    function test_onLaunch_rejectsBadInitDataLength() public {
        (uint256 cid, address receiver) = _openX();
        _expectLaunchRevert(DoninkCharityHook.BadInitData.selector, "");
        _expectLaunchRevert(DoninkCharityHook.BadInitData.selector, abi.encode(uint8(2), cid));
        _expectLaunchRevert(DoninkCharityHook.BadInitData.selector, abi.encode(uint8(2), cid, receiver, uint256(1)));
    }

    function test_onLaunch_rejectsBadMode() public {
        (uint256 cid, address receiver) = _openX();
        _expectLaunchRevert(DoninkCharityHook.BadMode.selector, _initData(0, cid, receiver));
        _expectLaunchRevert(DoninkCharityHook.BadMode.selector, _initData(3, cid, receiver));
    }

    function test_onLaunch_rejectsZeroPayee() public {
        (uint256 cid,) = _openX();
        _expectLaunchRevert(DoninkCharityHook.ZeroPayee.selector, _initData(2, cid, address(0)));
    }

    function test_onLaunch_rejectsHookPluginOrVaultAsPayee() public {
        (uint256 cid,) = _openX();
        _expectLaunchRevert(DoninkCharityHook.ForbiddenPayee.selector, _initData(2, cid, address(hookC)));
        _expectLaunchRevert(DoninkCharityHook.ForbiddenPayee.selector, _initData(2, cid, address(hook)));
        _expectLaunchRevert(DoninkCharityHook.ForbiddenPayee.selector, _initData(2, cid, address(vault)));
    }

    function test_onLaunch_rejectsUnknownCampaign() public {
        _expectLaunchRevert(DoninkCharityHook.UnknownCampaign.selector, _initData(1, 999, aark));
    }

    function test_onLaunch_rejectsModeThatIsNotTheCampaigns() public {
        (uint256 direct,) = _openDirect();
        (uint256 x, address receiver) = _openX();
        _expectLaunchRevert(DoninkCharityHook.ModeMismatch.selector, _initData(2, direct, aark));
        _expectLaunchRevert(DoninkCharityHook.ModeMismatch.selector, _initData(1, x, receiver));
    }

    function test_onLaunch_rejectsUnverifiedCharityWallet() public {
        (uint256 cid,) = _openDirect();
        // a wallet that is not the campaign's verified wallet
        _expectLaunchRevert(DoninkCharityHook.PayeeMismatch.selector, _initData(1, cid, endaoment));
        _expectLaunchRevert(DoninkCharityHook.PayeeMismatch.selector, _initData(1, cid, stranger));
        // the charity is revoked after the campaign opened
        vm.prank(admin);
        vault.revokeCharity(AARK);
        _expectLaunchRevert(DoninkCharityHook.UnverifiedCharity.selector, _initData(1, cid, aark));
    }

    function test_onLaunch_rejectsAnotherCampaignsReceiver() public {
        (uint256 cid,) = _openX();
        (, address otherReceiver) = vault.openXCampaign(42, ENDAOMENT, 120);
        _expectLaunchRevert(DoninkCharityHook.PayeeMismatch.selector, _initData(2, cid, otherReceiver));
    }

    function test_onLaunch_rejectsPayeeWithoutCode() public {
        bytes32 eoaCharity = keccak256("EIN:eoa");
        vm.prank(admin);
        vault.registerCharity(eoaCharity, stranger, false, bytes32(uint256(1)));
        (uint256 cid,) = vault.openDirectCampaign(eoaCharity);
        _expectLaunchRevert(DoninkCharityHook.PayeeHasNoCode.selector, _initData(1, cid, stranger));
    }

    function test_onLaunch_rejectsSlotWithoutTheCapabilities() public {
        (uint256 cid, address receiver) = _openX();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, address(usdg));
        ctx.caps = 1; // CAP_PAY without CAP_AFTER_SWAP
        vm.expectRevert(DoninkCharityHook.MissingCapabilities.selector);
        hookC.launch(address(hook), ctx, _initData(2, cid, receiver), LAUNCH_GAS);
    }

    function test_onLaunch_rejectsWhenVaultIsNotBoundToThisPlugin() public {
        DoninkCharityHook unbound = new DoninkCharityHook(address(moduleRegistry), address(vault));
        (uint256 cid, address receiver) = _openX();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, address(usdg));
        vm.expectRevert(DoninkCharityHook.VaultNotBound.selector);
        hookC.launch(address(unbound), ctx, _initData(2, cid, receiver), LAUNCH_GAS);
    }

    // ───────────── afterSwapPlugin ─────────────

    function test_afterSwap_paysTheWholeAllotmentToTheTarget() public {
        (PoolId poolId, uint256 cid, address receiver) = _launchX(address(usdg));
        cid;
        IHookPlugin.AfterSwapCtx memory ctx = _swapCtx(poolId, address(usdg), 3_500_000);
        vm.expectEmit(true, true, true, true, address(hook));
        emit CharityFeeRouted(address(hookC), poolId, vault.xKeyOf(X_USER), ctx.quote, receiver, 3_500_000);
        (uint256 rebate, IHookPlugin.Intent[] memory intents) = hookC.afterSwap(address(hook), ctx, SWAP_GAS, 1, false);
        assertEq(rebate, 0);
        assertEq(intents.length, 1);
        assertEq(intents[0].kind, 1, "PAY");
        assertEq(intents[0].to, receiver);
        assertEq(intents[0].amount, 3_500_000, "100% of the allotment, no split");
        assertEq(hookC.lastReturnSize(), 192, "96 + 96 * 1 bytes");
        (uint256 total, uint256 swaps) = hook.poolStats(address(hookC), poolId);
        assertEq(total, 3_500_000);
        assertEq(swaps, 1);
    }

    function test_afterSwap_zeroAllotmentReturnsNoIntent() public {
        (PoolId poolId,,) = _launchX(address(usdg));
        vm.recordLogs();
        (uint256 rebate, IHookPlugin.Intent[] memory intents) =
            hookC.afterSwap(address(hook), _swapCtx(poolId, address(usdg), 0), SWAP_GAS, 1, false);
        assertEq(rebate, 0);
        assertEq(intents.length, 0);
        assertEq(hookC.lastReturnSize(), 96, "96 + 96 * 0 bytes");
        assertEq(vm.getRecordedLogs().length, 0, "nothing routed, nothing logged");
        (uint256 total, uint256 swaps) = hook.poolStats(address(hookC), poolId);
        assertEq(total + swaps, 0);
    }

    function test_afterSwap_lifetimeCountersAccumulatePerPool() public {
        (PoolId usdgPool,,) = _launchX(address(usdg));
        (PoolId ethPool,) = _launchDirect(NATIVE);
        hookC.afterSwap(address(hook), _swapCtx(usdgPool, address(usdg), 10), SWAP_GAS, 1, false);
        hookC.afterSwap(address(hook), _swapCtx(usdgPool, address(usdg), 0), SWAP_GAS, 1, false);
        hookC.afterSwap(address(hook), _swapCtx(usdgPool, address(usdg), 32), SWAP_GAS, 1, false);
        hookC.afterSwap(address(hook), _swapCtx(ethPool, NATIVE, 7 ether), SWAP_GAS, 1, false);
        (uint256 total, uint256 swaps) = hook.poolStats(address(hookC), usdgPool);
        assertEq(total, 42);
        assertEq(swaps, 2, "a zero allotment is not a routed swap");
        (total, swaps) = hook.poolStats(address(hookC), ethPool);
        assertEq(total, 7 ether);
        assertEq(swaps, 1);
    }

    function test_afterSwap_revertsForPoolThatWasNeverLaunched() public {
        IHookPlugin.AfterSwapCtx memory ctx = _swapCtx(PoolId.wrap(keccak256("nope")), address(usdg), 1);
        vm.expectRevert(HookPluginBase.NotLaunched.selector);
        hookC.afterSwap(address(hook), ctx, SWAP_GAS, 1, false);
    }

    function test_afterSwap_stateIsKeyedByHookAndPool() public {
        (PoolId poolId,,) = _launchX(address(usdg));
        // another registered hook, and a plain caller, cannot act on hookC's pool
        MockHookC other = new MockHookC(pm);
        hookRegistry.setRegistered(address(other), true);
        IHookPlugin.AfterSwapCtx memory ctx = _swapCtx(poolId, address(usdg), 5);
        vm.expectRevert(HookPluginBase.NotLaunched.selector);
        other.afterSwap(address(hook), ctx, SWAP_GAS, 1, false);
        vm.prank(stranger);
        vm.expectRevert(HookPluginBase.NotLaunched.selector);
        hook.afterSwapPlugin(ctx);
        (uint256 total,) = hook.poolStats(address(other), poolId);
        assertEq(total, 0);
    }

    function test_afterSwap_makesNoExternalCall() public {
        (PoolId poolId,,) = _launchX(address(usdg));
        IHookPlugin.AfterSwapCtx memory ctx = _swapCtx(poolId, address(usdg), 1e6);
        vm.startStateDiffRecording();
        vm.prank(address(hookC));
        hook.afterSwapPlugin(ctx);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        for (uint256 i = 0; i < accesses.length; ++i) {
            assertTrue(accesses[i].accessor != address(hook), "the plugin touched another account");
        }
        // and it keeps working when every contract it knows is gone
        vm.etch(address(vault), hex"fe");
        vm.etch(address(moduleRegistry), hex"fe");
        vm.etch(address(hookRegistry), hex"fe");
        (, IHookPlugin.Intent[] memory intents) = hookC.afterSwap(address(hook), ctx, SWAP_GAS, 1, false);
        assertEq(intents[0].amount, 1e6);
    }

    function test_afterSwap_keepsPayingTheLaunchTargetAfterRevocation() public {
        (PoolId poolId,) = _launchDirect(address(usdg));
        vm.prank(admin);
        vault.revokeCharity(AARK);
        (, IHookPlugin.Intent[] memory intents) =
            hookC.afterSwap(address(hook), _swapCtx(poolId, address(usdg), 9), SWAP_GAS, 1, false);
        assertEq(intents[0].to, aark, "the route is fixed at launch; nobody can re-point it");
    }

    function test_afterSwap_gasIsAtMostHalfTheDeclaredGas() public {
        (PoolId poolId,,) = _launchX(address(usdg));
        // first swap: every slot is cold and the counters go from zero to non-zero (the worst case)
        hookC.afterSwap(address(hook), _swapCtx(poolId, address(usdg), 1e6), SWAP_GAS, 1, false);
        assertLe(hookC.lastGasUsed() * 2, SWAP_GAS, "declared gas >= 2x measured (cold)");
        hookC.afterSwap(address(hook), _swapCtx(poolId, address(usdg), type(uint256).max), SWAP_GAS, 1, false);
        assertLe(hookC.lastGasUsed() * 2, SWAP_GAS, "declared gas >= 2x measured (max input)");
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_afterSwap_neverRevertsAndStaysWithinAvailable(
        uint256 available,
        uint256 quoteNotional,
        uint256 feeTotal,
        uint256 rebatesBefore,
        int256 delta,
        uint160 sqrtPrice,
        int24 tick,
        uint8 flags,
        address sender
    ) public {
        (PoolId poolId,, address receiver) = _launchX(address(usdg));
        IHookPlugin.AfterSwapCtx memory ctx = _swapCtx(poolId, address(usdg), available);
        ctx.quoteNotional = quoteNotional;
        ctx.feeTotal = feeTotal;
        ctx.rebatesBefore = rebatesBefore;
        ctx.potCredited = feeTotal;
        ctx.sqrtPriceX96After = sqrtPrice;
        ctx.tickAfter = tick;
        ctx.sender = sender;
        ctx.origin = sender;
        ctx.hint = sender;
        ctx.isBuy = flags & 1 != 0;
        ctx.exactInput = flags & 2 != 0;
        ctx.quoteIsUnspecified = flags & 4 != 0;
        ctx.floorFill = flags & 8 != 0;
        ctx.delta = BalanceDelta.wrap(delta);
        // the harness itself enforces: exact gas, exact size, PAY only, rebate + sum(intents) <= available
        (uint256 rebate, IHookPlugin.Intent[] memory intents) = hookC.afterSwap(address(hook), ctx, SWAP_GAS, 1, false);
        assertEq(rebate, 0);
        uint256 expected = available > type(uint128).max ? type(uint128).max : available;
        if (available == 0) {
            assertEq(intents.length, 0);
        } else {
            assertEq(intents.length, 1);
            assertEq(intents[0].to, receiver);
            assertEq(intents[0].amount, expected, "the whole allotment, never more");
        }
        (uint256 total,) = hook.poolStats(address(hookC), poolId);
        assertEq(total, expected);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_afterSwap_countersEqualTheSumRouted(uint96[8] memory amounts) public {
        (PoolId poolId,,) = _launchX(NATIVE);
        uint256 sum = 0;
        uint256 routed = 0;
        for (uint256 i = 0; i < amounts.length; ++i) {
            (, IHookPlugin.Intent[] memory intents) =
                hookC.afterSwap(address(hook), _swapCtx(poolId, NATIVE, amounts[i]), SWAP_GAS, 1, false);
            for (uint256 j = 0; j < intents.length; ++j) {
                sum += intents[j].amount;
            }
            if (amounts[i] != 0) routed++;
        }
        (uint256 total, uint256 swaps) = hook.poolStats(address(hookC), poolId);
        assertEq(total, sum);
        assertEq(swaps, routed);
    }

    /// @notice The approved fee model, as arithmetic: a 1% base fee on the swap volume, of which 35% (0.35% of the
    ///         volume) is the charity share, 35% BananaLabs' and the rest (30% plus dust) Hookit's. Hook C does the
    ///         split; the plugin's part is that the charity share it is allotted leaves whole.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_feeModel_splitAndRounding(uint128 volume) public {
        uint256 fee = uint256(volume) * 100 / 10_000;
        uint256 charity = fee * 3_500 / 10_000;
        uint256 bananaLabs = fee * 3_500 / 10_000;
        uint256 hookit = fee - charity - bananaLabs;
        assertEq(charity + bananaLabs + hookit, fee, "nothing is created or lost by the split");
        assertLe(charity * 10_000, uint256(volume) * 35, "the charity share never exceeds 0.35% of the volume");
        assertLt(uint256(volume) * 35 - charity * 10_000, 3 * 10_000, "rounding costs the charity less than 2 wei");
        assertGe(hookit, fee * 3_000 / 10_000, "rounding dust goes to Hookit, never out of the charity share");

        (PoolId poolId,, address receiver) = _launchX(address(usdg));
        (, IHookPlugin.Intent[] memory intents) =
            hookC.afterSwap(address(hook), _swapCtx(poolId, address(usdg), charity), SWAP_GAS, 1, false);
        uint256 paid = intents.length == 0 ? 0 : intents[0].amount;
        assertEq(paid, charity, "the plugin keeps nothing and splits nothing");
        if (paid != 0) assertEq(intents[0].to, receiver);
    }

    // ───────────── the callbacks this plugin does not use ─────────────

    function test_unusedCallbacks_areAuthenticatedNoOpsWithExactShapes() public {
        (PoolId poolId,,) = _launchX(address(usdg));
        bytes[9] memory calls = _unusedCalls(poolId);
        uint256[9] memory sizes = [uint256(0), 0, 64, 96, 64, 96, 160, 64, 96];
        for (uint256 i = 0; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = hookC.callRaw(address(hook), calls[i], 50_000);
            assertTrue(ok, "launched pool: the no-op succeeds");
            assertEq(ret.length, sizes[i], "exact return shape");
            for (uint256 j = 0; j < ret.length; j += 32) {
                uint256 word;
                assembly {
                    word := mload(add(add(ret, 0x20), j))
                }
                // every word is zero except the offset of an empty intent array (0x40 at word 1 of a 96-byte return)
                assertEq(word, ret.length == 96 && j == 32 ? 0x40 : 0);
            }
        }
        // not launched: every one of them refuses, for hookC's unknown pool and for a stranger
        calls = _unusedCalls(PoolId.wrap(keccak256("unknown")));
        for (uint256 i = 0; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = hookC.callRaw(address(hook), calls[i], 50_000);
            assertFalse(ok);
            assertEq(bytes4(ret), HookPluginBase.NotLaunched.selector);
        }
        calls = _unusedCalls(poolId);
        for (uint256 i = 0; i < calls.length; ++i) {
            vm.prank(stranger);
            (bool ok,) = address(hook).call(calls[i]);
            assertFalse(ok, "authenticate first");
        }
    }

    function _unusedCalls(PoolId poolId) internal pure returns (bytes[9] memory calls) {
        IHookPlugin.InitCtx memory init;
        init.poolId = poolId;
        IHookPlugin.LiquidityCtx memory liq;
        liq.poolId = poolId;
        IHookPlugin.AfterLiquidityCtx memory afterLiq;
        afterLiq.poolId = poolId;
        IHookPlugin.SwapCtx memory swap;
        swap.poolId = poolId;
        IHookPlugin.DonateCtx memory donate;
        donate.poolId = poolId;
        calls[0] = abi.encodeCall(IHookPlugin.beforeInitializePlugin, (init));
        calls[1] = abi.encodeCall(IHookPlugin.afterInitializePlugin, (init));
        calls[2] = abi.encodeCall(IHookPlugin.beforeAddLiquidityPlugin, (liq));
        calls[3] = abi.encodeCall(IHookPlugin.afterAddLiquidityPlugin, (afterLiq));
        calls[4] = abi.encodeCall(IHookPlugin.beforeRemoveLiquidityPlugin, (liq));
        calls[5] = abi.encodeCall(IHookPlugin.afterRemoveLiquidityPlugin, (afterLiq));
        calls[6] = abi.encodeCall(IHookPlugin.beforeSwapPlugin, (swap));
        calls[7] = abi.encodeCall(IHookPlugin.beforeDonatePlugin, (donate));
        calls[8] = abi.encodeCall(IHookPlugin.afterDonatePlugin, (donate));
    }

    // ───────────── successor extension ─────────────

    function test_migrate_onlyTheModuleRegistry_andChangesNothing() public {
        (PoolId poolId,, address receiver) = _launchX(address(usdg));
        vm.prank(stranger);
        vm.expectRevert(HookPluginBase.NotModuleRegistry.selector);
        hook.migrate("");
        vm.prank(admin);
        vm.expectRevert(HookPluginBase.NotModuleRegistry.selector);
        hook.migrate(abi.encode(poolId, stranger));
        moduleRegistry.callMigrate(address(hook), abi.encode(poolId, stranger));
        assertEq(hook.poolConfig(address(hookC), poolId).target, receiver, "nothing to migrate, nothing changed");
    }

    function test_holdsNoFunds_refusesEth() public {
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        (bool ok,) = address(hook).call{value: 1 ether}("");
        assertFalse(ok, "no receive, no payable function");
        assertEq(address(hook).balance, 0);
    }

    // ───────────── end to end with the harness settling PAY as claims ─────────────

    function test_e2e_xMode_usdg_swapToClaimWallet() public {
        (PoolId poolId, uint256 cid, address receiver) = _launchX(address(usdg));
        // hook C holds the pool's fee claims
        usdg.mint(address(this), 10e6);
        usdg.approve(address(pm), 10e6);
        pm.mintClaims(address(hookC), address(usdg), 10e6);
        uint256 id = uint256(uint160(address(usdg)));

        hookC.afterSwap(address(hook), _swapCtx(poolId, address(usdg), 3_500_000), SWAP_GAS, 1, true);
        hookC.afterSwap(address(hook), _swapCtx(poolId, address(usdg), 1_500_000), SWAP_GAS, 1, true);
        assertEq(pm.balanceOf(receiver, id), 5e6, "PAY settles as ERC-6909 claims on the receiver");
        assertEq(pm.balanceOf(address(hook), id), 0, "the plugin never holds anything");
        assertEq(usdg.balanceOf(address(hook)), 0);

        // anyone forwards: claims are redeemed and the campaign is credited with what arrived
        vm.prank(stranger);
        assertEq(vault.forward(cid, address(usdg), true), 5e6);
        assertEq(vault.balanceOf(cid, address(usdg)), 5e6);
        assertEq(pm.balanceOf(receiver, id), 0);

        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(stranger);
        vault.withdraw(cid, address(usdg));
        assertEq(usdg.balanceOf(claimWallet), 5e6);
        assertEq(usdg.balanceOf(address(vault)), 0);
    }

    function test_e2e_xMode_native_sunsetToFallback() public {
        (PoolId poolId, uint256 cid, address receiver) = _launchX(NATIVE);
        pm.mintClaims{value: 2 ether}(address(hookC), NATIVE, 2 ether);
        hookC.afterSwap(address(hook), _swapCtx(poolId, NATIVE, 2 ether), SWAP_GAS, 1, true);
        assertEq(pm.balanceOf(receiver, 0), 2 ether);
        assertEq(vault.forward(cid, NATIVE, true), 2 ether);
        vm.warp(block.timestamp + 90 days);
        vault.sweepToFallback(cid, NATIVE);
        assertEq(endaoment.balance, 2 ether, "unclaimed funds go to the pre-named fallback only");
    }

    function test_e2e_directMode_claimsLandOnTheVerifiedCharityWallet() public {
        (PoolId poolId,) = _launchDirect(address(usdg));
        usdg.mint(address(this), 1e6);
        usdg.approve(address(pm), 1e6);
        pm.mintClaims(address(hookC), address(usdg), 1e6);
        hookC.afterSwap(address(hook), _swapCtx(poolId, address(usdg), 1e6), SWAP_GAS, 1, true);
        assertEq(pm.balanceOf(aark, uint256(uint160(address(usdg)))), 1e6);
    }
}
