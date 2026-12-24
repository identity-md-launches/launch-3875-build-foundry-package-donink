// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {HookPluginBase} from "./base/HookPluginBase.sol";
import {IHookPlugin} from "./interfaces/IHookPlugin.sol";
import {IDoninkCharityVault} from "./interfaces/IDoninkCharityVault.sol";
import {PluginCaps} from "./libraries/PluginCaps.sol";

/// @title DoninkCharityHook
/// @notice DONINK's Hookit plugin (plugin API v3). Whatever charity share Master hook C allots to this plugin's slot
///         is paid, whole, by one PAY intent to the pool's charity target: the campaign's verified charity wallet
///         (direct mode) or the campaign's CREATE2 X-escrow receiver of DoninkCharityVault (X mode).
/// @dev Adminless, immutable, not upgradeable. It holds no funds: hook C settles a PAY intent itself, as ERC-6909
///      claims of the quote currency on the PoolManager transferred to the target. `afterSwapPlugin` makes no
///      external call, loops over nothing and never reverts for a launched pool. The share is never split: there is
///      no operations, champion or default receiver.
contract DoninkCharityHook is HookPluginBase {
    /// @notice Direct mode: PAY to the campaign's verified charity wallet.
    uint8 public constant MODE_DIRECT = 1;
    /// @notice X mode: PAY to the campaign's CREATE2 X-escrow receiver.
    uint8 public constant MODE_X = 2;

    // ───────────── Workshop declaration (what the ModuleRegistry entry must say) ─────────────

    /// @notice Capability bits: CAP_AFTER_SWAP | CAP_PAY.
    uint64 public constant CAPS = PluginCaps.CAP_AFTER_SWAP | PluginCaps.CAP_PAY;
    /// @notice Hook api versions supported (bit 1).
    uint64 public constant HOOK_API_MASK = 2;
    /// @notice No fee surcharge.
    uint16 public constant MAX_SURCHARGE_BPS = 0;
    /// @notice Declared gas of point 0 (`onLaunch`).
    uint32 public constant LAUNCH_GAS = 400_000;
    /// @notice Declared gas of point 8 (`afterSwapPlugin`).
    uint32 public constant AFTER_SWAP_GAS = 100_000;
    /// @notice Declared intents of point 8: exactly one PAY.
    uint8 public constant MAX_INTENTS_AFTER_SWAP = 1;

    /// @notice The vault holding the Verified Charity Registry and the X-escrow campaigns.
    IDoninkCharityVault public immutable vault;

    /// @notice The creator's per-slot init data: `abi.encode(LaunchConfig)`, exactly 96 bytes.
    struct LaunchConfig {
        uint8 mode; // MODE_DIRECT or MODE_X
        uint256 campaignId; // campaign of DoninkCharityVault
        address payee; // the wallet (direct) or receiver (X) the creator expects; must equal the vault's route
    }

    struct PoolConfig {
        address target; // PAY target, fixed at launch
        uint8 mode;
        uint64 launchedAt;
        bytes32 charityId; // charity id (direct) or X profile key (X)
        uint256 campaignId;
        Currency quote;
    }

    struct PoolStats {
        uint192 totalRouted; // lifetime quote wei routed to the target
        uint64 routedSwaps; // swaps that routed a non-zero charity fee
    }

    mapping(address hook => mapping(PoolId poolId => PoolConfig)) private _config;
    mapping(address hook => mapping(PoolId poolId => PoolStats)) private _stats;

    /// @notice A pool was bound to its charity target (once, at launch).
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

    /// @notice A charity fee was routed: one PAY intent of `amount` quote wei to `target`.
    event CharityFeeRouted(
        address indexed hook,
        PoolId indexed poolId,
        bytes32 indexed charityId,
        Currency quote,
        address target,
        uint256 amount
    );

    error ZeroVault();
    error BadInitData();
    error BadMode();
    error ZeroPayee();
    error ForbiddenPayee();
    error VaultNotBound();
    error UnknownCampaign();
    error ModeMismatch();
    error UnverifiedCharity();
    error PayeeMismatch();
    error PayeeHasNoCode();
    error MissingCapabilities();

    constructor(address moduleRegistry_, address vault_) HookPluginBase(moduleRegistry_) {
        if (vault_ == address(0)) revert ZeroVault();
        vault = IDoninkCharityVault(vault_);
    }

    // ───────────── point 0 ─────────────

    /// @dev Validates the creator's init data against the vault. Reverts (the launch fails) on a zero payee, the
    ///      hook, this plugin or the vault as payee, an unknown campaign, a mode that is not the campaign's, a
    ///      charity that is not verified, a payee that is not the campaign's route, or a payee without code.
    function _onLaunch(LaunchCtx calldata ctx, bytes calldata initData)
        internal
        override
        returns (address[] memory custody)
    {
        if (initData.length != 96) revert BadInitData();
        LaunchConfig memory lc = abi.decode(initData, (LaunchConfig));
        // the slot must be able to do what this plugin does, or the charity share would never leave hook C
        if (ctx.caps & CAPS != CAPS) revert MissingCapabilities();
        bytes32 subject = _validate(lc);
        _config[msg.sender][ctx.poolId] = PoolConfig({
            target: lc.payee,
            mode: lc.mode,
            launchedAt: uint64(block.timestamp),
            charityId: subject,
            campaignId: lc.campaignId,
            quote: ctx.quote
        });
        _emitConfigured(ctx.poolId, ctx.token);
        return new address[](0); // this plugin never holds launch tokens
    }

    /// @dev The launch checks that read the vault. `msg.sender` is the authenticated hook.
    function _validate(LaunchConfig memory lc) private view returns (bytes32 subject) {
        if (lc.mode != MODE_DIRECT && lc.mode != MODE_X) revert BadMode();
        address payee = lc.payee;
        if (payee == address(0)) revert ZeroPayee();
        if (payee == msg.sender || payee == address(this) || payee == address(vault)) revert ForbiddenPayee();
        if (vault.plugin() != address(this)) revert VaultNotBound();
        uint8 kind;
        address target;
        bool active;
        (kind, subject, target, active) = vault.campaignRoute(lc.campaignId);
        if (kind == 0) revert UnknownCampaign();
        if (kind != lc.mode) revert ModeMismatch();
        if (!active) revert UnverifiedCharity();
        if (target != payee) revert PayeeMismatch();
        // Workshop rule: a PAY receiver has code on chain (it must be able to redeem or move ERC-6909 claims)
        if (payee.code.length == 0) revert PayeeHasNoCode();
    }

    function _emitConfigured(PoolId poolId, address token) private {
        PoolConfig storage cfg = _config[msg.sender][poolId];
        emit CharityPoolConfigured(
            msg.sender, poolId, cfg.charityId, cfg.mode, cfg.campaignId, cfg.quote, token, cfg.target
        );
    }

    // ───────────── point 8 ─────────────

    /// @inheritdoc IHookPlugin
    /// @dev 100% of `ctx.available` goes to the pool's target by one PAY intent; no rebate. No external call, no
    ///      loop. An allotment of zero returns no intent. Hook C treats an amount above 2^128 - 1 as over the
    ///      allotment, so the intent is capped there (the remainder stays in the slot for the next swap).
    function afterSwapPlugin(AfterSwapCtx calldata ctx)
        external
        override
        returns (uint256 rebate, Intent[] memory intents)
    {
        _requireLaunched(ctx.poolId);
        uint256 amount = ctx.available;
        if (amount == 0) return (0, new Intent[](0));
        if (amount > type(uint128).max) amount = type(uint128).max;

        PoolConfig storage cfg = _config[msg.sender][ctx.poolId];
        address target = cfg.target;
        PoolStats storage s = _stats[msg.sender][ctx.poolId];
        unchecked {
            // 2^64 swaps of 2^128 wei each are needed to wrap either counter
            s.totalRouted += uint192(amount);
            s.routedSwaps += 1;
        }
        intents = new Intent[](1);
        intents[0] = Intent({kind: PluginCaps.KIND_PAY, to: target, amount: amount});
        emit CharityFeeRouted(msg.sender, ctx.poolId, cfg.charityId, ctx.quote, target, amount);
        return (0, intents);
    }

    // ───────────── views ─────────────

    /// @notice The charity route of a launched pool (all zero when the pool was never launched here).
    function poolConfig(address hook, PoolId poolId) external view returns (PoolConfig memory) {
        return _config[hook][poolId];
    }

    /// @notice Lifetime counters of a pool for the impact dashboard.
    /// @return totalRouted Quote wei routed to the charity target since launch.
    /// @return routedSwaps Swaps that routed a non-zero charity fee.
    function poolStats(address hook, PoolId poolId) external view returns (uint256 totalRouted, uint256 routedSwaps) {
        PoolStats storage s = _stats[hook][poolId];
        return (s.totalRouted, s.routedSwaps);
    }

    /// @notice The declared limits in the ModuleRegistry's `PluginLimitsDecl` shape.
    /// @return launchGas Gas of point 0.
    /// @return gas Gas of points 1..10 (index p-1): only point 8 is subscribed.
    /// @return maxIntents Max intents of points 4, 6, 8, 10: one at point 8.
    function declaredLimits()
        public
        pure
        returns (uint32 launchGas, uint32[10] memory gas, uint8[4] memory maxIntents)
    {
        launchGas = LAUNCH_GAS;
        gas[PluginCaps.POINT_AFTER_SWAP_INDEX] = AFTER_SWAP_GAS;
        maxIntents[PluginCaps.INTENTS_AFTER_SWAP_INDEX] = MAX_INTENTS_AFTER_SWAP;
    }

    /// @notice The declared limits packed as hook C's `_limits` word: 20 bits of gas per point from bit 0, then 4
    ///         bits of max intents per after-point from bit 200.
    function limitsWord() external pure returns (uint256 word) {
        (, uint32[10] memory gas, uint8[4] memory maxIntents) = declaredLimits();
        for (uint256 p = 0; p < 10; ++p) {
            word |= uint256(gas[p]) << (20 * p);
        }
        for (uint256 k = 0; k < 4; ++k) {
            word |= uint256(maxIntents[k]) << (200 + 4 * k);
        }
    }
}
