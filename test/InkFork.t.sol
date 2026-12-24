// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IHookPlugin} from "../src/interfaces/IHookPlugin.sol";
import {IModuleRegistry, IHookRegistry} from "../src/interfaces/IModuleRegistry.sol";
import {HookPluginBase} from "../src/base/HookPluginBase.sol";
import {DoninkCharityHook} from "../src/DoninkCharityHook.sol";
import {DoninkCharityVault} from "../src/DoninkCharityVault.sol";
import {DeployDonink} from "../script/DeployDonink.s.sol";
import {CharityWallet, MockHookC, MockPoolManager} from "./mocks/Mocks.sol";

struct LivePluginLimitsDecl {
    uint32 launchGas;
    uint32[10] gas;
    uint8[4] maxIntents;
}

struct LiveCompatDecl {
    uint32[] incompatibleWith;
    uint16 forbiddenBuiltins;
    uint64 groups;
    uint64 exclusiveGroups;
    uint64 conflictGroups;
}

/// @dev The live ModuleRegistry's registration entry point (verified source on Ink).
interface ILiveModuleRegistry {
    function admin() external view returns (address);
    function moduleCount() external view returns (uint32);
    function addModule(
        address plugin,
        uint64 caps,
        uint64 hookApiMask,
        LivePluginLimitsDecl calldata limits,
        uint16 maxPotBps,
        uint16 maxSurchargeBps,
        LiveCompatDecl calldata compat,
        bytes32 metadataHash
    ) external returns (uint32 id);
}

interface ILivePoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function mint(address to, uint256 id, uint256 amount) external;
    function balanceOf(address owner, uint256 id) external view returns (uint256);
}

interface ILiveToken {
    function balanceOf(address) external view returns (uint256);
    function decimals() external view returns (uint8);
    function symbol() external view returns (string memory);
    function transfer(address, uint256) external returns (bool);
}

/// @dev Mints real ERC-6909 claims on the live PoolManager the way hook C's fee flow leaves them: settle the
///      currency into the manager, mint the claim to the receiver.
contract LiveClaimsMinter {
    ILivePoolManager internal immutable pm;

    constructor(address pm_) {
        pm = ILivePoolManager(pm_);
    }

    function mintClaims(address currency, address to, uint256 amount) external payable {
        pm.unlock(abi.encode(currency, to, amount));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(pm), "not the manager");
        (address currency, address to, uint256 amount) = abi.decode(data, (address, address, uint256));
        if (currency == address(0)) {
            pm.settle{value: amount}();
        } else {
            pm.sync(currency);
            require(ILiveToken(currency).transfer(address(pm), amount), "transfer");
            pm.settle();
        }
        pm.mint(to, uint256(uint160(currency)), amount);
        return "";
    }
}

