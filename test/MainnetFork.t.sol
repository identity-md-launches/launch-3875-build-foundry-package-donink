// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {DoninkBase} from "./Base.t.sol";
import {WalletGas} from "./WalletGas.sol";
import {IHookPlugin} from "../src/interfaces/IHookPlugin.sol";
import {DoninkCharityVault} from "../src/DoninkCharityVault.sol";
import {DoninkCharityHook} from "../src/DoninkCharityHook.sol";
import {DoninkXEscrowReceiver} from "../src/DoninkXEscrowReceiver.sol";
import {DoninkTransfer} from "../src/libraries/DoninkTransfer.sol";
import {DeployDonink} from "../script/DeployDonink.s.sol";
import {MockHookRegistry, MockModuleRegistry, MockPoolManager, MockHookC, CharityWallet} from "./mocks/Mocks.sol";

interface IRealPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function mint(address to, uint256 id, uint256 amount) external;
    function burn(address from, uint256 id, uint256 amount) external;
    function balanceOf(address owner, uint256 id) external view returns (uint256);
    function transfer(address to, uint256 id, uint256 amount) external returns (bool);
}

interface IRealToken {
    function balanceOf(address) external view returns (uint256);
    function decimals() external view returns (uint8);
    function symbol() external view returns (string memory);
}

interface IRealUsdc {
    function blacklister() external view returns (address);
    function blacklist(address) external;
    function unBlacklist(address) external;
}

