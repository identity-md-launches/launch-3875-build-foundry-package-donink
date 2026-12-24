// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {DoninkCharityVault} from "../src/DoninkCharityVault.sol";
import {DoninkCharityHook} from "../src/DoninkCharityHook.sol";

/// @title DeployDonink
/// @notice Deploys DONINK on Ink (chain 57073): the vault, then the plugin, binds the plugin to the vault and starts
///         the handover of the registry admin to the Ledger. The Ledger completes it with `acceptRegistryAdmin()`.
/// @dev The deployer key is read from the environment variable DEPLOYER_PRIVATE_KEY and from nowhere else. `run()`
///      only reads the environment and calls `deploy`, which the tests call directly.
///
///      Dry run (no transaction is sent without `--broadcast`):
///        DEPLOYER_PRIVATE_KEY=0x... forge script script/DeployDonink.s.sol:DeployDonink \
///          --rpc-url https://rpc-gel.inkonchain.com
contract DeployDonink is Script {
    uint256 public constant INK_CHAIN_ID = 57073;
    /// @notice Hookit ModuleRegistry on Ink.
    address public constant INK_MODULE_REGISTRY = 0x91f1622D49a09Ce2904E8f98650393eB3dAA2470;
    /// @notice Uniswap v4 PoolManager on Ink.
    address public constant INK_POOL_MANAGER = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    /// @notice BananaLabs' Ledger, the intended registry admin.
    address public constant LEDGER_REGISTRY_ADMIN = 0x506AEC168001d147af25844cCa71d53ca8235C52;

    struct Config {
        address moduleRegistry;
        address poolManager;
        address deployer; // the account that sends the transactions; first registry admin
        address ledger; // receives the registry admin handover
    }

    error WrongChain(uint256 chainId);
    error BadConfig();
    error PostDeployCheckFailed();

    function inkConfig(address deployer) public pure returns (Config memory) {
        return Config({
            moduleRegistry: INK_MODULE_REGISTRY,
            poolManager: INK_POOL_MANAGER,
            deployer: deployer,
            ledger: LEDGER_REGISTRY_ADMIN
        });
    }

    function run() external returns (DoninkCharityVault vault, DoninkCharityHook hook) {
        if (block.chainid != INK_CHAIN_ID) revert WrongChain(block.chainid);
        uint256 deployerKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        Config memory cfg = inkConfig(vm.addr(deployerKey));
        vm.startBroadcast(deployerKey);
        (vault, hook) = deploy(cfg);
        vm.stopBroadcast();

        console2.log("DoninkCharityVault", address(vault));
        console2.log("DoninkCharityHook ", address(hook));
        console2.log("hook codehash:");
        console2.logBytes32(address(hook).codehash);
        console2.log("pending registry admin (must call acceptRegistryAdmin):", cfg.ledger);
    }

    /// @notice The four steps, in order. The caller must be `cfg.deployer`.
    function deploy(Config memory cfg) public returns (DoninkCharityVault vault, DoninkCharityHook hook) {
        if (
            cfg.moduleRegistry == address(0) || cfg.poolManager == address(0) || cfg.deployer == address(0)
                || cfg.ledger == address(0)
        ) revert BadConfig();

        vault = new DoninkCharityVault(cfg.deployer, cfg.poolManager); // 1. the vault
        hook = new DoninkCharityHook(cfg.moduleRegistry, address(vault)); // 2. the plugin
        vault.bindPlugin(address(hook)); // 3. one-shot binding
        vault.transferRegistryAdmin(cfg.ledger); // 4. handover, completed by the Ledger

        if (
            vault.plugin() != address(hook) || address(hook.vault()) != address(vault)
                || hook.moduleRegistry() != cfg.moduleRegistry || vault.poolManager() != cfg.poolManager
                || vault.pendingRegistryAdmin() != cfg.ledger || hook.hookitPluginApi() != 3
        ) revert PostDeployCheckFailed();
    }
}
