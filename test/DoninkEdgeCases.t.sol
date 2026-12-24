// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {DoninkBase} from "./Base.t.sol";
import {IHookPlugin} from "../src/interfaces/IHookPlugin.sol";
import {DoninkCharityVault} from "../src/DoninkCharityVault.sol";
import {DoninkCharityHook} from "../src/DoninkCharityHook.sol";
import {HookPluginBase} from "../src/base/HookPluginBase.sol";
import {DoninkTransfer} from "../src/libraries/DoninkTransfer.sol";
import {DoninkTestToken} from "./mocks/Mocks.sol";

/// @notice A token that calls out on every transfer, as ERC-777 does, and lets the callee try to re-enter the vault.
contract CallbackToken is DoninkTestToken {
    address public target;
    bytes public payload;
    uint256 public attempts;
    uint256 public refused;

    constructor() DoninkTestToken(18, 0) {}

    function arm(address target_, bytes calldata payload_) external {
        target = target_;
        payload = payload_;
    }

    function _move(address from, address to, uint256 amount) internal override returns (bool) {
        if (target != address(0)) {
            ++attempts;
            (bool ok, bytes memory ret) = target.call(payload);
            if (!ok && bytes4(ret) == DoninkCharityVault.Reentrancy.selector) ++refused;
        }
        return super._move(from, to, amount);
    }
}

