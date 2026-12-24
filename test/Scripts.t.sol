// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {DeployDonink} from "../script/DeployDonink.s.sol";
import {WorkshopManifest} from "../script/WorkshopManifest.s.sol";
import {DoninkCharityVault} from "../src/DoninkCharityVault.sol";
import {DoninkCharityHook} from "../src/DoninkCharityHook.sol";
import {MockHookRegistry, MockModuleRegistry, MockPoolManager} from "./mocks/Mocks.sol";

contract ScriptsTest is Test {
    DeployDonink internal deployer;
    WorkshopManifest internal manifest;
    address internal moduleRegistry;
    address internal poolManager;
    address internal ledger = makeAddr("ledger");

    function setUp() public {
        deployer = new DeployDonink();
        manifest = new WorkshopManifest();
        moduleRegistry = address(new MockModuleRegistry(address(new MockHookRegistry())));
        poolManager = address(new MockPoolManager());
    }

    function _config() internal view returns (DeployDonink.Config memory) {
        return DeployDonink.Config({
            moduleRegistry: moduleRegistry, poolManager: poolManager, deployer: address(deployer), ledger: ledger
        });
    }

    function test_deploy_vaultThenHook_bindsAndStartsTheHandover() public {
        uint64 nonce = vm.getNonce(address(deployer));
        (DoninkCharityVault vault, DoninkCharityHook hook) = deployer.deploy(_config());
        assertEq(address(vault), vm.computeCreateAddress(address(deployer), nonce), "vault deployed first");
        assertEq(address(hook), vm.computeCreateAddress(address(deployer), nonce + 1), "plugin deployed second");
        assertEq(vault.plugin(), address(hook), "plugin bound");
        assertEq(address(hook.vault()), address(vault));
        assertEq(hook.moduleRegistry(), moduleRegistry);
        assertEq(vault.poolManager(), poolManager);
        assertEq(vault.registryAdmin(), address(deployer), "the deployer stays admin until the Ledger accepts");
        assertEq(vault.pendingRegistryAdmin(), ledger);

        vm.prank(ledger);
        vault.acceptRegistryAdmin();
        assertEq(vault.registryAdmin(), ledger);
        assertEq(vault.pendingRegistryAdmin(), address(0));
        vm.prank(address(deployer));
        vm.expectRevert(DoninkCharityVault.NotRegistryAdmin.selector);
        vault.registerCharity(keccak256("x"), ledger, false, 0);
    }

    function test_deploy_rejectsAnIncompleteConfig() public {
        DeployDonink.Config memory cfg = _config();
        cfg.ledger = address(0);
        vm.expectRevert(DeployDonink.BadConfig.selector);
        deployer.deploy(cfg);
        cfg = _config();
        cfg.moduleRegistry = address(0);
        vm.expectRevert(DeployDonink.BadConfig.selector);
        deployer.deploy(cfg);
    }

    function test_deploy_requiresCodeForExternalDependencies() public {
        DeployDonink.Config memory cfg = _config();
        cfg.poolManager = ledger;
        vm.expectRevert(DeployDonink.BadConfig.selector);
        deployer.deploy(cfg);

        cfg = _config();
        cfg.moduleRegistry = address(new MockModuleRegistry(ledger));
        vm.expectRevert(DeployDonink.BadConfig.selector);
        deployer.deploy(cfg);
    }

    function test_inkConfig_usesTheBriefsAddresses() public view {
        DeployDonink.Config memory cfg = deployer.inkConfig(address(this));
        assertEq(cfg.moduleRegistry, 0x91f1622D49a09Ce2904E8f98650393eB3dAA2470);
        assertEq(cfg.poolManager, 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32);
        assertEq(cfg.ledger, 0x506AEC168001d147af25844cCa71d53ca8235C52);
        assertEq(cfg.deployer, address(this));
        assertEq(deployer.INK_CHAIN_ID(), 57073);
    }

    function test_manifest_carriesCodehashAndGasLimits() public {
        (DoninkCharityVault vault, DoninkCharityHook hook) = deployer.deploy(_config());
        string memory json = manifest.build(hook);

        assertEq(vm.parseJsonAddress(json, ".plugin"), address(hook));
        assertEq(vm.parseJsonBytes32(json, ".codehash"), address(hook).codehash);
        assertEq(vm.parseJsonAddress(json, ".vault"), address(vault));
        assertEq(vm.parseJsonBytes32(json, ".vaultCodehash"), address(vault).codehash);
        assertEq(vm.parseJsonAddress(json, ".moduleRegistry"), moduleRegistry);
        assertEq(vm.parseJsonAddress(json, ".predecessor"), address(0));
        assertEq(vm.parseJsonUint(json, ".chainId"), block.chainid);
        assertEq(vm.parseJsonUint(json, ".pluginApi"), 3);
        assertEq(vm.parseJsonUint(json, ".caps"), 65537);
        assertEq(vm.parseJsonUint(json, ".hookApiMask"), 2);
        assertEq(vm.parseJsonUint(json, ".maxSurchargeBps"), 0);
        assertEq(vm.parseJsonUint(json, ".maxPotBps"), 10_000);
        assertEq(vm.parseJsonUint(json, ".limits.launchGas"), hook.LAUNCH_GAS());
        uint256[] memory gas = vm.parseJsonUintArray(json, ".limits.gas");
        assertEq(gas.length, 10);
        for (uint256 p = 0; p < 10; ++p) {
            assertEq(gas[p], p == 7 ? hook.AFTER_SWAP_GAS() : 0);
        }
        uint256[] memory maxIntents = vm.parseJsonUintArray(json, ".limits.maxIntents");
        assertEq(maxIntents.length, 4);
        assertEq(maxIntents[2], 1);
        assertEq(maxIntents[0] + maxIntents[1] + maxIntents[3], 0);
        assertEq(vm.parseJsonBytes32(json, ".limitsWord"), bytes32(hook.limitsWord()));
        assertEq(vm.parseJsonUint(json, ".compat.groups"), 0);
    }

    function test_manifest_refusesAnAddressWithoutCode() public {
        vm.expectRevert(WorkshopManifest.HookHasNoCode.selector);
        manifest.build(DoninkCharityHook(makeAddr("nothing here")));
    }

    function test_manifest_requiresTheBoundPlugin() public {
        (DoninkCharityVault vault,) = deployer.deploy(_config());
        DoninkCharityHook other = new DoninkCharityHook(moduleRegistry, address(vault));
        vm.expectRevert(WorkshopManifest.HookNotBound.selector);
        manifest.build(other);
    }

    function test_manifest_usesConfiguredPotLimitInBasisPoints() public {
        (, DoninkCharityHook hook) = deployer.deploy(_config());
        assertEq(vm.parseJsonUint(manifest.build(hook, 3500), ".maxPotBps"), 3500);
        vm.expectRevert(WorkshopManifest.InvalidMaxPotBps.selector);
        manifest.build(hook, 10_001);
    }
}
