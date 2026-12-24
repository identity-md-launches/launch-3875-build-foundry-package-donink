// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice The part of Hookit's HookRegistry a plugin needs to authenticate its caller.
/// @dev Signatures match the verified HookRegistry behind the live Ink ModuleRegistry.
interface IHookRegistry {
    /// @notice Whether `hook` was ever registered (deprecated hooks included).
    function isRegisteredHook(address hook) external view returns (bool);

    /// @notice Bit v is set iff a registered hook reports apiVersion v.
    function apiVersionMask() external view returns (uint64);
}

/// @notice The part of Hookit's ModuleRegistry a plugin needs: the pointer to the HookRegistry.
interface IModuleRegistry {
    function hookRegistry() external view returns (IHookRegistry);
}
