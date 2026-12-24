// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, VmSafe, console2} from "forge-std/Script.sol";
import {DoninkDefaults} from "./config/DoninkDefaults.sol";
import {DoninkCharityVault} from "../src/DoninkCharityVault.sol";
import {DoninkCharityHook} from "../src/DoninkCharityHook.sol";
import {IModuleRegistry} from "../src/interfaces/IModuleRegistry.sol";
import {MockHookRegistry, MockModuleRegistry, MockPoolManager} from "../test/mocks/Mocks.sol";

/// @title DeployDonink
/// @notice Rehearses the four deployment transactions locally or prepares them for a configured network.
/// @dev The Ledger completes the handover with `acceptRegistryAdmin()`.
contract DeployDonink is Script, DoninkDefaults {
    struct Config {
        address moduleRegistry;
        address poolManager;
        address deployer; // the account that sends the transactions; first registry admin
        address ledger; // receives the registry admin handover
    }

    error WrongChain(uint256 chainId);
    error TargetChainRequired();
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
        bool local = !vm.envExists("DONINK_CHAIN_ID");
        uint256 targetChainId = local ? LOCAL_CHAIN_ID : vm.envUint("DONINK_CHAIN_ID");
        if (block.chainid != targetChainId) revert WrongChain(block.chainid);

        Config memory cfg;
        uint256 deployerKey;
        if (local) {
            if (!vm.isContext(VmSafe.ForgeContext.ScriptDryRun)) revert TargetChainRequired();
            // Fixtures only exist in the rehearsal EVM. Create them outside the four recorded transactions.
            cfg.moduleRegistry = address(new MockModuleRegistry(address(new MockHookRegistry())));
            cfg.poolManager = address(new MockPoolManager());
            cfg.ledger = LEDGER_REGISTRY_ADMIN;
            cfg.deployer = msg.sender;
        } else {
            deployerKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
            cfg.deployer = vm.addr(deployerKey);
            if (block.chainid == INK_CHAIN_ID) cfg = inkConfig(cfg.deployer);
        }
        cfg.moduleRegistry = _addressOrDefault("DONINK_MODULE_REGISTRY", cfg.moduleRegistry);
        cfg.poolManager = _addressOrDefault("DONINK_POOL_MANAGER", cfg.poolManager);
        cfg.ledger = _addressOrDefault("DONINK_LEDGER", cfg.ledger);

        if (local) vm.startBroadcast(cfg.deployer);
        else vm.startBroadcast(deployerKey);
        (vault, hook) = deploy(cfg);
        vm.stopBroadcast();

        console2.log("DoninkCharityVault", address(vault));
        console2.log("DoninkCharityHook ", address(hook));
        console2.log("hook codehash:");
        console2.logBytes32(address(hook).codehash);
        console2.log("pending registry admin (must call acceptRegistryAdmin):", cfg.ledger);
    }

    // An explicitly supplied but malformed address must stop deployment.
    function _addressOrDefault(string memory name, address defaultAddress) private view returns (address) {
        return vm.envExists(name) ? vm.envAddress(name) : defaultAddress;
    }

    /// @notice Executes the four steps as the script's active broadcaster, or as this contract in a unit test.
    function deploy(Config memory cfg) public returns (DoninkCharityVault vault, DoninkCharityHook hook) {
        if (
            cfg.moduleRegistry.code.length == 0 || cfg.poolManager.code.length == 0 || cfg.deployer == address(0)
                || cfg.ledger == address(0)
        ) revert BadConfig();
        if (address(IModuleRegistry(cfg.moduleRegistry).hookRegistry()).code.length == 0) revert BadConfig();

        vault = new DoninkCharityVault(cfg.deployer, cfg.poolManager); // 1. the vault
        hook = new DoninkCharityHook(cfg.moduleRegistry, address(vault)); // 2. the plugin
        vault.bindPlugin(address(hook)); // 3. one-shot binding
        vault.transferRegistryAdmin(cfg.ledger); // 4. handover, completed by the Ledger

        if (
            vault.plugin() != address(hook) || address(hook.vault()) != address(vault)
                || hook.moduleRegistry() != cfg.moduleRegistry || vault.poolManager() != cfg.poolManager
                || vault.registryAdmin() != cfg.deployer || vault.pendingRegistryAdmin() != cfg.ledger
                || hook.hookitPluginApi() != 3
        ) revert PostDeployCheckFailed();
    }
}
