// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {DEFAULT_MAX_POT_BPS} from "./config/DoninkDefaults.sol";
import {DoninkCharityHook} from "../src/DoninkCharityHook.sol";
import {IDoninkCharityVault} from "../src/interfaces/IDoninkCharityVault.sol";

/// @title WorkshopManifest
/// @notice Prints the Hookit Workshop manifest of a deployed DoninkCharityHook as JSON: the plugin address, its
///         codehash as the chain reports it, the capability bits, the hook api mask and the declared gas limits,
///         in the shape of `ModuleRegistry.addModule`'s arguments.
/// @dev The script logs the JSON and returns it. The README gives the command to extract the JSON for submission.
contract WorkshopManifest is Script {
    /// @notice The proposed upper bound of the plugin's pot share. The plugin routes whatever its slot is allotted,
    ///         so the bound is the registry maximum; the share itself is chosen per launch (`potBps`).
    uint16 public constant PROPOSED_MAX_POT_BPS = DEFAULT_MAX_POT_BPS;

    error HookHasNoCode();
    error InvalidMaxPotBps();
    error HookNotBound();

    function run() external view returns (string memory json) {
        uint256 maxPotBps = vm.envExists("DONINK_MAX_POT_BPS") ? vm.envUint("DONINK_MAX_POT_BPS") : PROPOSED_MAX_POT_BPS;
        json = build(DoninkCharityHook(vm.envAddress("DONINK_HOOK")), maxPotBps);
        console2.log(json);
    }

    function build(DoninkCharityHook hook) public view returns (string memory) {
        return build(hook, PROPOSED_MAX_POT_BPS);
    }

    function build(DoninkCharityHook hook, uint256 maxPotBps) public view returns (string memory) {
        if (maxPotBps > 10_000) revert InvalidMaxPotBps();
        if (address(hook).code.length == 0) revert HookHasNoCode();
        return string.concat(
            "{", _identity(hook), ",", _declaration(hook, maxPotBps), ",", _limits(hook), ",", _compat(), "}"
        );
    }

    function _identity(DoninkCharityHook hook) private view returns (string memory) {
        address vault = address(hook.vault());
        if (vault.code.length == 0 || IDoninkCharityVault(vault).plugin() != address(hook)) revert HookNotBound();
        return string.concat(
            '"name":"DoninkCharityHook","chainId":',
            vm.toString(block.chainid),
            ',"plugin":"',
            vm.toString(address(hook)),
            '","codehash":"',
            vm.toString(address(hook).codehash),
            '","pluginApi":',
            vm.toString(uint256(hook.hookitPluginApi())),
            ',"moduleRegistry":"',
            vm.toString(hook.moduleRegistry()),
            '","vault":"',
            vm.toString(vault),
            '","vaultCodehash":"',
            vm.toString(vault.codehash),
            '","predecessor":"',
            vm.toString(hook.predecessor()),
            '"'
        );
    }

    function _declaration(DoninkCharityHook hook, uint256 maxPotBps) private view returns (string memory) {
        return string.concat(
            '"caps":"',
            vm.toString(uint256(hook.CAPS())),
            '","capsHex":"',
            vm.toString(abi.encodePacked(hook.CAPS())),
            '","capNames":["CAP_PAY","CAP_AFTER_SWAP"],"hookApiMask":',
            vm.toString(uint256(hook.HOOK_API_MASK())),
            ',"maxPotBps":',
            vm.toString(maxPotBps),
            ',"maxSurchargeBps":',
            vm.toString(uint256(hook.MAX_SURCHARGE_BPS())),
            ',"custody":[]'
        );
    }

    function _limits(DoninkCharityHook hook) private pure returns (string memory) {
        (uint32 launchGas, uint32[10] memory gas, uint8[4] memory maxIntents) = hook.declaredLimits();
        string memory gasList = "";
        for (uint256 p = 0; p < 10; ++p) {
            gasList = string.concat(gasList, p == 0 ? "" : ",", vm.toString(uint256(gas[p])));
        }
        string memory intentList = "";
        for (uint256 k = 0; k < 4; ++k) {
            intentList = string.concat(intentList, k == 0 ? "" : ",", vm.toString(uint256(maxIntents[k])));
        }
        return string.concat(
            '"limits":{"launchGas":',
            vm.toString(uint256(launchGas)),
            ',"gas":[',
            gasList,
            '],"maxIntents":[',
            intentList,
            ']},"limitsWord":"',
            vm.toString(bytes32(hook.limitsWord())),
            '"'
        );
    }

    function _compat() private pure returns (string memory) {
        return
            '"compat":{"incompatibleWith":[],"forbiddenBuiltins":0,"groups":0,"exclusiveGroups":0,"conflictGroups":0}';
    }
}