/// @notice Does inside one PoolManager unlock what hook C's fee flow and an attacker would: mints claims against real
///         currency, tries to burn a receiver's claims, or calls the vault while the manager is unlocked.
contract Unlocker {
    IRealPoolManager internal immutable pm;

    constructor(address pm_) {
        pm = IRealPoolManager(pm_);
    }

    function mintClaims(address currency, address to, uint256 amount) external payable {
        pm.unlock(abi.encode(uint8(0), currency, to, amount, bytes("")));
    }

    function burnFrom(address currency, address victim, uint256 amount) external {
        pm.unlock(abi.encode(uint8(1), currency, victim, amount, bytes("")));
    }

    function callWhileUnlocked(address target, bytes calldata data) external {
        pm.unlock(abi.encode(uint8(2), address(0), target, uint256(0), data));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(pm), "not the manager");
        (uint8 what, address currency, address who, uint256 amount, bytes memory cd) =
            abi.decode(data, (uint8, address, address, uint256, bytes));
        uint256 id = uint256(uint160(currency));
        if (what == 0) {
            if (currency == address(0)) {
                pm.settle{value: amount}();
            } else {
                pm.sync(currency);
                DoninkTransfer.safeTransfer(currency, address(pm), amount);
                pm.settle();
            }
            pm.mint(who, id, amount);
        } else if (what == 1) {
            pm.burn(who, id, amount);
        } else {
            (bool ok, bytes memory ret) = who.call(cd);
            if (!ok) {
                assembly {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }
        return "";
    }
}

/// @notice Fork tests at the block pinned for this package on Ethereum, against the real Uniswap v4 PoolManager and
///         the real USDG, USDC and USDT. Hookit's registry and hook C exist only on Ink, so the harness stands in for
///         them here; the tests against the live Ink registry and hook C are in InkFork.t.sol (INK_RPC_URL).
/// @dev Skipped only when MAINNET_RPC_URL is empty.
contract MainnetForkTest is DoninkBase, WalletGas {
    uint256 internal constant FORK_BLOCK = 26_701_824;
    address internal constant POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant USDG = 0xe343167631d89B6Ffc58B88d6b7fB0228795491D;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;

    bool internal forked;
    IRealPoolManager internal rpm = IRealPoolManager(POOL_MANAGER);
    Unlocker internal unlocker;

    function setUp() public override {
        string memory url = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url, FORK_BLOCK);
        forked = true;

        hookRegistry = new MockHookRegistry();
        moduleRegistry = new MockModuleRegistry(address(hookRegistry));
        hookC = new MockHookC(MockPoolManager(POOL_MANAGER)); // settles PAY with the real manager's ERC-6909 transfer
        hookRegistry.setRegistered(address(hookC), true);
        unlocker = new Unlocker(POOL_MANAGER);
        aark = address(new CharityWallet());
        endaoment = address(new CharityWallet());

        DeployDonink deployer = new DeployDonink(); // the deploy script's own steps
        (vault, hook) = deployer.deploy(
            DeployDonink.Config({
                moduleRegistry: address(moduleRegistry),
                poolManager: POOL_MANAGER,
                deployer: address(deployer),
                ledger: admin
            })
        );
        LAUNCH_GAS = hook.LAUNCH_GAS();
        SWAP_GAS = hook.AFTER_SWAP_GAS();
        vm.startPrank(admin);
        vault.acceptRegistryAdmin();
        vault.registerCharity(AARK, aark, false, keccak256("aark"));
        vault.registerCharity(ENDAOMENT, endaoment, true, keccak256("endaoment"));
        vm.stopPrank();
    }

    modifier onlyFork() {
        if (!forked) {
            vm.skip(true);
            return;
        }
        _;
    }

    function _mintClaims(address currency, address to, uint256 amount) internal {
        if (currency == NATIVE) {
            vm.deal(address(this), amount);
            unlocker.mintClaims{value: amount}(currency, to, amount);
        } else {
            deal(currency, address(unlocker), amount);
            unlocker.mintClaims(currency, to, amount);
        }
    }

    function _claims(address currency, address who) internal view returns (uint256) {
        return rpm.balanceOf(who, uint256(uint160(currency)));
    }

    function _approveAndDonate(address token, uint256 cid, uint256 amount) internal returns (uint256 received) {
        deal(token, donor, amount);
        vm.startPrank(donor);
        (bool ok,) = token.call(abi.encodeWithSignature("approve(address,uint256)", address(vault), amount));
        assertTrue(ok);
        received = vault.donate(cid, token, amount);
        vm.stopPrank();
    }

    function test_fork_liveContractsAreThere() public onlyFork {
        assertEq(block.chainid, 1);
        assertEq(vm.getBlockNumber(), FORK_BLOCK);
        assertGt(POOL_MANAGER.code.length, 0);
        assertEq(IRealToken(USDG).symbol(), "USDG");
        assertEq(IRealToken(USDG).decimals(), 6);
        assertEq(IRealToken(USDT).decimals(), 6);
        assertEq(vault.poolManager(), POOL_MANAGER);
        assertEq(vault.registryAdmin(), admin);
    }

    /// @notice A swap's whole charity share in USDG: real claims, PAY by the real manager's transfer, redeemed by the
    ///         receiver (unlock, burn, take), a cancelled hijack, the 48 hours, the claim wallet.
    function test_fork_xMode_usdg_fromSwapToClaimWallet() public onlyFork {
        (PoolId poolId, uint256 cid, address receiver) = _launchX(USDG);
        uint256 share = 3_500_000; // 0.35% of 1,000 USDG
        _mintClaims(USDG, address(hookC), share);
        hookC.afterSwap(address(hook), _swapCtx(poolId, USDG, share), SWAP_GAS, 1, true);
        assertLe(hookC.lastGasUsed() * 2, SWAP_GAS, "declared gas >= 2x measured");
        assertEq(_claims(USDG, receiver), share, "100% on the receiver");
        assertEq(_claims(USDG, address(hookC)), 0);

        vm.prank(stranger);
        assertEq(vault.forward(cid, USDG, true), share);
        assertEq(_claims(USDG, receiver), 0);
        assertEq(IRealToken(USDG).balanceOf(address(vault)), share);

        vm.startPrank(admin);
        vault.bindClaimWallet(X_USER, stranger); // hijacked
        vm.warp(vm.getBlockTimestamp() + 47 hours);
        vault.cancelPendingBind(X_USER);
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.stopPrank();
        uint256 unlockAt = vm.getBlockTimestamp() + 48 hours;
        vm.warp(unlockAt - 1);
        vm.expectRevert(abi.encodeWithSelector(DoninkCharityVault.ClaimTimelocked.selector, uint64(unlockAt)));
        vault.withdraw(cid, USDG);
        vm.warp(unlockAt);
        assertEq(vault.withdraw(cid, USDG), share);
        assertEq(IRealToken(USDG).balanceOf(claimWallet), share);
        assertEq(IRealToken(USDG).balanceOf(stranger), 0);
        assertEq(IRealToken(USDG).balanceOf(address(vault)), 0);
    }

    function test_fork_xMode_native_sunsetToTheFallbackOnly() public onlyFork {
        (PoolId poolId, uint256 cid,) = _launchX(NATIVE);
        _mintClaims(NATIVE, address(hookC), 0.35 ether);
        hookC.afterSwap(address(hook), _swapCtx(poolId, NATIVE, 0.35 ether), SWAP_GAS, 1, true);
        assertEq(vault.forward(cid, NATIVE, true), 0.35 ether);
        uint256 sunset = vault.campaign(cid).sunsetAt;
        vm.warp(sunset - 1);
        vm.expectRevert(abi.encodeWithSelector(DoninkCharityVault.SunsetNotReached.selector, uint64(sunset)));
        vault.sweepToFallback(cid, NATIVE);
        vm.warp(sunset);
        vault.sweepToFallback(cid, NATIVE);
        assertEq(endaoment.balance, 0.35 ether);
        assertEq(address(vault).balance, 0);
    }

    /// @notice Direct mode: the real claims land on the charity wallet, which can turn them into USDG through its
    ///         campaign's receiver without trusting anyone.
    function test_fork_directMode_claimsToTokens() public onlyFork {
        (PoolId poolId, uint256 cid) = _launchDirect(USDG);
        _mintClaims(USDG, address(hookC), 70e6);
        hookC.afterSwap(address(hook), _swapCtx(poolId, USDG, 70e6), SWAP_GAS, 1, true);
        assertEq(_claims(USDG, aark), 70e6);
        address receiver = vault.campaign(cid).receiver;
        vm.prank(aark);
        rpm.transfer(receiver, uint256(uint160(USDG)), 70e6);
        vault.forward(cid, USDG, true);
        vault.disburse(cid, USDG);
        assertEq(IRealToken(USDG).balanceOf(aark), 70e6);
        assertEq(vault.payoutAt(cid, 0).amount, 70e6);
    }

    /// @notice The real USDT returns no value from transfer and transferFrom.
    function test_fork_usdt_missingReturnValues() public onlyFork {
        (uint256 cid, address receiver) = _openDirect();
        assertEq(_approveAndDonate(USDT, cid, 10e6), 10e6);
        deal(USDT, receiver, 5e6);
        assertEq(vault.forward(cid, USDT, false), 5e6);
        _mintClaims(USDT, receiver, 2e6);
        assertEq(vault.forward(cid, USDT, true), 2e6);
        assertEq(vault.disburse(cid, USDT), 17e6);
        assertEq(IRealToken(USDT).balanceOf(aark), 17e6);
        assertEq(vault.totalLiabilities(USDT), 0);
    }

    /// @notice A claim wallet on USDC's blacklist: the payout reverts, the money stays owed, other currencies move.
    function test_fork_usdc_blacklistedClaimWallet_keepsTheBalanceCredited() public onlyFork {
        (uint256 cid,) = _openX();
        _approveAndDonate(USDC, cid, 25e6);
        _approveAndDonate(USDG, cid, 25e6);
        vm.prank(admin);
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        address blacklister = IRealUsdc(USDC).blacklister();
        vm.prank(blacklister);
        IRealUsdc(USDC).blacklist(claimWallet);
        vm.expectRevert(DoninkTransfer.TokenCallFailed.selector);
        vault.withdraw(cid, USDC);
        assertEq(vault.balanceOf(cid, USDC), 25e6);
        assertEq(vault.payoutCount(cid), 0);
        assertEq(vault.withdraw(cid, USDG), 25e6);
        vm.prank(blacklister);
        IRealUsdc(USDC).unBlacklist(claimWallet);
        assertEq(vault.withdraw(cid, USDC), 25e6);
    }

    /// @notice Nobody but the receiver can burn its claims, and nobody can reach its callback or flush.
    function test_fork_receiverClaimsCannotBeTaken() public onlyFork {
        (uint256 cid, address receiver) = _openX();
        _mintClaims(USDG, receiver, 9e6);
        vm.expectRevert();
        unlocker.burnFrom(USDG, receiver, 9e6);
        vm.expectRevert(DoninkXEscrowReceiver.NotPoolManager.selector);
        DoninkXEscrowReceiver(payable(receiver)).unlockCallback(abi.encode(USDG, uint256(9e6)));
        vm.expectRevert(DoninkXEscrowReceiver.NotVault.selector);
        DoninkXEscrowReceiver(payable(receiver)).flush(USDG, true);
        assertEq(vault.forward(cid, USDG, true), 9e6);
    }

    /// @notice Inside somebody else's unlock a redeeming forward reverts whole; the claims stay, and it works after.
    function test_fork_forwardInsideAnotherUnlock_revertsAndLosesNothing() public onlyFork {
        (uint256 cid, address receiver) = _openX();
        _mintClaims(USDG, receiver, 9e6);
        vm.expectRevert(bytes4(keccak256("AlreadyUnlocked()")));
        unlocker.callWhileUnlocked(address(vault), abi.encodeCall(vault.forward, (cid, USDG, true)));
        assertEq(_claims(USDG, receiver), 9e6);
        assertEq(vault.totalCredited(cid, USDG), 0);
        assertEq(vault.forward(cid, USDG, true), 9e6);
    }

    /// @notice At a wallet's gas a redeeming forward does all of its work against the real manager and token.
    function test_fork_walletGas_forwardRedeemsRealClaims() public onlyFork {
        (uint256 cid, address receiver) = _openX();
        _mintClaims(USDG, receiver, 9e6);
        _mintClaims(NATIVE, receiver, 1 ether);
        assertSameAtWalletGas(stranger, address(vault), abi.encodeCall(vault.forward, (cid, USDG, true)));
        assertSameAtWalletGas(stranger, address(vault), abi.encodeCall(vault.forward, (cid, NATIVE, true)));
    }
}
