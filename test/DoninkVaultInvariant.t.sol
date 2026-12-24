// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {DoninkCharityVault} from "../src/DoninkCharityVault.sol";
import {DoninkTestToken, MockPoolManager, CharityWallet} from "./mocks/Mocks.sol";

/// @notice Drives the vault with random donations, receiver forwards, stray transfers, surplus credits, binds,
///         cancellations, pauses, time jumps and every kind of payout.
contract VaultHandler is Test {
    DoninkCharityVault public vault;
    DoninkTestToken public std;
    DoninkTestToken public fot;
    address public admin;
    address public aark;
    address public endaoment;
    address public claimWallet;
    uint256 public constant X_USER = 77;

    uint256[3] public ids;
    address[3] public receivers;
    address[3] public currencies;

    mapping(address currency => uint256) public ghostCredited;
    mapping(address currency => uint256) public ghostPaid;

    constructor(DoninkCharityVault vault_, address admin_, address aark_, address endaoment_, address claimWallet_) {
        vault = vault_;
        admin = admin_;
        aark = aark_;
        endaoment = endaoment_;
        claimWallet = claimWallet_;
        std = new DoninkTestToken(6, 0);
        fot = new DoninkTestToken(18, 1);
        currencies = [address(0), address(std), address(fot)];
        (ids[0], receivers[0]) = vault.openDirectCampaign(keccak256("aark"));
        (ids[1], receivers[1]) = vault.openXCampaign(X_USER, keccak256("endaoment"), 0);
        (ids[2], receivers[2]) = vault.openXCampaign(X_USER, keccak256("endaoment"), 180);
    }

    function donate(uint256 campaignSeed, uint256 currencySeed, uint256 amount) external {
        amount = bound(amount, 0, 1e24);
        uint256 cid = ids[campaignSeed % 3];
        address currency = currencies[currencySeed % 3];
        if (currency == address(0)) {
            vm.deal(address(this), amount);
            try vault.donateNative{value: amount}(cid) {
                ghostCredited[currency] += amount;
            } catch {}
        } else {
            DoninkTestToken(currency).mint(address(this), amount);
            DoninkTestToken(currency).approve(address(vault), amount);
            try vault.donate(cid, currency, amount) returns (uint256 received) {
                ghostCredited[currency] += received;
            } catch {}
        }
    }

    function fundReceiverAndForward(uint256 campaignSeed, uint256 currencySeed, uint256 amount) external {
        amount = bound(amount, 0, 1e24);
        uint256 i = campaignSeed % 3;
        address currency = currencies[currencySeed % 3];
        if (currency == address(0)) {
            vm.deal(address(this), amount);
            (bool ok,) = receivers[i].call{value: amount}("");
            require(ok, "receiver refused ETH");
        } else {
            DoninkTestToken(currency).mint(receivers[i], amount);
        }
        ghostCredited[currency] += vault.forward(ids[i], currency, false);
    }

    function strayTransfer(uint256 currencySeed, uint256 amount) external {
        amount = bound(amount, 0, 1e20);
        address currency = currencies[currencySeed % 3];
        if (currency == address(0)) vm.deal(address(vault), address(vault).balance + amount);
        else DoninkTestToken(currency).mint(address(vault), amount);
    }

    function creditSurplus(uint256 campaignSeed, uint256 currencySeed) external {
        address currency = currencies[currencySeed % 3];
        vm.prank(admin);
        try vault.creditSurplus(ids[campaignSeed % 3], currency) returns (uint256 surplus) {
            ghostCredited[currency] += surplus;
        } catch {}
    }

    function payout(uint256 campaignSeed, uint256 currencySeed, bool sweep) external {
        uint256 i = campaignSeed % 3;
        address currency = currencies[currencySeed % 3];
        if (i == 0) {
            try vault.disburse(ids[i], currency) returns (uint256 amount) {
                ghostPaid[currency] += amount;
            } catch {}
        } else if (sweep) {
            try vault.sweepToFallback(ids[i], currency) returns (uint256 amount) {
                ghostPaid[currency] += amount;
            } catch {}
        } else {
            try vault.withdraw(ids[i], currency) returns (uint256 amount) {
                ghostPaid[currency] += amount;
            } catch {}
        }
    }

    function bind() external {
        vm.prank(admin);
        try vault.bindClaimWallet(X_USER, claimWallet) {} catch {}
    }

    function cancelBind() external {
        vm.prank(admin);
        try vault.cancelPendingBind(X_USER) {} catch {}
    }

    function setPause(bool paused) external {
        vm.prank(admin);
        vault.setIntakePaused(paused);
    }

    function jump(uint256 secondsForward) external {
        vm.warp(block.timestamp + bound(secondsForward, 1, 40 days));
    }
}

