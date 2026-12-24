// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IHookPlugin} from "../src/interfaces/IHookPlugin.sol";
import {DoninkCharityHook} from "../src/DoninkCharityHook.sol";
import {DoninkCharityVault} from "../src/DoninkCharityVault.sol";
import {
    MockHookRegistry,
    MockModuleRegistry,
    MockPoolManager,
    MockHookC,
    DoninkTestToken,
    CharityWallet
} from "./mocks/Mocks.sol";

/// @notice Shared fixture: the local Hookit stand-ins, the vault, the plugin, two registered charities.
abstract contract DoninkBase is Test {
    MockHookRegistry internal hookRegistry;
    MockModuleRegistry internal moduleRegistry;
    MockPoolManager internal pm;
    MockHookC internal hookC;
    DoninkCharityVault internal vault;
    DoninkCharityHook internal hook;
    DoninkTestToken internal usdg;

    address internal admin = makeAddr("registryAdmin");
    address internal creator = makeAddr("creator");
    address internal donor = makeAddr("donor");
    address internal stranger = makeAddr("stranger");
    address internal claimWallet = makeAddr("claimWallet");
    address internal launchToken = makeAddr("launchToken");
    address internal aark;
    address internal endaoment;

    bytes32 internal constant AARK = keccak256("EIN:23-2090486");
    bytes32 internal constant ENDAOMENT = keccak256("DAF:endaoment");
    uint256 internal constant X_USER = 1234567890123456789;
    address internal constant NATIVE = address(0);
    /// @dev The declared gas limits, cached so a getter call never sits between `expectRevert` and its call.
    uint256 internal LAUNCH_GAS;
    uint256 internal SWAP_GAS;

    function setUp() public virtual {
        hookRegistry = new MockHookRegistry();
        moduleRegistry = new MockModuleRegistry(address(hookRegistry));
        pm = new MockPoolManager();
        hookC = new MockHookC(pm);
        hookRegistry.setRegistered(address(hookC), true);
        aark = address(new CharityWallet());
        endaoment = address(new CharityWallet());
        usdg = new DoninkTestToken(6, 0);

        vault = new DoninkCharityVault(admin, address(pm));
        hook = new DoninkCharityHook(address(moduleRegistry), address(vault));
        LAUNCH_GAS = hook.LAUNCH_GAS();
        SWAP_GAS = hook.AFTER_SWAP_GAS();
        vm.startPrank(admin);
        vault.bindPlugin(address(hook));
        vault.registerCharity(AARK, aark, false, keccak256("aark verification record"));
        vault.registerCharity(ENDAOMENT, endaoment, true, keccak256("endaoment verification record"));
        vm.stopPrank();
    }

    // ───────────── campaign helpers ─────────────

    function _openDirect() internal returns (uint256 id, address receiver) {
        return vault.openDirectCampaign(AARK);
    }

    function _openX() internal returns (uint256 id, address receiver) {
        return vault.openXCampaign(X_USER, ENDAOMENT, 0);
    }

    function _fundAndApprove(DoninkTestToken token, address who, uint256 amount) internal {
        token.mint(who, amount);
        vm.prank(who);
        token.approve(address(vault), amount);
    }

    // ───────────── hook C context helpers ─────────────

    function _key(MockHookC h, address token, address quote) internal pure returns (PoolKey memory key) {
        (address c0, address c1) = token < quote ? (token, quote) : (quote, token);
        key = PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: 0x800000,
            tickSpacing: 60,
            hooks: IHooks(address(h))
        });
    }

    function _launchCtx(MockHookC h, address token, address quote)
        internal
        view
        returns (IHookPlugin.LaunchCtx memory ctx)
    {
        ctx.key = _key(h, token, quote);
        ctx.poolId = PoolId.wrap(keccak256(abi.encode(ctx.key)));
        ctx.token = token;
        ctx.quote = Currency.wrap(quote);
        ctx.creator = creator;
        ctx.tokenIsCurrency0 = token < quote;
        ctx.tickLower = -887220;
        ctx.tickUpper = 887220;
        ctx.marketCount = 1;
        ctx.slotCount = 1;
        ctx.potBps = 3500;
        ctx.potBpsSum = 3500;
        ctx.caps = hook.CAPS();
        ctx.limits = hook.limitsWord();
    }

    function _initData(uint8 mode, uint256 campaignId, address payee) internal pure returns (bytes memory) {
        return abi.encode(DoninkCharityHook.LaunchConfig({mode: mode, campaignId: campaignId, payee: payee}));
    }

    function _swapCtx(PoolId poolId, address quote, uint256 available)
        internal
        view
        returns (IHookPlugin.AfterSwapCtx memory ctx)
    {
        ctx.poolId = poolId;
        ctx.token = launchToken;
        ctx.quote = Currency.wrap(quote);
        ctx.sender = stranger;
        ctx.origin = stranger;
        ctx.isBuy = true;
        ctx.exactInput = true;
        ctx.quoteNotional = available;
        ctx.feeTotal = available;
        ctx.sqrtPriceX96After = 79228162514264337593543950336;
        ctx.available = available;
    }

    /// @dev Launches an X-mode pool on `hookC` quoted in `quote`; returns the pool id, campaign id and receiver.
    function _launchX(address quote) internal returns (PoolId poolId, uint256 campaignId, address receiver) {
        (campaignId, receiver) = _openX();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, quote);
        hookC.launch(address(hook), ctx, _initData(2, campaignId, receiver), LAUNCH_GAS);
        poolId = ctx.poolId;
    }

    /// @dev Launches a direct-mode pool on `hookC` quoted in `quote`, paying the Aark wallet.
    function _launchDirect(address quote) internal returns (PoolId poolId, uint256 campaignId) {
        (campaignId,) = _openDirect();
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(hookC, launchToken, quote);
        hookC.launch(address(hook), ctx, _initData(1, campaignId, aark), LAUNCH_GAS);
        poolId = ctx.poolId;
    }
}
