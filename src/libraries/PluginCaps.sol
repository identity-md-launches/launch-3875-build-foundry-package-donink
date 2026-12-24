// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title PluginCaps
/// @notice The plugin-port constants this package uses, with the values of Hookit's `PluginPortConstants`
///         (verified source of the live Ink ModuleRegistry and Master hook C).
library PluginCaps {
    uint16 internal constant PLUGIN_API = 3;
    uint256 internal constant MAX_PLUGIN_CALL_GAS = 1_000_000;
    uint256 internal constant MIN_PLUGIN_CALL_GAS = 10_000;
    uint256 internal constant MAX_INTENTS_CEILING = 8;

    /// @dev Intent kind 1, PAY(to, amount), is gated by capability bit 0.
    uint64 internal constant CAP_PAY = 1 << 0;
    /// @dev Hook point 8 (afterSwapPlugin) is gated by capability bit 16.
    uint64 internal constant CAP_AFTER_SWAP = 1 << 16;

    uint8 internal constant KIND_PAY = 1;
    /// @dev Index of hook point 8 in `PluginLimitsDecl.gas` (points 1..10 at index p-1).
    uint256 internal constant POINT_AFTER_SWAP_INDEX = 7;
    /// @dev Index of hook point 8 in `PluginLimitsDecl.maxIntents` (points 4, 6, 8, 10).
    uint256 internal constant INTENTS_AFTER_SWAP_INDEX = 2;
}
