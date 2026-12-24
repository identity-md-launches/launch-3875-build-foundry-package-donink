// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IHookPlugin, IHookPluginSuccessor} from "../interfaces/IHookPlugin.sol";
import {IModuleRegistry} from "../interfaces/IModuleRegistry.sol";
import {PluginCaps} from "../libraries/PluginCaps.sol";

/// @title HookPluginBase
/// @notice Base of a Hookit plugin (plugin API v3): caller authentication, one-shot launch per (hook, poolId) and an
///         authenticated no-op with the exact return shape for every callback a plugin does not use.
/// @dev Rules it enforces for every derived plugin:
///      - authenticate first: `onLaunch` accepts only a hook registered in the ModuleRegistry's HookRegistry, whose
///        address is the pool key's hook and whose pool id is the hash of that key; every later callback accepts
///        only a (msg.sender, poolId) pair that was launched;
///      - state is keyed by (hook, poolId), so two registered hooks can never read or write each other's pools;
///      - the base holds no funds and has no owner.
abstract contract HookPluginBase is IHookPluginSuccessor {
    /// @notice The Hookit ModuleRegistry this plugin trusts to name registered hooks.
    address public immutable moduleRegistry;

    mapping(address hook => mapping(PoolId poolId => bool launched)) private _launched;

    error ZeroModuleRegistry();
    error NotRegisteredHook();
    error HookMismatch();
    error PoolIdMismatch();
    error AlreadyLaunched();
    error NotLaunched();
    error NotModuleRegistry();

    constructor(address moduleRegistry_) {
        if (moduleRegistry_ == address(0)) revert ZeroModuleRegistry();
        moduleRegistry = moduleRegistry_;
    }

    /// @inheritdoc IHookPlugin
    function hookitPluginApi() external pure returns (uint16) {
        return PluginCaps.PLUGIN_API;
    }

    /// @notice Whether `hook` launched `poolId` on this plugin.
    function isLaunched(address hook, PoolId poolId) public view returns (bool) {
        return _launched[hook][poolId];
    }

    // ───────────── point 0 ─────────────

    /// @inheritdoc IHookPlugin
    function onLaunch(LaunchCtx calldata ctx, bytes calldata initData) external returns (address[] memory custody) {
        if (!IModuleRegistry(moduleRegistry).hookRegistry().isRegisteredHook(msg.sender)) revert NotRegisteredHook();
        if (address(ctx.key.hooks) != msg.sender) revert HookMismatch();
        if (PoolId.unwrap(ctx.poolId) != keccak256(abi.encode(ctx.key))) revert PoolIdMismatch();
        if (_launched[msg.sender][ctx.poolId]) revert AlreadyLaunched();
        _launched[msg.sender][ctx.poolId] = true;
        custody = _onLaunch(ctx, initData);
    }

    /// @dev Called once per (hook, poolId), after authentication. Returns the custody accounts (at most three).
    function _onLaunch(LaunchCtx calldata ctx, bytes calldata initData)
        internal
        virtual
        returns (address[] memory custody);

    /// @dev Later callbacks: the caller must be the hook that launched this pool.
    function _requireLaunched(PoolId poolId) internal view {
        if (!_launched[msg.sender][poolId]) revert NotLaunched();
    }

    // ───────────── points 1-2: exactly 0 bytes ─────────────

    /// @inheritdoc IHookPlugin
    function beforeInitializePlugin(InitCtx calldata ctx) external view virtual {
        _requireLaunched(ctx.poolId);
    }

    /// @inheritdoc IHookPlugin
    function afterInitializePlugin(InitCtx calldata ctx) external view virtual {
        _requireLaunched(ctx.poolId);
    }

    // ───────────── points 3-6 ─────────────

    /// @inheritdoc IHookPlugin
    function beforeAddLiquidityPlugin(LiquidityCtx calldata ctx)
        external
        view
        virtual
        returns (uint8 guard, uint16 reason)
    {
        _requireLaunched(ctx.poolId);
        return (0, 0);
    }

    /// @inheritdoc IHookPlugin
    function afterAddLiquidityPlugin(AfterLiquidityCtx calldata ctx)
        external
        view
        virtual
        returns (uint256 lpRebate, Intent[] memory intents)
    {
        _requireLaunched(ctx.poolId);
        return (0, new Intent[](0));
    }

    /// @inheritdoc IHookPlugin
    function beforeRemoveLiquidityPlugin(LiquidityCtx calldata ctx)
        external
        view
        virtual
        returns (uint8 guard, uint16 reason)
    {
        _requireLaunched(ctx.poolId);
        return (0, 0);
    }

    /// @inheritdoc IHookPlugin
    function afterRemoveLiquidityPlugin(AfterLiquidityCtx calldata ctx)
        external
        view
        virtual
        returns (uint256 lpReward, Intent[] memory intents)
    {
        _requireLaunched(ctx.poolId);
        return (0, new Intent[](0));
    }

    // ───────────── points 7-8 ─────────────

    /// @inheritdoc IHookPlugin
    function beforeSwapPlugin(SwapCtx calldata ctx) external view virtual returns (BeforeSwapResult memory result) {
        _requireLaunched(ctx.poolId);
        return result; // all zero: allow, no surcharge, no cap, no rebate
    }

    /// @inheritdoc IHookPlugin
    function afterSwapPlugin(AfterSwapCtx calldata ctx)
        external
        virtual
        returns (uint256 rebate, Intent[] memory intents)
    {
        _requireLaunched(ctx.poolId);
        return (0, new Intent[](0));
    }

    // ───────────── points 9-10 ─────────────

    /// @inheritdoc IHookPlugin
    function beforeDonatePlugin(DonateCtx calldata ctx) external view virtual returns (uint8 guard, uint16 reason) {
        _requireLaunched(ctx.poolId);
        return (0, 0);
    }

    /// @inheritdoc IHookPlugin
    function afterDonatePlugin(DonateCtx calldata ctx)
        external
        view
        virtual
        returns (uint256 zero, Intent[] memory intents)
    {
        _requireLaunched(ctx.poolId);
        return (0, new Intent[](0));
    }

    // ───────────── successor extension ─────────────

    /// @inheritdoc IHookPluginSuccessor
    function predecessor() external view virtual returns (address) {
        return address(0);
    }

    /// @inheritdoc IHookPluginSuccessor
    /// @dev Only the ModuleRegistry may call it (`migrateSuccessor`). The base has nothing to migrate, so an
    ///      authenticated call changes nothing.
    function migrate(bytes calldata) external virtual {
        if (msg.sender != moduleRegistry) revert NotModuleRegistry();
    }
}
