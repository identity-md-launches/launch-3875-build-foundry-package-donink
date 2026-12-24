// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {DoninkCharityHook} from "../src/DoninkCharityHook.sol";
import {DoninkCharityVault} from "../src/DoninkCharityVault.sol";
import {DoninkXEscrowReceiver} from "../src/DoninkXEscrowReceiver.sol";
import {DoninkTransfer} from "../src/libraries/DoninkTransfer.sol";
import {DoninkTestToken, ReentrantWallet} from "./mocks/Mocks.sol";
import {DoninkBase} from "./Base.t.sol";

contract DoninkCharityVaultTest is DoninkBase {
    event PaidOut(
        uint256 indexed campaignId,
        address indexed currency,
        address indexed to,
        uint256 amount,
        uint8 reason,
        uint256 recordIndex,
        address caller
    );
    event Credited(
        uint256 indexed campaignId, address indexed currency, address indexed from, uint256 amount, uint8 source
    );

    // ───────────── construction and registry admin ─────────────

    function test_constructor() public {
        assertEq(vault.registryAdmin(), admin);
        assertEq(vault.poolManager(), address(pm));
        assertEq(vault.CLAIM_TIMELOCK(), 48 hours);
        vm.expectRevert(DoninkCharityVault.ZeroAddress.selector);
        new DoninkCharityVault(address(0), address(pm));
        vm.expectRevert(DoninkCharityVault.ZeroAddress.selector);
        new DoninkCharityVault(admin, address(0));
    }

    function test_registryAdmin_twoStepTransfer() public {
        address ledger = makeAddr("ledger");
        vm.prank(stranger);
        vm.expectRevert(DoninkCharityVault.NotRegistryAdmin.selector);
        vault.transferRegistryAdmin(stranger);

        vm.prank(admin);
        vault.transferRegistryAdmin(ledger);
        assertEq(vault.registryAdmin(), admin, "nothing changes until the new admin accepts");
        assertEq(vault.pendingRegistryAdmin(), ledger);

        vm.prank(stranger);
        vm.expectRevert(DoninkCharityVault.NotPendingRegistryAdmin.selector);
        vault.acceptRegistryAdmin();

        vm.prank(ledger);
        vault.acceptRegistryAdmin();
        assertEq(vault.registryAdmin(), ledger);
        assertEq(vault.pendingRegistryAdmin(), address(0));

        vm.prank(admin);
        vm.expectRevert(DoninkCharityVault.NotRegistryAdmin.selector);
        vault.registerCharity(keccak256("x"), stranger, false, 0);
    }

    function test_registryAdmin_pendingTransferCanBeCancelled() public {
        vm.startPrank(admin);
        vault.transferRegistryAdmin(stranger);
        vault.transferRegistryAdmin(address(0));
        vm.stopPrank();
        vm.prank(stranger);
        vm.expectRevert(DoninkCharityVault.NotPendingRegistryAdmin.selector);
        vault.acceptRegistryAdmin();
    }

    // ───────────── Verified Charity Registry ─────────────

    function test_registerCharity() public view {
        DoninkCharityVault.Charity memory c = vault.charity(AARK);
        assertEq(c.wallet, aark);
        assertTrue(c.registered);
        assertFalse(c.revoked);
        assertFalse(c.fallbackEligible, "eligibility is a separate flag");
        assertTrue(vault.isVerifiedCharity(AARK));
        assertTrue(vault.charity(ENDAOMENT).fallbackEligible);
        assertFalse(vault.isVerifiedCharity(keccak256("unknown")));
    }

    function test_registerCharity_rejections() public {
        vm.prank(stranger);
        vm.expectRevert(DoninkCharityVault.NotRegistryAdmin.selector);
        vault.registerCharity(keccak256("n"), stranger, false, 0);

        vm.startPrank(admin);
        vm.expectRevert(DoninkCharityVault.ZeroCharityId.selector);
        vault.registerCharity(bytes32(0), stranger, false, 0);
        vm.expectRevert(DoninkCharityVault.InvalidWallet.selector);
        vault.registerCharity(keccak256("n"), address(0), false, 0);
        vm.expectRevert(DoninkCharityVault.InvalidWallet.selector);
        vault.registerCharity(keccak256("n"), address(vault), false, 0);
        vm.expectRevert(DoninkCharityVault.CharityAlreadyRegistered.selector);
        vault.registerCharity(AARK, stranger, true, 0);
        vm.stopPrank();
        assertEq(vault.charity(AARK).wallet, aark, "a registered wallet can never be replaced");
    }

    function test_revokeCharity_isFinal() public {
        vm.prank(stranger);
        vm.expectRevert(DoninkCharityVault.NotRegistryAdmin.selector);
        vault.revokeCharity(ENDAOMENT);

        vm.startPrank(admin);
        vault.revokeCharity(ENDAOMENT);
        assertFalse(vault.isVerifiedCharity(ENDAOMENT));
        assertFalse(vault.charity(ENDAOMENT).fallbackEligible);
        vm.expectRevert(DoninkCharityVault.CharityNotVerified.selector);
        vault.revokeCharity(ENDAOMENT);
        vm.expectRevert(DoninkCharityVault.CharityAlreadyRegistered.selector);
        vault.registerCharity(ENDAOMENT, stranger, true, 0);
        vm.expectRevert(DoninkCharityVault.CharityNotVerified.selector);
        vault.setFallbackEligible(ENDAOMENT, true);
        vm.expectRevert(DoninkCharityVault.CharityNotVerified.selector);
        vault.revokeCharity(keccak256("never registered"));
        vm.stopPrank();
    }

    function test_setFallbackEligible() public {
        vm.prank(stranger);
        vm.expectRevert(DoninkCharityVault.NotRegistryAdmin.selector);
        vault.setFallbackEligible(AARK, true);
        vm.expectRevert(DoninkCharityVault.FallbackNotEligible.selector);
        vault.openXCampaign(X_USER, AARK, 0);
        vm.prank(admin);
        vault.setFallbackEligible(AARK, true);
        (uint256 cid,) = vault.openXCampaign(X_USER, AARK, 0);
        assertEq(vault.campaign(cid).fallbackWallet, aark);
    }

    // ───────────── plugin binding ─────────────

    function test_bindPlugin_isOneShot() public {
        assertEq(vault.plugin(), address(hook));
        DoninkCharityHook second = new DoninkCharityHook(address(moduleRegistry), address(vault));
        vm.prank(admin);
        vm.expectRevert(DoninkCharityVault.PluginAlreadyBound.selector);
        vault.bindPlugin(address(second));
    }

    function test_bindPlugin_rejections() public {
        DoninkCharityVault fresh = new DoninkCharityVault(admin, address(pm));
        vm.prank(stranger);
        vm.expectRevert(DoninkCharityVault.NotRegistryAdmin.selector);
        fresh.bindPlugin(address(hook));
        vm.startPrank(admin);
        vm.expectRevert(DoninkCharityVault.ZeroAddress.selector);
        fresh.bindPlugin(address(0));
        vm.expectRevert(DoninkCharityVault.PluginHasNoCode.selector);
        fresh.bindPlugin(stranger);
        vm.expectRevert(DoninkCharityVault.PluginVaultMismatch.selector);
        fresh.bindPlugin(address(hook)); // points at the other vault
        vm.stopPrank();
        assertEq(fresh.plugin(), address(0));
    }

    // ───────────── campaigns ─────────────

    function test_openDirectCampaign() public {
        address predicted = vault.predictReceiver(1);
        vm.prank(stranger);
        (uint256 cid, address receiver) = vault.openDirectCampaign(AARK);
        assertEq(cid, 1);
        assertEq(receiver, predicted, "CREATE2 address is known before the campaign opens");
        assertGt(receiver.code.length, 0);
        DoninkCharityVault.Campaign memory c = vault.campaign(cid);
        assertEq(c.kind, 1);
        assertEq(c.subject, AARK);
        assertEq(c.payee, aark);
        assertEq(c.receiver, receiver);
        assertEq(c.sunsetAt, 0);
        (uint8 kind, bytes32 subject, address target, bool active) = vault.campaignRoute(cid);
        assertEq(kind, 1);
        assertEq(subject, AARK);
        assertEq(target, aark);
        assertTrue(active);
        assertEq(DoninkXEscrowReceiver(payable(receiver)).vault(), address(vault));
        assertEq(DoninkXEscrowReceiver(payable(receiver)).campaignId(), cid);

        vm.expectRevert(DoninkCharityVault.CharityNotVerified.selector);
        vault.openDirectCampaign(keccak256("unknown"));
    }

    function test_openXCampaign_defaultsAndLocksFallbackAndSunset() public {
        (uint256 cid, address receiver) = _openX();
        assertEq(receiver, vault.predictReceiver(cid));
        DoninkCharityVault.Campaign memory c = vault.campaign(cid);
        assertEq(c.kind, 2);
        assertEq(c.subject, keccak256(abi.encodePacked(X_USER)), "keyed by keccak256(abi.encodePacked(xUserId))");
        assertEq(c.subject, vault.xKeyOf(X_USER));
        assertEq(c.sunsetAt, block.timestamp + 90 days, "default sunset");
        assertEq(c.fallbackWallet, endaoment);
        assertEq(c.fallbackCharityId, ENDAOMENT);
        assertEq(c.payee, address(0));
        (uint8 kind, bytes32 subject, address target, bool active) = vault.campaignRoute(cid);
        assertEq(kind, 2);
        assertEq(subject, c.subject);
        assertEq(target, receiver);
        assertTrue(active);

        // the fallback wallet and sunset are fixed: the registry changing later does not move them
        vm.startPrank(admin);
        vault.setFallbackEligible(ENDAOMENT, false);
        vault.revokeCharity(ENDAOMENT);
        vm.stopPrank();
        c = vault.campaign(cid);
        assertEq(c.fallbackWallet, endaoment);
        assertEq(c.sunsetAt, block.timestamp + 90 days);
    }

    function test_openXCampaign_eachCampaignHasItsOwnReceiver() public {
        (uint256 a, address ra) = _openX();
        (uint256 b, address rb) = vault.openXCampaign(X_USER, ENDAOMENT, 180);
        assertTrue(ra != rb);
        assertEq(vault.campaign(a).subject, vault.campaign(b).subject, "same X profile, segregated campaigns");
        assertEq(vault.campaign(b).sunsetAt, block.timestamp + 180 days);
    }

    function test_openXCampaign_rejections() public {
        vm.expectRevert(DoninkCharityVault.ZeroXUserId.selector);
        vault.openXCampaign(0, ENDAOMENT, 0);
        vm.expectRevert(DoninkCharityVault.CharityNotVerified.selector);
        vault.openXCampaign(X_USER, keccak256("unknown"), 0);
        vm.expectRevert(DoninkCharityVault.FallbackNotEligible.selector);
        vault.openXCampaign(X_USER, AARK, 0);
        vm.expectRevert(DoninkCharityVault.SunsetOutOfRange.selector);
        vault.openXCampaign(X_USER, ENDAOMENT, 89);
        vm.expectRevert(DoninkCharityVault.SunsetOutOfRange.selector);
        vault.openXCampaign(X_USER, ENDAOMENT, 181);
        vm.prank(admin);
        vault.revokeCharity(ENDAOMENT);
        vm.expectRevert(DoninkCharityVault.CharityNotVerified.selector);
        vault.openXCampaign(X_USER, ENDAOMENT, 0);
    }

    /// forge-config: default.fuzz.runs = 500
    function testFuzz_openXCampaign_sunsetBounds(uint32 sunsetDays, uint32 start) public {
        vm.warp(uint256(start) + 1);
        if (sunsetDays != 0 && (sunsetDays < 90 || sunsetDays > 180)) {
            vm.expectRevert(DoninkCharityVault.SunsetOutOfRange.selector);
            vault.openXCampaign(X_USER, ENDAOMENT, sunsetDays);
            return;
        }
        (uint256 cid,) = vault.openXCampaign(X_USER, ENDAOMENT, sunsetDays);
        uint256 sunsetAt = vault.campaign(cid).sunsetAt;
        uint256 expected = sunsetDays == 0 ? 90 : sunsetDays;
        assertEq(sunsetAt, block.timestamp + expected * 1 days);
        assertGe(sunsetAt - block.timestamp, 90 days);
        assertLe(sunsetAt - block.timestamp, 180 days);
        // one second before the sunset nobody can sweep; at the sunset anyone can
        _fundAndApprove(usdg, donor, 5e6);
        vm.prank(donor);
        vault.donate(cid, address(usdg), 5e6);
        vm.warp(sunsetAt - 1);
        assertFalse(vault.isSweepable(cid));
        vm.expectRevert(abi.encodeWithSelector(DoninkCharityVault.SunsetNotReached.selector, uint64(sunsetAt)));
        vault.sweepToFallback(cid, address(usdg));
        vm.warp(sunsetAt);
        assertTrue(vault.isSweepable(cid));
        vault.sweepToFallback(cid, address(usdg));
        assertEq(usdg.balanceOf(endaoment), 5e6);
    }

    // ───────────── money in ─────────────

    function test_donate_erc20_creditsTheCampaign() public {
        (uint256 cid,) = _openDirect();
        _fundAndApprove(usdg, donor, 25e6);
        vm.expectEmit(true, true, true, true, address(vault));
        emit Credited(cid, address(usdg), donor, 25e6, 1);
        vm.prank(donor);
        assertEq(vault.donate(cid, address(usdg), 25e6), 25e6);
        assertEq(vault.balanceOf(cid, address(usdg)), 25e6);
        assertEq(vault.totalCredited(cid, address(usdg)), 25e6);
        assertEq(vault.totalLiabilities(address(usdg)), 25e6);
        assertEq(usdg.balanceOf(address(vault)), 25e6);
    }

    function test_donate_feeOnTransferToken_creditsWhatArrived() public {
        DoninkTestToken fot = new DoninkTestToken(18, 1);
        (uint256 cid,) = _openDirect();
        _fundAndApprove(fot, donor, 100 ether);
        vm.prank(donor);
        assertEq(vault.donate(cid, address(fot), 100 ether), 99 ether);
        assertEq(vault.balanceOf(cid, address(fot)), 99 ether);
        assertEq(fot.balanceOf(address(vault)), 99 ether, "liabilities equal what the vault holds");
        vault.disburse(cid, address(fot));
        assertEq(fot.balanceOf(address(vault)), 0, "nothing stuck");
        assertEq(vault.totalLiabilities(address(fot)), 0);
    }

    function test_donate_tokenWithoutReturnValue() public {
        DoninkTestToken noReturn = new DoninkTestToken(6, 2);
        (uint256 cid,) = _openDirect();
        _fundAndApprove(noReturn, donor, 7e6);
        vm.prank(donor);
        vault.donate(cid, address(noReturn), 7e6);
        vault.disburse(cid, address(noReturn));
        assertEq(noReturn.balanceOf(aark), 7e6);
    }

    function test_donate_tokenReturningFalseReverts() public {
        DoninkTestToken liar = new DoninkTestToken(6, 3);
        (uint256 cid,) = _openDirect();
        _fundAndApprove(liar, donor, 7e6);
        vm.prank(donor);
        vm.expectRevert(DoninkTransfer.TokenCallFailed.selector);
        vault.donate(cid, address(liar), 7e6);
    }

    function test_donate_rejections() public {
        (uint256 cid,) = _openDirect();
        _fundAndApprove(usdg, donor, 10e6);
        vm.startPrank(donor);
        vm.expectRevert(DoninkCharityVault.UseDonateNative.selector);
        vault.donate(cid, NATIVE, 1);
        vm.expectRevert(DoninkCharityVault.UnknownCampaign.selector);
        vault.donate(99, address(usdg), 1);
        vm.expectRevert(DoninkCharityVault.NothingReceived.selector);
        vault.donate(cid, address(usdg), 0);
        vm.expectRevert(DoninkTransfer.TokenHasNoCode.selector);
        vault.donate(cid, stranger, 1);
        vm.stopPrank();
    }

    function test_donate_rejectedOnceTheCharityIsRevoked() public {
        (uint256 cid,) = _openDirect();
        vm.prank(admin);
        vault.revokeCharity(AARK);
        _fundAndApprove(usdg, donor, 1e6);
        vm.deal(donor, 1 ether);
        vm.startPrank(donor);
        vm.expectRevert(DoninkCharityVault.CharityNotVerified.selector);
        vault.donate(cid, address(usdg), 1e6);
        vm.expectRevert(DoninkCharityVault.CharityNotVerified.selector);
        vault.donateNative{value: 1 ether}(cid);
        vm.stopPrank();
    }

    function test_donateNative() public {
        (uint256 cid,) = _openX();
        vm.deal(donor, 3 ether);
        vm.startPrank(donor);
        vault.donateNative{value: 2 ether}(cid);
        vm.expectRevert(DoninkCharityVault.NothingReceived.selector);
        vault.donateNative{value: 0}(cid);
        vm.expectRevert(DoninkCharityVault.UnknownCampaign.selector);
        vault.donateNative{value: 1 ether}(77);
        vm.stopPrank();
        assertEq(vault.balanceOf(cid, NATIVE), 2 ether);
        assertEq(address(vault).balance, 2 ether);
    }

    function test_plainEthToTheVaultIsRefused() public {
        vm.deal(donor, 1 ether);
        vm.prank(donor);
        (bool ok, bytes memory ret) = address(vault).call{value: 1 ether}("");
        assertFalse(ok, "ETH with no campaign cannot be attributed");
        assertEq(bytes4(ret), DoninkCharityVault.UnexpectedNative.selector);
        // not even a receiver can push ETH outside a forward
        (uint256 cid, address receiver) = _openX();
        assertEq(vault.campaignOfReceiver(receiver), cid);
        assertEq(vault.campaignOfReceiver(stranger), 0);
        vm.deal(receiver, 1 ether);
        vm.prank(receiver);
        (ok,) = address(vault).call{value: 1 ether}("");
        assertFalse(ok);
    }

    // ───────────── receivers and forwarding ─────────────

    function test_forward_nativeAndErc20_creditExactlyWhatArrived() public {
        (uint256 cid, address receiver) = _openX();
        vm.deal(donor, 5 ether);
        vm.prank(donor);
        (bool ok,) = receiver.call{value: 5 ether}("");
        assertTrue(ok, "the receiver accepts plain ETH");
        usdg.mint(receiver, 40e6);

        vm.startPrank(stranger); // anyone can forward
        assertEq(vault.forward(cid, NATIVE, false), 5 ether);
        assertEq(vault.forward(cid, address(usdg), false), 40e6);
        assertEq(vault.forward(cid, address(usdg), false), 0, "nothing there: a no-op, not a revert");
        vm.stopPrank();
        assertEq(vault.balanceOf(cid, NATIVE), 5 ether);
        assertEq(vault.balanceOf(cid, address(usdg)), 40e6);
        assertEq(receiver.balance, 0);
        assertEq(usdg.balanceOf(receiver), 0);
    }

    function test_forward_feeOnTransferToken_creditsNet() public {
        DoninkTestToken fot = new DoninkTestToken(18, 1);
        (uint256 cid, address receiver) = _openX();
        fot.mint(receiver, 200 ether);
        assertEq(vault.forward(cid, address(fot), false), 198 ether);
        assertEq(vault.balanceOf(cid, address(fot)), fot.balanceOf(address(vault)));
    }

    function test_forward_redeemsPoolManagerClaims() public {
        (uint256 cid, address receiver) = _openX();
        usdg.mint(address(this), 9e6);
        usdg.approve(address(pm), 9e6);
        pm.mintClaims(receiver, address(usdg), 9e6);
        pm.mintClaims{value: 1 ether}(receiver, NATIVE, 1 ether);
        usdg.mint(receiver, 1e6); // plus a plain transfer

        assertEq(vault.forward(cid, address(usdg), false), 1e6, "without redeeming, only what is already there");
        assertEq(pm.balanceOf(receiver, uint256(uint160(address(usdg)))), 9e6);
        assertEq(vault.forward(cid, address(usdg), true), 9e6);
        assertEq(vault.forward(cid, NATIVE, true), 1 ether);
        assertEq(pm.balanceOf(receiver, uint256(uint160(address(usdg)))), 0);
        assertEq(pm.balanceOf(receiver, 0), 0);
        assertEq(vault.balanceOf(cid, address(usdg)), 10e6);
        assertEq(vault.balanceOf(cid, NATIVE), 1 ether);
    }

    function test_forward_segregatesCampaigns() public {
        (uint256 a, address ra) = _openX();
        (uint256 b, address rb) = vault.openXCampaign(777, ENDAOMENT, 120);
        usdg.mint(ra, 3e6);
        usdg.mint(rb, 4e6);
        vault.forward(a, address(usdg), false);
        vault.forward(b, address(usdg), false);
        assertEq(vault.balanceOf(a, address(usdg)), 3e6);
        assertEq(vault.balanceOf(b, address(usdg)), 4e6);
        assertEq(vault.totalLiabilities(address(usdg)), 7e6);
        vm.expectRevert(DoninkCharityVault.UnknownCampaign.selector);
        vault.forward(3, address(usdg), false);
    }

    function test_receiver_onlyTheVaultFlushes_onlyThePoolManagerCallsBack() public {
        (, address receiver) = _openX();
        usdg.mint(receiver, 1e6);
        vm.prank(stranger);
        vm.expectRevert(DoninkXEscrowReceiver.NotVault.selector);
        DoninkXEscrowReceiver(payable(receiver)).flush(address(usdg), false);
        vm.prank(admin);
        vm.expectRevert(DoninkXEscrowReceiver.NotVault.selector);
        DoninkXEscrowReceiver(payable(receiver)).flush(address(usdg), true);
        vm.prank(stranger);
        vm.expectRevert(DoninkXEscrowReceiver.NotPoolManager.selector);
        DoninkXEscrowReceiver(payable(receiver)).unlockCallback(abi.encode(address(usdg), uint256(1e6)));
        assertEq(usdg.balanceOf(receiver), 1e6);
    }

    // ───────────── X claim flow ─────────────

    function _fundedX(uint256 amount) internal returns (uint256 cid) {
        (cid,) = _openX();
        _fundAndApprove(usdg, donor, amount);
        vm.prank(donor);
        vault.donate(cid, address(usdg), amount);
    }

    function test_claim_timelockThenWithdrawOnlyToTheBoundWallet() public {
        uint256 cid = _fundedX(50e6);
        vm.expectRevert(DoninkCharityVault.NoClaimBound.selector);
        vault.withdraw(cid, address(usdg));

        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet);
        uint64 unlockAt = uint64(block.timestamp + 48 hours);
        DoninkCharityVault.Claim memory cl = vault.claimOf(vault.xKeyOf(X_USER));
        assertEq(cl.wallet, claimWallet);
        assertEq(cl.unlockAt, unlockAt);
        assertFalse(vault.isWithdrawable(cid));

        vm.warp(unlockAt - 1);
        vm.expectRevert(abi.encodeWithSelector(DoninkCharityVault.ClaimTimelocked.selector, unlockAt));
        vault.withdraw(cid, address(usdg));

        vm.warp(unlockAt);
        assertTrue(vault.isWithdrawable(cid));
        vm.expectEmit(true, true, true, true, address(vault));
        emit PaidOut(cid, address(usdg), claimWallet, 50e6, 2, 0, stranger);
        vm.prank(stranger); // anyone can trigger it; the money can only go to the bound wallet
        assertEq(vault.withdraw(cid, address(usdg)), 50e6);
        assertEq(usdg.balanceOf(claimWallet), 50e6);
        assertEq(usdg.balanceOf(stranger), 0);
        assertEq(vault.balanceOf(cid, address(usdg)), 0);
        assertEq(vault.totalPaidOut(cid, address(usdg)), 50e6);

        vm.expectRevert(DoninkCharityVault.NothingToPay.selector);
        vault.withdraw(cid, address(usdg));
    }

    function test_claim_bindRejections() public {
        vm.prank(stranger);
        vm.expectRevert(DoninkCharityVault.NotRegistryAdmin.selector);
        vault.bindClaimWallet(X_USER, stranger);
        vm.startPrank(admin);
        vm.expectRevert(DoninkCharityVault.ZeroXUserId.selector);
        vault.bindClaimWallet(0, claimWallet);
        vm.expectRevert(DoninkCharityVault.InvalidWallet.selector);
        vault.bindClaimWallet(X_USER, address(0));
        vm.expectRevert(DoninkCharityVault.InvalidWallet.selector);
        vault.bindClaimWallet(X_USER, address(vault));
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.expectRevert(DoninkCharityVault.ClaimAlreadyBound.selector);
        vault.bindClaimWallet(X_USER, stranger);
        vm.stopPrank();
    }

    function test_claim_adminCancelsAPendingBind_thenRebinds() public {
        uint256 cid = _fundedX(10e6);
        address hijacker = makeAddr("hijacker");
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, hijacker);

        vm.prank(stranger);
        vm.expectRevert(DoninkCharityVault.NotRegistryAdmin.selector);
        vault.cancelPendingBind(X_USER);

        vm.warp(block.timestamp + 47 hours);
        vm.prank(admin);
        vault.cancelPendingBind(X_USER);
        assertEq(vault.claimOf(vault.xKeyOf(X_USER)).wallet, address(0));
        vm.warp(block.timestamp + 2 hours);
        vm.expectRevert(DoninkCharityVault.NoClaimBound.selector);
        vault.withdraw(cid, address(usdg));

        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.warp(block.timestamp + 48 hours);
        vault.withdraw(cid, address(usdg));
        assertEq(usdg.balanceOf(claimWallet), 10e6);
        assertEq(usdg.balanceOf(hijacker), 0);
    }

    function test_claim_onceFinalNobodyCanChangeTheWallet() public {
        _fundedX(10e6);
        vm.startPrank(admin);
        vm.expectRevert(DoninkCharityVault.NoClaimBound.selector);
        vault.cancelPendingBind(X_USER);
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.warp(block.timestamp + 48 hours);
        vm.expectRevert(DoninkCharityVault.ClaimIsFinal.selector);
        vault.cancelPendingBind(X_USER);
        vm.expectRevert(DoninkCharityVault.ClaimAlreadyBound.selector);
        vault.bindClaimWallet(X_USER, admin);
        vm.stopPrank();
        assertEq(vault.claimOf(vault.xKeyOf(X_USER)).wallet, claimWallet);
    }

    // ───────────── sunset sweep ─────────────

    function test_sweep_unclaimedGoesOnlyToThePreNamedFallback() public {
        uint256 cid = _fundedX(30e6);
        vm.expectRevert(
            abi.encodeWithSelector(DoninkCharityVault.SunsetNotReached.selector, uint64(block.timestamp + 90 days))
        );
        vault.sweepToFallback(cid, address(usdg));
        vm.warp(block.timestamp + 90 days);
        vm.expectEmit(true, true, true, true, address(vault));
        emit PaidOut(cid, address(usdg), endaoment, 30e6, 3, 0, stranger);
        vm.prank(stranger);
        vault.sweepToFallback(cid, address(usdg));
        assertEq(usdg.balanceOf(endaoment), 30e6);
        assertEq(usdg.balanceOf(admin), 0, "never to ops or BananaLabs");
        assertEq(usdg.balanceOf(stranger), 0);
    }

    function test_sweep_blockedByAClaimBoundBeforeTheSunset() public {
        uint256 cid = _fundedX(30e6);
        vm.warp(block.timestamp + 89 days);
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet); // still pending at the sunset
        vm.warp(block.timestamp + 1 days);
        assertFalse(vault.isSweepable(cid));
        vm.expectRevert(DoninkCharityVault.ClaimedBeforeSunset.selector);
        vault.sweepToFallback(cid, address(usdg));
        vm.warp(block.timestamp + 1 days);
        vault.withdraw(cid, address(usdg));
        assertEq(usdg.balanceOf(claimWallet), 30e6);
    }

    function test_sweep_openAgainWhenThePendingBindIsCancelled() public {
        uint256 cid = _fundedX(30e6);
        vm.warp(block.timestamp + 89 days);
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, makeAddr("hijacker"));
        vm.warp(block.timestamp + 1 days);
        vm.prank(admin);
        vault.cancelPendingBind(X_USER);
        vault.sweepToFallback(cid, address(usdg));
        assertEq(usdg.balanceOf(endaoment), 30e6);
    }

    function test_sweep_aBindAtOrAfterTheSunsetDoesNotStallIt() public {
        uint256 cid = _fundedX(30e6);
        vm.warp(block.timestamp + 90 days); // exactly the sunset
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet);
        assertTrue(vault.isSweepable(cid), "the admin cannot hold funds back by binding late");
        vault.sweepToFallback(cid, address(usdg));
        assertEq(usdg.balanceOf(endaoment), 30e6);
    }

    function test_sweep_fallbackStaysLockedWhenTheRegistryChanges() public {
        uint256 cid = _fundedX(30e6);
        vm.prank(admin);
        vault.revokeCharity(ENDAOMENT);
        vm.warp(block.timestamp + 90 days);
        vault.sweepToFallback(cid, address(usdg));
        assertEq(usdg.balanceOf(endaoment), 30e6, "the wallet named at opening, whatever happened since");
    }

    function test_sweep_lateFundsCanBeSweptAgain() public {
        (uint256 cid, address receiver) = _openX();
        vm.warp(block.timestamp + 100 days);
        vm.expectRevert(DoninkCharityVault.NothingToPay.selector);
        vault.sweepToFallback(cid, address(usdg));
        usdg.mint(receiver, 2e6);
        vault.forward(cid, address(usdg), false);
        vault.sweepToFallback(cid, address(usdg));
        usdg.mint(receiver, 3e6);
        vault.forward(cid, address(usdg), false);
        vault.sweepToFallback(cid, address(usdg));
        assertEq(usdg.balanceOf(endaoment), 5e6);
        assertEq(vault.payoutCount(cid), 2);
    }

    // ───────────── direct campaigns ─────────────

    function test_disburse_paysTheCharityWalletAndRecordsIt() public {
        (uint256 cid,) = _openDirect();
        _fundAndApprove(usdg, donor, 12e6);
        vm.deal(donor, 1 ether);
        vm.startPrank(donor);
        vault.donate(cid, address(usdg), 12e6);
        vault.donateNative{value: 1 ether}(cid);
        vm.stopPrank();

        vm.warp(block.timestamp + 5);
        vm.prank(stranger);
        assertEq(vault.disburse(cid, address(usdg)), 12e6);
        vault.disburse(cid, NATIVE);
        assertEq(usdg.balanceOf(aark), 12e6);
        assertEq(aark.balance, 1 ether);

        assertEq(vault.payoutCount(cid), 2);
        DoninkCharityVault.PayoutRecord memory r = vault.payoutAt(cid, 0);
        assertEq(r.currency, address(usdg));
        assertEq(r.to, aark);
        assertEq(r.amount, 12e6);
        assertEq(r.reason, 1);
        assertEq(r.timestamp, block.timestamp);
        r = vault.payoutAt(cid, 1);
        assertEq(r.currency, NATIVE);
        assertEq(r.amount, 1 ether);

        vm.expectRevert(DoninkCharityVault.NothingToPay.selector);
        vault.disburse(cid, address(usdg));
    }

    function test_disburse_payeeIsFixedAtOpening_evenAfterRevocation() public {
        (uint256 cid,) = _openDirect();
        _fundAndApprove(usdg, donor, 12e6);
        vm.prank(donor);
        vault.donate(cid, address(usdg), 12e6);
        vm.prank(admin);
        vault.revokeCharity(AARK);
        vault.disburse(cid, address(usdg));
        assertEq(usdg.balanceOf(aark), 12e6, "credited funds are never redirected or stuck");
    }

    function test_payouts_wrongKindReverts() public {
        (uint256 direct,) = _openDirect();
        (uint256 x,) = _openX();
        vm.expectRevert(DoninkCharityVault.WrongCampaignKind.selector);
        vault.disburse(x, address(usdg));
        vm.expectRevert(DoninkCharityVault.WrongCampaignKind.selector);
        vault.withdraw(direct, address(usdg));
        vm.expectRevert(DoninkCharityVault.WrongCampaignKind.selector);
        vault.sweepToFallback(direct, address(usdg));
        vm.expectRevert(DoninkCharityVault.UnknownCampaign.selector);
        vault.disburse(9, address(usdg));
        vm.expectRevert(DoninkCharityVault.UnknownCampaign.selector);
        vault.withdraw(9, address(usdg));
        vm.expectRevert(DoninkCharityVault.UnknownCampaign.selector);
        vault.sweepToFallback(9, address(usdg));
    }

    // ───────────── pause ─────────────

    function test_pause_stopsIntakeOnly_neverCharityWithdrawals() public {
        (uint256 direct,) = _openDirect();
        (uint256 x, address receiver) = _openX();
        _fundAndApprove(usdg, donor, 30e6);
        vm.startPrank(donor);
        vault.donate(direct, address(usdg), 10e6);
        vault.donate(x, address(usdg), 10e6);
        vm.stopPrank();
        vm.prank(stranger);
        vm.expectRevert(DoninkCharityVault.NotRegistryAdmin.selector);
        vault.setIntakePaused(true);
        vm.startPrank(admin);
        vault.setIntakePaused(true);
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.stopPrank();

        // intake is closed
        vm.expectRevert(DoninkCharityVault.IntakePaused.selector);
        vault.openDirectCampaign(AARK);
        vm.expectRevert(DoninkCharityVault.IntakePaused.selector);
        vault.openXCampaign(X_USER, ENDAOMENT, 0);
        vm.deal(donor, 1 ether);
        vm.startPrank(donor);
        vm.expectRevert(DoninkCharityVault.IntakePaused.selector);
        vault.donate(direct, address(usdg), 10e6);
        vm.expectRevert(DoninkCharityVault.IntakePaused.selector);
        vault.donateNative{value: 1 ether}(direct);
        vm.stopPrank();

        // every way out, and the hook-fed way in, stays open
        usdg.mint(receiver, 5e6);
        assertEq(vault.forward(x, address(usdg), false), 5e6);
        vault.disburse(direct, address(usdg));
        vm.warp(block.timestamp + 48 hours);
        vault.withdraw(x, address(usdg));
        assertEq(usdg.balanceOf(aark), 10e6);
        assertEq(usdg.balanceOf(claimWallet), 15e6);
        vm.prank(admin);
        vault.setIntakePaused(false);
        (uint256 swept, address r2) = vault.openXCampaign(999, ENDAOMENT, 90);
        usdg.mint(r2, 1e6);
        vm.prank(admin);
        vault.setIntakePaused(true);
        vault.forward(swept, address(usdg), false);
        vm.warp(block.timestamp + 90 days);
        vault.sweepToFallback(swept, address(usdg));
        assertEq(usdg.balanceOf(endaoment), 1e6);
    }

    // ───────────── hardening ─────────────

    function test_reentrancy_claimWalletCannotReenter() public {
        ReentrantWallet wallet = new ReentrantWallet();
        (uint256 cid,) = _openX();
        (uint256 other,) = vault.openXCampaign(X_USER, ENDAOMENT, 100);
        vm.deal(donor, 4 ether);
        vm.startPrank(donor);
        vault.donateNative{value: 1 ether}(cid);
        vault.donateNative{value: 3 ether}(other);
        vm.stopPrank();
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, address(wallet));
        vm.warp(block.timestamp + 48 hours);

        wallet.arm(address(vault), other, 1); // on payment, try to withdraw the other campaign too
        vault.withdraw(cid, NATIVE);
        assertTrue(wallet.reentryBlocked(), "the guard refused the nested call");
        assertEq(address(wallet).balance, 1 ether, "paid exactly once");
        assertEq(vault.balanceOf(other, NATIVE), 3 ether);

        wallet.arm(address(vault), other, 3); // or to forward
        vault.withdraw(other, NATIVE);
        assertTrue(wallet.reentryBlocked());
        assertEq(address(wallet).balance, 4 ether);
        assertEq(address(vault).balance, 0);
    }

    function test_refusingRecipient_revertsAndTheBalanceStaysCredited() public {
        ReentrantWallet wallet = new ReentrantWallet();
        (uint256 cid,) = _openX();
        vm.deal(donor, 1 ether);
        vm.prank(donor);
        vault.donateNative{value: 1 ether}(cid);
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, address(wallet));
        vm.warp(block.timestamp + 48 hours);
        wallet.arm(address(vault), cid, 4);
        vm.expectRevert(DoninkTransfer.NativeTransferFailed.selector);
        vault.withdraw(cid, NATIVE);
        assertEq(vault.balanceOf(cid, NATIVE), 1 ether);
        wallet.arm(address(vault), cid, 0);
        vault.withdraw(cid, NATIVE);
        assertEq(address(wallet).balance, 1 ether);
    }

    function test_creditSurplus_onlyAddsUnattributedFunds() public {
        (uint256 a,) = _openDirect();
        (uint256 b,) = _openX();
        _fundAndApprove(usdg, donor, 10e6);
        vm.prank(donor);
        vault.donate(a, address(usdg), 10e6);

        vm.prank(admin);
        vm.expectRevert(DoninkCharityVault.NothingReceived.selector);
        vault.creditSurplus(b, address(usdg));

        usdg.mint(address(vault), 4e6); // sent to the vault by mistake
        vm.deal(address(vault), 1 ether); // forced ETH
        assertEq(vault.unattributedSurplus(address(usdg)), 4e6);
        assertEq(vault.unattributedSurplus(NATIVE), 1 ether);

        vm.prank(stranger);
        vm.expectRevert(DoninkCharityVault.NotRegistryAdmin.selector);
        vault.creditSurplus(b, address(usdg));
        vm.startPrank(admin);
        vm.expectRevert(DoninkCharityVault.UnknownCampaign.selector);
        vault.creditSurplus(42, address(usdg));
        assertEq(vault.creditSurplus(b, address(usdg)), 4e6);
        assertEq(vault.creditSurplus(b, NATIVE), 1 ether);
        vm.stopPrank();

        assertEq(vault.balanceOf(a, address(usdg)), 10e6, "no credited balance moved");
        assertEq(vault.balanceOf(b, address(usdg)), 4e6);
        assertEq(vault.balanceOf(b, NATIVE), 1 ether);
        assertEq(vault.unattributedSurplus(address(usdg)), 0);
        assertEq(vault.totalLiabilities(address(usdg)), usdg.balanceOf(address(vault)));
    }

    // ───────────── accounting fuzz ─────────────

    /// forge-config: default.fuzz.runs = 500
    function testFuzz_accounting_liabilitiesEqualCreditedBalances(
        uint64[6] memory amounts,
        uint8 payoutMask,
        bool feeToken
    ) public {
        DoninkTestToken token = feeToken ? new DoninkTestToken(18, 1) : usdg;
        (uint256 direct,) = _openDirect();
        (uint256 x1, address r1) = _openX();
        (uint256 x2,) = vault.openXCampaign(555, ENDAOMENT, 150);
        uint256[3] memory ids = [direct, x1, x2];

        for (uint256 i = 0; i < amounts.length; ++i) {
            uint256 amount = bound(uint256(amounts[i]), 0, 1e15);
            uint256 cid = ids[i % 3];
            if (i == 4) {
                token.mint(r1, amount);
                vault.forward(x1, address(token), false);
            } else if (amount >= 100) {
                _fundAndApprove(token, donor, amount);
                vm.prank(donor);
                vault.donate(cid, address(token), amount);
            }
            _assertSolvent(token, ids);
        }

        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.warp(block.timestamp + 150 days);
        if (payoutMask & 1 != 0 && vault.balanceOf(direct, address(token)) != 0) {
            vault.disburse(direct, address(token));
        }
        _assertSolvent(token, ids);
        if (payoutMask & 2 != 0 && vault.balanceOf(x1, address(token)) != 0) vault.withdraw(x1, address(token));
        _assertSolvent(token, ids);
        if (payoutMask & 4 != 0 && vault.balanceOf(x2, address(token)) != 0) {
            vault.sweepToFallback(x2, address(token));
        }
        _assertSolvent(token, ids);
        if (payoutMask & 7 == 7) assertEq(token.balanceOf(address(vault)), 0, "everything paid, nothing stuck");
    }

    function _assertSolvent(DoninkTestToken token, uint256[3] memory ids) internal view {
        uint256 sum = 0;
        for (uint256 i = 0; i < ids.length; ++i) {
            uint256 credited = vault.totalCredited(ids[i], address(token));
            uint256 paid = vault.totalPaidOut(ids[i], address(token));
            assertLe(paid, credited, "payouts never exceed what was credited");
            assertEq(vault.balanceOf(ids[i], address(token)), credited - paid);
            sum += credited - paid;
        }
        assertEq(vault.totalLiabilities(address(token)), sum, "liabilities equal the credited balances");
        assertEq(token.balanceOf(address(vault)), sum, "and the vault holds exactly that");
    }
}