/// @notice Inputs the implementation did not obviously consider: failed launches retried, shared campaigns, the exact
///         second of every deadline, a hijacked bind, re-entrant tokens, and an unusable PoolManager.
contract DoninkEdgeCasesTest is DoninkBase {
    function _claims(address to, address currency, uint256 amount) internal {
        if (amount == 0) return;
        if (currency == NATIVE) {
            vm.deal(address(this), amount);
            pm.mintClaims{value: amount}(to, currency, amount);
        } else {
            usdg.mint(address(this), amount);
            usdg.approve(address(pm), amount);
            pm.mintClaims(to, currency, amount);
        }
    }

    function _fundX(uint256 xUserId, uint256 amount) internal returns (uint256 cid) {
        address receiver;
        (cid, receiver) = vault.openXCampaign(xUserId, ENDAOMENT, 0);
        usdg.mint(receiver, amount);
        vault.forward(cid, address(usdg), false);
    }

    // ───────────── plugin: launch ─────────────

    /// forge-config: default.fuzz.runs = 500
    function testFuzz_launch_onlyTheCampaignsOwnReceiverIsAccepted_andAFailureLeavesNoTrace(address payee) public {
        (uint256 cid, address receiver) = _openX();
        vm.assume(payee != receiver && payee != address(0));
        vm.assume(payee != address(hookC) && payee != address(hook) && payee != address(vault));
        assumeNotPrecompile(payee);
        assumeNotForgeAddress(payee);
        if (payee.code.length == 0) vm.etch(payee, hex"00"); // so that only the route check can refuse it
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, address(usdg));
        vm.expectRevert(DoninkCharityHook.PayeeMismatch.selector);
        hookC.launch(address(hook), ctx, _initData(2, cid, payee), LAUNCH_GAS);
        assertFalse(hook.isLaunched(address(hookC), ctx.poolId), "a failed launch is not a launch");
        assertEq(hook.poolConfig(address(hookC), ctx.poolId).target, address(0));

        // the one-shot flag was rolled back with the failure, so the corrected launch works
        hookC.launch(address(hook), ctx, _initData(2, cid, receiver), LAUNCH_GAS);
        assertEq(hook.poolConfig(address(hookC), ctx.poolId).target, receiver);
    }

    /// @dev 96 bytes, the right length, but words that do not fit their types must not be truncated into valid ones.
    function test_launch_rejectsDirtyInitDataWords() public {
        (uint256 cid, address receiver) = _openX();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, address(usdg));
        vm.expectRevert();
        hookC.launch(address(hook), ctx, abi.encode(uint256(256 + 2), cid, receiver), LAUNCH_GAS);
        vm.expectRevert();
        hookC.launch(
            address(hook), ctx, abi.encode(uint256(2), cid, uint256(uint160(receiver)) | (1 << 160)), LAUNCH_GAS
        );
        assertFalse(hook.isLaunched(address(hookC), ctx.poolId));
    }

    function test_launch_rejectsACharityWithTheSameWalletButRevoked() public {
        bytes32 twin = keccak256("EIN:twin");
        vm.prank(admin);
        vault.registerCharity(twin, aark, false, bytes32(0));
        (uint256 cid,) = vault.openDirectCampaign(twin);
        vm.prank(admin);
        vault.revokeCharity(twin);
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, address(usdg));
        // the wallet is still verified under AARK; this campaign's own charity is not
        vm.expectRevert(DoninkCharityHook.UnverifiedCharity.selector);
        hookC.launch(address(hook), ctx, _initData(1, cid, aark), LAUNCH_GAS);
    }

    function test_launch_registryStatusIsCheckedAtLaunchOnly() public {
        (PoolId poolId,,) = _launchX(address(usdg));
        hookRegistry.setRegistered(address(hookC), false);
        // a swap makes no registry read, so a launched pool keeps paying its charity
        (, IHookPlugin.Intent[] memory intents) =
            hookC.afterSwap(address(hook), _swapCtx(poolId, address(usdg), 7), SWAP_GAS, 1, false);
        assertEq(intents[0].amount, 7);
        // but a new launch from the same hook is refused
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, makeAddr("token2"), address(usdg));
        vm.expectRevert(HookPluginBase.NotRegisteredHook.selector);
        hookC.launch(address(hook), ctx, _initData(1, 1, aark), LAUNCH_GAS);
    }

    // ───────────── plugin: 100% routing, settled ─────────────

    /// @dev The whole 0.35% slot share of each swap ends as claims on the target: hook C is left with exactly zero.
    /// forge-config: default.fuzz.runs = 500
    function testFuzz_routing_everyWeiOfTheCharityShareReachesTheTarget(
        uint96[6] memory volumes,
        bool native,
        bool direct
    ) public {
        address quote = native ? NATIVE : address(usdg);
        PoolId poolId;
        uint256 cid;
        address target;
        if (direct) {
            (poolId, cid) = _launchDirect(quote);
            target = aark;
        } else {
            (poolId, cid, target) = _launchX(quote);
        }
        uint256 sum;
        uint256 paying;
        for (uint256 i = 0; i < volumes.length; ++i) {
            uint256 share = uint256(volumes[i]) * 35 / 10_000; // hook C's rounding, always down
            _claims(address(hookC), quote, share);
            (uint256 rebate, IHookPlugin.Intent[] memory intents) =
                hookC.afterSwap(address(hook), _swapCtx(poolId, quote, share), SWAP_GAS, 1, true);
            assertEq(rebate, 0, "the charity share is never rebated");
            assertEq(intents.length, share == 0 ? 0 : 1, "never split");
            sum += share;
            if (share != 0) ++paying;
        }
        uint256 id = uint256(uint160(quote));
        assertEq(pm.balanceOf(target, id), sum, "100% on the target");
        assertEq(pm.balanceOf(address(hookC), id), 0, "nothing left behind");
        assertEq(pm.balanceOf(address(hook), id), 0, "nothing on the plugin");
        (uint256 routed, uint256 swaps) = hook.poolStats(address(hookC), poolId);
        assertEq(routed, sum);
        assertEq(swaps, paying);

        if (!direct && sum != 0) {
            assertEq(vault.forward(cid, quote, true), sum, "and 100% is credited to the campaign");
            assertEq(vault.balanceOf(cid, quote), sum);
        }
    }

    function test_routing_twoPoolsOneCampaign_countersStaySeparate_escrowIsShared() public {
        (PoolId a, uint256 cid, address receiver) = _launchX(address(usdg));
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, makeAddr("token2"), address(usdg));
        hookC.launch(address(hook), ctx, _initData(2, cid, receiver), LAUNCH_GAS);
        _claims(address(hookC), address(usdg), 30);
        hookC.afterSwap(address(hook), _swapCtx(a, address(usdg), 10), SWAP_GAS, 1, true);
        hookC.afterSwap(address(hook), _swapCtx(ctx.poolId, address(usdg), 20), SWAP_GAS, 1, true);
        (uint256 routedA,) = hook.poolStats(address(hookC), a);
        (uint256 routedB,) = hook.poolStats(address(hookC), ctx.poolId);
        assertEq(routedA, 10);
        assertEq(routedB, 20);
        assertEq(vault.forward(cid, address(usdg), true), 30);
    }

    /// @dev Neither the pause nor any registry change interrupts a launched pool.
    function test_routing_continuesWhilePausedAndAfterRevocation() public {
        (PoolId poolId, uint256 cid,) = _launchX(address(usdg));
        vm.startPrank(admin);
        vault.setIntakePaused(true);
        vault.revokeCharity(ENDAOMENT);
        vm.stopPrank();
        _claims(address(hookC), address(usdg), 99);
        hookC.afterSwap(address(hook), _swapCtx(poolId, address(usdg), 99), SWAP_GAS, 1, true);
        assertEq(vault.forward(cid, address(usdg), true), 99);
    }

    /// @dev Immutable and custody-free by construction: the plugin's code holds no instruction that could move value,
    ///      delegate, deploy or destroy. (0xf1 CALL, 0xf2 CALLCODE, 0xf4 DELEGATECALL, 0xf0/0xf5 CREATE, 0xff.)
    function test_plugin_codeCannotMoveValueDelegateOrDestroy() public view {
        bytes memory code = address(hook).code;
        for (uint256 i = 0; i < code.length; ++i) {
            uint8 op = uint8(code[i]);
            if (op >= 0x60 && op <= 0x7f) {
                i += op - 0x5f; // skip PUSH data
                continue;
            }
            assertTrue(
                op != 0xf0 && op != 0xf1 && op != 0xf2 && op != 0xf4 && op != 0xf5 && op != 0xff, "forbidden opcode"
            );
        }
    }

    // ───────────── vault: who may call ─────────────

    /// forge-config: default.fuzz.runs = 300
    function testFuzz_admin_everyAdminFunctionRefusesEveryoneElse(address caller) public {
        vm.assume(caller != admin && caller != address(0)); // nobody can send from the zero address
        (uint256 cid,) = _openX();
        bytes[] memory calls = new bytes[](9);
        calls[0] = abi.encodeCall(vault.transferRegistryAdmin, (caller));
        calls[1] = abi.encodeCall(vault.registerCharity, (keccak256("mine"), caller, true, bytes32(0)));
        calls[2] = abi.encodeCall(vault.revokeCharity, (AARK));
        calls[3] = abi.encodeCall(vault.setFallbackEligible, (AARK, true));
        calls[4] = abi.encodeCall(vault.bindPlugin, (caller));
        calls[5] = abi.encodeCall(vault.setIntakePaused, (true));
        calls[6] = abi.encodeCall(vault.creditSurplus, (cid, address(usdg)));
        calls[7] = abi.encodeCall(vault.bindClaimWallet, (X_USER, caller));
        calls[8] = abi.encodeCall(vault.cancelPendingBind, (X_USER));
        for (uint256 i = 0; i < calls.length; ++i) {
            vm.prank(caller);
            (bool ok, bytes memory ret) = address(vault).call(calls[i]);
            assertFalse(ok);
            assertEq(bytes4(ret), DoninkCharityVault.NotRegistryAdmin.selector);
        }
        vm.prank(caller);
        vm.expectRevert(DoninkCharityVault.NotPendingRegistryAdmin.selector);
        vault.acceptRegistryAdmin();
    }

    function test_unknownCampaign_everyEntryPointReverts() public {
        bytes[] memory calls = new bytes[](5);
        calls[0] = abi.encodeCall(vault.forward, (1, NATIVE, false));
        calls[1] = abi.encodeCall(vault.disburse, (1, NATIVE));
        calls[2] = abi.encodeCall(vault.withdraw, (1, NATIVE));
        calls[3] = abi.encodeCall(vault.sweepToFallback, (1, NATIVE));
        calls[4] = abi.encodeCall(vault.donate, (0, address(usdg), 1));
        for (uint256 i = 0; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = address(vault).call(calls[i]);
            assertFalse(ok);
            assertEq(bytes4(ret), DoninkCharityVault.UnknownCampaign.selector);
        }
        assertFalse(vault.isSweepable(1));
        assertFalse(vault.isWithdrawable(1));
    }

    /// forge-config: default.fuzz.runs = 300
    function testFuzz_openX_onlyAFallbackEligibleVerifiedCharity(bytes32 fallbackId) public {
        vm.assume(fallbackId != ENDAOMENT);
        vm.expectRevert(
            fallbackId == AARK
                ? DoninkCharityVault.FallbackNotEligible.selector
                : DoninkCharityVault.CharityNotVerified.selector
        );
        vault.openXCampaign(X_USER, fallbackId, 90);
        // verified is not enough: the separate flag decides
        vm.expectRevert(DoninkCharityVault.FallbackNotEligible.selector);
        vault.openXCampaign(X_USER, AARK, 90);
        assertEq(vault.campaignCount(), 0);
    }

    // ───────────── vault: 48 hours, the hijack, the sunset ─────────────

    /// forge-config: default.fuzz.runs = 500
    function testFuzz_claim_timelockIsExactly48Hours(uint256 wait, uint128 amount) public {
        amount = uint128(bound(amount, 1, type(uint128).max));
        uint256 cid = _fundX(X_USER, amount);
        uint256 boundAt = vm.getBlockTimestamp();
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet);
        wait = bound(wait, 0, 96 hours);
        vm.warp(boundAt + wait);
        assertEq(vault.isWithdrawable(cid), wait >= 48 hours);
        if (wait < 48 hours) {
            vm.expectRevert(
                abi.encodeWithSelector(DoninkCharityVault.ClaimTimelocked.selector, uint64(boundAt + 48 hours))
            );
            vault.withdraw(cid, address(usdg));
            assertEq(usdg.balanceOf(claimWallet), 0);
            assertEq(vault.balanceOf(cid, address(usdg)), amount);
        } else {
            vm.prank(stranger);
            assertEq(vault.withdraw(cid, address(usdg)), amount);
            assertEq(usdg.balanceOf(claimWallet), amount);
            assertEq(usdg.balanceOf(stranger), 0, "the caller gains nothing");
        }
    }

    /// @dev A hijacker's wallet is recorded; the admin cancels in the last second; the rebind serves a full new
    ///      timelock and does not inherit the old one.
    function test_claim_hijackCancelledInTheLastSecond_rebindServesAFullTimelock() public {
        address hijacker = makeAddr("hijacker");
        uint256 cid = _fundX(X_USER, 500e6);
        uint256 t0 = vm.getBlockTimestamp();
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, hijacker);

        vm.warp(t0 + 48 hours - 1);
        vm.prank(hijacker);
        vm.expectRevert(abi.encodeWithSelector(DoninkCharityVault.ClaimTimelocked.selector, uint64(t0 + 48 hours)));
        vault.withdraw(cid, address(usdg));
        vm.startPrank(admin);
        vault.cancelPendingBind(X_USER);
        vm.expectRevert(DoninkCharityVault.NoClaimBound.selector); // cancelling twice
        vault.cancelPendingBind(X_USER);
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.stopPrank();

        vm.warp(t0 + 48 hours); // the hijacker's unlock time: it means nothing now
        vm.expectRevert(abi.encodeWithSelector(DoninkCharityVault.ClaimTimelocked.selector, uint64(t0 + 96 hours - 1)));
        vault.withdraw(cid, address(usdg));
        vm.warp(t0 + 96 hours - 1);
        vault.withdraw(cid, address(usdg));
        assertEq(usdg.balanceOf(claimWallet), 500e6);
        assertEq(usdg.balanceOf(hijacker), 0);
    }

    function test_claim_bindCoversEveryCampaignOfTheProfile_andNoOtherProfile() public {
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet); // before any campaign exists
        uint256 a = _fundX(X_USER, 1);
        uint256 b = _fundX(X_USER, 2);
        uint256 other = _fundX(X_USER + 1, 4);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vault.withdraw(a, address(usdg));
        vault.withdraw(b, address(usdg));
        vm.expectRevert(DoninkCharityVault.NoClaimBound.selector);
        vault.withdraw(other, address(usdg));
        assertEq(usdg.balanceOf(claimWallet), 3);
        assertEq(vault.balanceOf(other, address(usdg)), 4);
        // a final claim keeps the profile's campaigns out of the sweep for good
        vm.warp(vm.getBlockTimestamp() + 3650 days);
        vm.expectRevert(DoninkCharityVault.ClaimedBeforeSunset.selector);
        vault.sweepToFallback(a, address(usdg));
    }

    /// forge-config: default.fuzz.runs = 500
    function testFuzz_sweep_onlyFromTheSunset_onlyToTheFallback(uint32 sunsetDays, uint256 wait, uint128 amount)
        public
    {
        sunsetDays = uint32(bound(sunsetDays, 90, 180));
        amount = uint128(bound(amount, 1, type(uint128).max));
        (uint256 cid, address receiver) = vault.openXCampaign(X_USER, ENDAOMENT, sunsetDays);
        uint256 sunset = vm.getBlockTimestamp() + uint256(sunsetDays) * 1 days;
        assertEq(vault.campaign(cid).sunsetAt, sunset);
        usdg.mint(receiver, amount);
        vault.forward(cid, address(usdg), false);
        wait = bound(wait, 0, 200 days);
        vm.warp(vm.getBlockTimestamp() + wait);
        assertEq(vault.isSweepable(cid), vm.getBlockTimestamp() >= sunset);
        vm.prank(admin); // not even the admin sweeps early, or receives anything
        if (vm.getBlockTimestamp() < sunset) {
            vm.expectRevert(abi.encodeWithSelector(DoninkCharityVault.SunsetNotReached.selector, uint64(sunset)));
            vault.sweepToFallback(cid, address(usdg));
            assertEq(vault.balanceOf(cid, address(usdg)), amount);
        } else {
            assertEq(vault.sweepToFallback(cid, address(usdg)), amount);
            assertEq(usdg.balanceOf(endaoment), amount);
        }
        assertEq(usdg.balanceOf(admin), 0);
    }

    /// @dev A bind one second before the sunset counts; the same bind at the sunset does not.
    function test_sweep_bindOneSecondBeforeTheSunsetProtectsTheClaim() public {
        uint256 a = _fundX(X_USER, 10);
        uint256 b = _fundX(X_USER + 1, 20);
        uint256 sunset = vault.campaign(a).sunsetAt;
        vm.warp(sunset - 1);
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.warp(sunset);
        vm.prank(admin);
        vault.bindClaimWallet(X_USER + 1, claimWallet);
        vm.expectRevert(DoninkCharityVault.ClaimedBeforeSunset.selector);
        vault.sweepToFallback(a, address(usdg));
        vault.sweepToFallback(b, address(usdg));
        vm.warp(sunset - 1 + 48 hours);
        vault.withdraw(a, address(usdg));
        assertEq(usdg.balanceOf(claimWallet), 10);
        assertEq(usdg.balanceOf(endaoment), 20);
    }

    /// @dev After a late bind matures both exits are open. Whichever runs first pays; the other finds nothing.
    function test_lateBind_theBalanceIsPaidOnce() public {
        uint256 cid = _fundX(X_USER, 10);
        vm.warp(vault.campaign(cid).sunsetAt);
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        assertTrue(vault.isSweepable(cid) && vault.isWithdrawable(cid));
        vault.withdraw(cid, address(usdg));
        vm.expectRevert(DoninkCharityVault.NothingToPay.selector);
        vault.sweepToFallback(cid, address(usdg));
        vm.expectRevert(DoninkCharityVault.NothingToPay.selector);
        vault.withdraw(cid, address(usdg));
        assertEq(usdg.balanceOf(claimWallet) + usdg.balanceOf(endaoment), 10);
        assertEq(vault.payoutCount(cid), 1);
    }

    // ───────────── vault: tokens and receivers ─────────────

    function test_reentrantToken_cannotDoubleCreditOrDoublePay() public {
        CallbackToken token = new CallbackToken();
        (uint256 cid, address receiver) = _openDirect();
        token.mint(donor, 100);
        vm.prank(donor);
        token.approve(address(vault), 100);

        token.arm(address(vault), abi.encodeCall(vault.forward, (cid, address(token), false)));
        vm.prank(donor);
        assertEq(vault.donate(cid, address(token), 60), 60);
        token.mint(receiver, 40);
        assertEq(vault.forward(cid, address(token), false), 40);
        token.arm(address(vault), abi.encodeCall(vault.disburse, (cid, address(token))));
        assertEq(vault.disburse(cid, address(token)), 100);

        assertEq(token.attempts(), 3, "every transfer tried to re-enter");
        assertEq(token.refused(), 3, "and the guard refused every one");
        assertEq(token.balanceOf(aark), 100);
        assertEq(vault.totalLiabilities(address(token)), 0);
        assertEq(vault.payoutCount(cid), 1);
    }

    function test_forward_ofAnEmptyReceiver_creditsNothing() public {
        (uint256 cid,) = _openX();
        assertEq(vault.forward(cid, NATIVE, true), 0);
        assertEq(vault.forward(cid, address(usdg), true), 0);
        assertEq(vault.totalCredited(cid, NATIVE) + vault.totalCredited(cid, address(usdg)), 0);
    }

    function test_forward_aCurrencyWithoutCodeReverts() public {
        (uint256 cid,) = _openX();
        vm.expectRevert(DoninkTransfer.TokenHasNoCode.selector);
        vault.forward(cid, makeAddr("no token here"), false);
    }

    /// @dev A PoolManager that stops answering cannot trap ETH or tokens already on the receiver.
    function test_forward_withoutRedeeming_neverTouchesThePoolManager() public {
        (uint256 cid, address receiver) = _openX();
        usdg.mint(receiver, 5);
        vm.deal(receiver, 6);
        vm.etch(address(pm), hex"5f5ffd");
        vm.expectRevert();
        vault.forward(cid, address(usdg), true);
        assertEq(vault.forward(cid, address(usdg), false), 5);
        assertEq(vault.forward(cid, NATIVE, false), 6);
    }

    /// @dev The way out the README gives a direct-mode charity: move the claims to its campaign's receiver.
    function test_directMode_claimsBecomeTokensThroughTheCampaignReceiver() public {
        (PoolId poolId, uint256 cid) = _launchDirect(address(usdg));
        _claims(address(hookC), address(usdg), 350);
        hookC.afterSwap(address(hook), _swapCtx(poolId, address(usdg), 350), SWAP_GAS, 1, true);
        address receiver = vault.campaign(cid).receiver;
        vm.prank(aark);
        pm.transfer(receiver, uint256(uint160(address(usdg))), 350);
        vm.startPrank(stranger);
        assertEq(vault.forward(cid, address(usdg), true), 350);
        assertEq(vault.disburse(cid, address(usdg)), 350);
        vm.stopPrank();
        assertEq(usdg.balanceOf(aark), 350);
    }

    /// @dev One campaign's blocked recipient cannot hold up another campaign in the same currency.
    function test_blockedRecipient_doesNotHoldUpOtherCampaigns() public {
        bytes32 broken = keccak256("EIN:broken");
        address refuses = address(new DoninkTestToken(18, 0)); // has code, no receive()
        vm.prank(admin);
        vault.registerCharity(broken, refuses, false, bytes32(0));
        (uint256 a,) = vault.openDirectCampaign(broken);
        (uint256 b,) = _openDirect();
        vm.deal(donor, 3 ether);
        vm.startPrank(donor);
        vault.donateNative{value: 1 ether}(a);
        vault.donateNative{value: 2 ether}(b);
        vm.stopPrank();
        vm.expectRevert(DoninkTransfer.NativeTransferFailed.selector);
        vault.disburse(a, NATIVE);
        vault.disburse(b, NATIVE);
        assertEq(aark.balance, 2 ether);
        assertEq(vault.balanceOf(a, NATIVE), 1 ether, "still owed, still in the vault");
        assertEq(address(vault).balance, 1 ether);
        assertEq(vault.payoutCount(a), 0);
    }

    /// @dev ETH forced on the vault belongs to nobody until credited, and never inflates a forward.
    function test_forcedEth_isNotAttributedToWhoeverForwardsNext() public {
        (uint256 cid, address receiver) = _openX();
        vm.deal(address(vault), 9 ether);
        vm.deal(receiver, 1 ether);
        assertEq(vault.forward(cid, NATIVE, false), 1 ether);
        assertEq(vault.unattributedSurplus(NATIVE), 9 ether);
        vm.prank(admin);
        assertEq(vault.creditSurplus(cid, NATIVE), 9 ether);
        assertEq(vault.balanceOf(cid, NATIVE), 10 ether);
        vm.prank(admin);
        vm.expectRevert(DoninkCharityVault.NothingReceived.selector);
        vault.creditSurplus(cid, NATIVE);
    }

    /// @dev A receiver that would send ETH on its own cannot: the vault takes plain ETH only inside `forward`.
    function test_vaultRefusesPlainEth_evenFromItsOwnReceiver() public {
        (, address receiver) = _openX();
        vm.deal(receiver, 1 ether);
        vm.prank(receiver);
        (bool ok, bytes memory ret) = address(vault).call{value: 1 ether}("");
        assertFalse(ok);
        assertEq(bytes4(ret), DoninkCharityVault.UnexpectedNative.selector);
    }

    /// forge-config: default.fuzz.runs = 200
    function testFuzz_predictReceiver_matchesEveryCampaign(uint8 count) public {
        count = uint8(bound(count, 1, 8));
        for (uint256 i = 1; i <= count; ++i) {
            address predicted = vault.predictReceiver(i);
            // funds sent before the receiver exists are not lost
            vm.deal(predicted, i);
            (uint256 cid, address receiver) = i % 2 == 0 ? _openDirect() : _openX();
            assertEq(receiver, predicted);
            assertEq(vault.campaignOfReceiver(receiver), cid);
            assertEq(vault.forward(cid, NATIVE, false), i);
        }
    }
}