/// @notice Ink L2 fork tests against the live ModuleRegistry, Master hook C, PoolManager and USDG.
/// @dev They run when INK_RPC_URL is set (optionally INK_FORK_BLOCK) and are skipped otherwise:
///        INK_RPC_URL=https://rpc-gel.inkonchain.com forge test --match-contract InkForkTest
contract InkForkTest is Test {
    address internal constant MODULE_REGISTRY = 0x91f1622D49a09Ce2904E8f98650393eB3dAA2470;
    address internal constant HOOK_C = 0x4b533C432516FC1Be4b0bAEFe6BFF0942AD87FfF;
    address internal constant FACTORY_C = 0x145c3F3560c23fDA93eA79f2EfeB7f33D8A9Ff3e;
    address internal constant POOL_MANAGER = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address internal constant USDG = 0xe343167631d89B6Ffc58B88d6b7fB0228795491D;
    address internal constant DONINK = 0x3a1C386C736e640f85D72A384C52A006Bd3b3Bb8;
    address internal constant LEDGER = 0x506AEC168001d147af25844cCa71d53ca8235C52;

    bytes32 internal constant AARK = keccak256("EIN:23-2090486");
    bytes32 internal constant ENDAOMENT = keccak256("DAF:endaoment");
    uint256 internal constant X_USER = 1234567890123456789;

    bool internal forked;
    DeployDonink internal deployer;
    DoninkCharityVault internal vault;
    DoninkCharityHook internal hook;
    address internal aark;
    address internal endaoment;
    address internal claimWallet = makeAddr("claimWallet");

    function setUp() public {
        string memory url = vm.envOr("INK_RPC_URL", string(""));
        if (bytes(url).length == 0) return;
        uint256 forkBlock = vm.envOr("INK_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(url);
        else vm.createSelectFork(url, forkBlock);
        forked = true;

        // the deploy script's own steps, with the Ink configuration, then the Ledger accepts
        deployer = new DeployDonink();
        (vault, hook) = deployer.deploy(deployer.inkConfig(address(deployer)));
        vm.prank(LEDGER);
        vault.acceptRegistryAdmin();

        aark = address(new CharityWallet());
        endaoment = address(new CharityWallet());
        vm.startPrank(LEDGER);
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

    function _launchCtx(address quote) internal view returns (IHookPlugin.LaunchCtx memory ctx) {
        (address c0, address c1) = DONINK < quote ? (DONINK, quote) : (quote, DONINK);
        ctx.key = PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: 0x800000,
            tickSpacing: 60,
            hooks: IHooks(HOOK_C)
        });
        ctx.poolId = PoolId.wrap(keccak256(abi.encode(ctx.key)));
        ctx.token = DONINK;
        ctx.quote = Currency.wrap(quote);
        ctx.creator = LEDGER;
        ctx.tokenIsCurrency0 = DONINK < quote;
        ctx.slotCount = 1;
        ctx.potBps = 3500;
        ctx.potBpsSum = 3500;
        ctx.caps = hook.CAPS();
        ctx.limits = hook.limitsWord();
    }

    function test_fork_liveAddressesAreWhatTheBriefSays() public onlyFork {
        assertEq(block.chainid, 57073);
        IHookRegistry registry = IModuleRegistry(MODULE_REGISTRY).hookRegistry();
        assertTrue(registry.isRegisteredHook(HOOK_C), "hook C is registered");
        assertFalse(registry.isRegisteredHook(address(this)));
        assertEq(registry.apiVersionMask() & hook.HOOK_API_MASK(), hook.HOOK_API_MASK(), "hookApiMask is registered");
        assertEq(ILiveToken(USDG).decimals(), 6);
        assertEq(ILiveToken(USDG).symbol(), "USDG");
        assertGt(POOL_MANAGER.code.length, 0);
        assertGt(FACTORY_C.code.length, 0);
        assertGt(DONINK.code.length, 0);
        assertEq(hook.moduleRegistry(), MODULE_REGISTRY);
        assertEq(vault.poolManager(), POOL_MANAGER);
        assertEq(vault.registryAdmin(), LEDGER);
    }

    /// @notice The SDK harness pattern against live state: the registered hook C calls the plugin with exactly the
    ///         declared gas, and the returndata has the exact shape hook C decodes.
    function test_fork_hookC_launchesAndSwaps_withDeclaredGas() public onlyFork {
        (uint256 cid, address receiver) = vault.openXCampaign(X_USER, ENDAOMENT, 0);
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(USDG);
        bytes memory initData = abi.encode(DoninkCharityHook.LaunchConfig({mode: 2, campaignId: cid, payee: receiver}));

        // an unregistered caller is refused by the live registry
        vm.expectRevert(HookPluginBase.NotRegisteredHook.selector);
        hook.onLaunch(ctx, initData);

        // Hook C's builder launches are not enabled yet, so the harness code stands at hook C's live address: the
        // caller the live registry authenticates is hook C itself, and every call is a nested CALL with exactly the
        // declared gas, size-checked the way hook C does it.
        assertGt(HOOK_C.code.length, 0, "hook C is deployed");
        uint256 launchGas = hook.LAUNCH_GAS();
        uint256 swapGas = hook.AFTER_SWAP_GAS();
        vm.etch(HOOK_C, address(new MockHookC(MockPoolManager(POOL_MANAGER))).code);
        MockHookC hookC = MockHookC(HOOK_C);

        address[] memory custody = hookC.launch(address(hook), ctx, initData, launchGas);
        assertEq(custody.length, 0);
        assertEq(hookC.lastReturnSize(), 64, "empty custody array");
        assertLe(hookC.lastGasUsed() * 2, launchGas, "declared launch gas >= 2x measured against the live registry");

        IHookPlugin.AfterSwapCtx memory swap;
        swap.poolId = ctx.poolId;
        swap.token = DONINK;
        swap.quote = ctx.quote;
        swap.isBuy = true;
        swap.available = 3_500_000; // 3.5 USDG: 0.35% of a 1,000 USDG swap
        (uint256 rebate, IHookPlugin.Intent[] memory intents) = hookC.afterSwap(address(hook), swap, swapGas, 1, false);
        assertEq(hookC.lastReturnSize(), 192, "96 + 96 * 1 bytes");
        assertLe(hookC.lastGasUsed() * 2, swapGas, "declared gas >= 2x measured");
        assertEq(rebate, 0);
        assertEq(intents.length, 1);
        assertEq(intents[0].kind, 1);
        assertEq(intents[0].to, receiver);
        assertEq(intents[0].amount, 3_500_000);
        assertGt(receiver.code.length, 0, "the PAY receiver has code on chain");
    }

    /// @notice The live ModuleRegistry accepts the declaration the manifest carries (run as its admin on the fork).
    function test_fork_liveRegistryAcceptsTheDeclaration() public onlyFork {
        ILiveModuleRegistry registry = ILiveModuleRegistry(MODULE_REGISTRY);
        (uint32 launchGas, uint32[10] memory gas, uint8[4] memory maxIntents) = hook.declaredLimits();
        LivePluginLimitsDecl memory limits =
            LivePluginLimitsDecl({launchGas: launchGas, gas: gas, maxIntents: maxIntents});
        LiveCompatDecl memory compat;
        uint32 countBefore = registry.moduleCount();
        address registryAdmin = registry.admin();
        uint64 caps = hook.CAPS();
        uint64 hookApiMask = hook.HOOK_API_MASK();
        uint16 maxSurchargeBps = hook.MAX_SURCHARGE_BPS();
        vm.prank(registryAdmin);
        uint32 id = registry.addModule(
            address(hook),
            caps,
            hookApiMask,
            limits,
            10_000,
            maxSurchargeBps,
            compat,
            keccak256("donink workshop review")
        );
        assertEq(id, countBefore + 1);
        assertEq(registry.moduleCount(), countBefore + 1);
    }

    /// @notice Real USDG and real ETH claims on the live PoolManager, redeemed by the receiver and paid out.
    function test_fork_receiverRedeemsLiveClaims_usdgAndNative() public onlyFork {
        (uint256 cid, address receiver) = vault.openXCampaign(X_USER, ENDAOMENT, 0);
        LiveClaimsMinter minter = new LiveClaimsMinter(POOL_MANAGER);
        ILivePoolManager pm = ILivePoolManager(POOL_MANAGER);
        uint256 usdgId = uint256(uint160(USDG));

        deal(USDG, address(minter), 250e6);
        minter.mintClaims(USDG, receiver, 250e6);
        minter.mintClaims{value: 0.5 ether}(address(0), receiver, 0.5 ether);
        assertEq(pm.balanceOf(receiver, usdgId), 250e6);
        assertEq(pm.balanceOf(receiver, 0), 0.5 ether);

        assertEq(vault.forward(cid, USDG, true), 250e6, "credited exactly what arrived");
        assertEq(vault.forward(cid, address(0), true), 0.5 ether);
        assertEq(pm.balanceOf(receiver, usdgId), 0);
        assertEq(ILiveToken(USDG).balanceOf(address(vault)), 250e6);
        assertEq(vault.totalLiabilities(USDG), 250e6);

        vm.prank(LEDGER);
        vault.bindClaimWallet(X_USER, claimWallet);
        vm.warp(block.timestamp + 48 hours);
        vault.withdraw(cid, USDG);
        vault.withdraw(cid, address(0));
        assertEq(ILiveToken(USDG).balanceOf(claimWallet), 250e6);
        assertEq(claimWallet.balance, 0.5 ether);
        assertEq(ILiveToken(USDG).balanceOf(address(vault)), 0);
    }

    /// @notice A direct campaign with live USDG: donation, permissionless disbursement, record.
    function test_fork_directCampaign_usdgDonationAndDisbursement() public onlyFork {
        (uint256 cid,) = vault.openDirectCampaign(AARK);
        address donor = makeAddr("donor");
        deal(USDG, donor, 100e6);
        vm.startPrank(donor);
        (bool ok,) = USDG.call(abi.encodeWithSignature("approve(address,uint256)", address(vault), 100e6));
        assertTrue(ok);
        assertEq(vault.donate(cid, USDG, 100e6), 100e6);
        vm.stopPrank();
        vault.disburse(cid, USDG);
        assertEq(ILiveToken(USDG).balanceOf(aark), 100e6);
        assertEq(vault.payoutCount(cid), 1);
    }
}