contract DoninkVaultInvariantTest is Test {
    DoninkCharityVault internal vault;
    VaultHandler internal handler;
    address internal admin = makeAddr("registryAdmin");
    address internal claimWallet = makeAddr("claimWallet");
    address internal aark;
    address internal endaoment;

    function setUp() public {
        vault = new DoninkCharityVault(admin, address(new MockPoolManager()));
        aark = address(new CharityWallet());
        endaoment = address(new CharityWallet());
        vm.startPrank(admin);
        vault.registerCharity(keccak256("aark"), aark, false, bytes32(uint256(1)));
        vault.registerCharity(keccak256("endaoment"), endaoment, true, bytes32(uint256(2)));
        vm.stopPrank();
        handler = new VaultHandler(vault, admin, aark, endaoment, claimWallet);
        targetContract(address(handler));
    }

    function _held(address currency) internal view returns (uint256) {
        return currency == address(0) ? address(vault).balance : DoninkTestToken(currency).balanceOf(address(vault));
    }

    function _balanceOf(address currency, address who) internal view returns (uint256) {
        return currency == address(0) ? who.balance : DoninkTestToken(currency).balanceOf(who);
    }

    /// @notice Vault liabilities equal the credited balances, the vault always holds at least what it owes, and the
    ///         sum of payouts never exceeds what was credited, per campaign and in total.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 80
    function invariant_liabilitiesEqualCreditedBalances() public view {
        for (uint256 c = 0; c < 3; ++c) {
            address currency = handler.currencies(c);
            uint256 sum = 0;
            for (uint256 i = 0; i < 3; ++i) {
                uint256 cid = handler.ids(i);
                uint256 credited = vault.totalCredited(cid, currency);
                uint256 paid = vault.totalPaidOut(cid, currency);
                assertLe(paid, credited, "a campaign paid out more than it was credited");
                assertEq(vault.balanceOf(cid, currency), credited - paid, "balance != credited - paid");
                sum += credited - paid;
            }
            assertEq(vault.totalLiabilities(currency), sum, "liabilities != sum of campaign balances");
            assertGe(_held(currency), sum, "the vault holds less than it owes");
            assertEq(vault.unattributedSurplus(currency), _held(currency) - sum);
            assertEq(handler.ghostCredited(currency) - handler.ghostPaid(currency), sum, "ghost accounting");
            assertLe(handler.ghostPaid(currency), handler.ghostCredited(currency));
        }
    }

    /// @notice Every wei that left the vault went to the charity wallet, the bound claim wallet or the fallback
    ///         wallet. The registry admin never receives anything.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 80
    function invariant_fundsOnlyReachCharityClaimOrFallbackWallets() public view {
        for (uint256 c = 0; c < 2; ++c) {
            // native and the standard token (the fee-on-transfer token burns 1% on the way)
            address currency = handler.currencies(c);
            uint256 received =
                _balanceOf(currency, aark) + _balanceOf(currency, endaoment) + _balanceOf(currency, claimWallet);
            assertEq(received, handler.ghostPaid(currency), "a payout went somewhere else");
            assertEq(_balanceOf(currency, admin), 0, "the admin received funds");
        }
    }
}
