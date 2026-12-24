// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

uint16 constant DEFAULT_MAX_POT_BPS = 10_000;

/// @notice Public defaults for the offline rehearsal and the Ink deployment.
/// @dev Solidity configuration keeps the scripts usable with Foundry filesystem access disabled.
abstract contract DoninkDefaults {
    uint256 public constant LOCAL_CHAIN_ID = 31337;
    uint256 public constant INK_CHAIN_ID = 57073;
    address public constant INK_MODULE_REGISTRY = 0x91f1622D49a09Ce2904E8f98650393eB3dAA2470;
    address public constant INK_POOL_MANAGER = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address public constant LEDGER_REGISTRY_ADMIN = 0x506AEC168001d147af25844cCa71d53ca8235C52;
}
