// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {DoninkBase} from "./Base.t.sol";
import {WalletGas} from "./WalletGas.sol";
import {DoninkCharityVault} from "../src/DoninkCharityVault.sol";
import {DoninkTestToken} from "./mocks/Mocks.sol";

/// @notice Every function a person or a bot sends to the vault does the same at the lowest gas limit that passes (what
///         a wallet's estimate gives) as with gas to spare. The vault's transfers are low-level calls whose failure is
///         caught and re-raised, so a call short of gas must revert, never return with its work skipped.
contract DoninkWalletGasTest is DoninkBase, WalletGas {
    uint256 internal constant AMOUNT = 1_000e6;

    function _same(address from, bytes memory data) internal {
        assertSameAtWalletGas(from, address(vault), data);
    }

    function _claims(address to, address currency, uint256 amount) internal {
        if (currency == NATIVE) {
            vm.deal(address(this), amount);
            pm.mintClaims{value: amount}(to, currency, amount);
        } else {
            usdg.mint(address(this), amount);
            usdg.approve(address(pm), amount);
            pm.mintClaims(to, currency, amount);
        }
    }

    function _fundedX() internal returns (uint256 cid) {
        address receiver;
        (cid, receiver) = _openX();
        usdg.mint(receiver, AMOUNT);
        vm.deal(receiver, 1 ether);
        vault.forward(cid, address(usdg), false);
        vault.forward(cid, NATIVE, false);
    }

    function test_walletGas_openCampaigns() public {
        _same(stranger, abi.encodeCall(vault.openDirectCampaign, (AARK)));
        _same(stranger, abi.encodeCall(vault.openXCampaign, (X_USER, ENDAOMENT, 120)));
    }

    function test_walletGas_donations() public {
        (uint256 cid,) = _openX();
        _fundAndApprove(usdg, donor, AMOUNT);
        _same(donor, abi.encodeCall(vault.donate, (cid, address(usdg), AMOUNT)));

        DoninkTestToken silent = new DoninkTestToken(6, 2); // returns nothing, like USDT
        _fundAndApprove(silent, donor, AMOUNT);
        _same(donor, abi.encodeCall(vault.donate, (cid, address(silent), AMOUNT)));

        vm.deal(donor, 1 ether);
        assertSameAtWalletGas(donor, address(vault), 1 ether, abi.encodeCall(vault.donateNative, (cid)));
    }

    function test_walletGas_forward_plainBalances() public {
        (uint256 cid, address receiver) = _openX();
        usdg.mint(receiver, AMOUNT);
        vm.deal(receiver, 1 ether);
        _same(stranger, abi.encodeCall(vault.forward, (cid, address(usdg), false)));
        _same(stranger, abi.encodeCall(vault.forward, (cid, NATIVE, false)));
    }

    function test_walletGas_forward_redeemsClaims() public {
        (uint256 cid, address receiver) = _openX();
        _claims(receiver, address(usdg), AMOUNT);
        _claims(receiver, NATIVE, 1 ether);
        _same(stranger, abi.encodeCall(vault.forward, (cid, address(usdg), true)));
        _same(stranger, abi.encodeCall(vault.forward, (cid, NATIVE, true)));
    }

    function test_walletGas_disburse() public {
        (uint256 cid, address receiver) = _openDirect();
        usdg.mint(receiver, AMOUNT);
        vm.deal(receiver, 1 ether);
        vault.forward(cid, address(usdg), false);
        vault.forward(cid, NATIVE, false);
        _same(stranger, abi.encodeCall(vault.disburse, (cid, address(usdg))));
        _same(stranger, abi.encodeCall(vault.disburse, (cid, NATIVE)));
    }

    function test_walletGas_withdraw() public {
        uint256 cid = _fundedX();
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        _same(stranger, abi.encodeCall(vault.withdraw, (cid, address(usdg))));
        _same(stranger, abi.encodeCall(vault.withdraw, (cid, NATIVE)));
    }

    function test_walletGas_sweepToFallback() public {
        uint256 cid = _fundedX();
        vm.warp(vault.campaign(cid).sunsetAt);
        _same(stranger, abi.encodeCall(vault.sweepToFallback, (cid, address(usdg))));
        _same(stranger, abi.encodeCall(vault.sweepToFallback, (cid, NATIVE)));
    }

    function test_walletGas_adminCalls() public {
        uint256 cid = _fundedX();
        usdg.mint(address(vault), 5);
        _same(admin, abi.encodeCall(vault.creditSurplus, (cid, address(usdg))));
        _same(admin, abi.encodeCall(vault.registerCharity, (keccak256("new"), stranger, true, bytes32(0))));
        _same(admin, abi.encodeCall(vault.revokeCharity, (AARK)));
        _same(admin, abi.encodeCall(vault.bindClaimWallet, (X_USER, claimWallet)));
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet);
        _same(admin, abi.encodeCall(vault.cancelPendingBind, (X_USER)));

        DoninkCharityVault fresh = new DoninkCharityVault(admin, address(pm));
        vm.mockCall(address(hook), abi.encodeWithSignature("vault()"), abi.encode(address(fresh)));
        assertSameAtWalletGas(admin, address(fresh), abi.encodeCall(fresh.bindPlugin, (address(hook))));
    }
}
