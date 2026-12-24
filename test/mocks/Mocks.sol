// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHookPlugin} from "../../src/interfaces/IHookPlugin.sol";

/// @notice Local stand-in for Hookit's HookRegistry.
contract MockHookRegistry {
    mapping(address => bool) public isRegisteredHook;

    function setRegistered(address hook, bool registered) external {
        isRegisteredHook[hook] = registered;
    }

    function apiVersionMask() external pure returns (uint64) {
        return 2;
    }
}

/// @notice Local stand-in for Hookit's ModuleRegistry.
contract MockModuleRegistry {
    address public hookRegistry;

    constructor(address hookRegistry_) {
        hookRegistry = hookRegistry_;
    }

    /// @dev As `ModuleRegistry.migrateSuccessor` does.
    function callMigrate(address plugin, bytes calldata data) external {
        (bool ok, bytes memory ret) = plugin.call(abi.encodeWithSignature("migrate(bytes)", data));
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }
}

interface IMockToken {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

interface IMockUnlockCallback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

/// @notice Local stand-in for the parts of the Uniswap v4 PoolManager the package touches: ERC-6909 claims and the
///         unlock / burn / take flow, with the "every delta settled before the lock closes" rule.
contract MockPoolManager {
    mapping(address owner => mapping(uint256 id => uint256)) public balanceOf;
    bool public unlocked;
    int256 private _delta;

    error AlreadyUnlocked();
    error ManagerLocked();
    error CurrencyNotSettled();
    error NotOwnerOfClaims();
    error BadFunding();

    /// @dev Test helper: mints claims backed by real funds.
    function mintClaims(address to, address currency, uint256 amount) external payable {
        if (currency == address(0)) {
            if (msg.value != amount) revert BadFunding();
        } else {
            if (msg.value != 0) revert BadFunding();
            if (!IMockToken(currency).transferFrom(msg.sender, address(this), amount)) revert BadFunding();
        }
        balanceOf[to][uint256(uint160(currency))] += amount;
    }

    function transfer(address to, uint256 id, uint256 amount) external returns (bool) {
        balanceOf[msg.sender][id] -= amount;
        balanceOf[to][id] += amount;
        return true;
    }

    function unlock(bytes calldata data) external returns (bytes memory result) {
        if (unlocked) revert AlreadyUnlocked();
        unlocked = true;
        result = IMockUnlockCallback(msg.sender).unlockCallback(data);
        if (_delta != 0) revert CurrencyNotSettled();
        unlocked = false;
    }

    function burn(address from, uint256 id, uint256 amount) external {
        if (!unlocked) revert ManagerLocked();
        if (from != msg.sender) revert NotOwnerOfClaims();
        balanceOf[from][id] -= amount;
        _delta += int256(amount);
    }

    function take(address currency, address to, uint256 amount) external {
        if (!unlocked) revert ManagerLocked();
        _delta -= int256(amount);
        if (currency == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "native take failed");
        } else {
            require(IMockToken(currency).transfer(to, amount), "token take failed");
        }
    }
}

/// @notice The SDK harness: calls a plugin the way Master hook C does. Exactly the declared gas, output buffer 0,
///         returndata size-checked before it is decoded, strict layouts, intent kinds limited to PAY, PAY targets
///         never the hook or the PoolManager, rebate + sum(intents) <= available, and PAY settled as an ERC-6909
///         `transfer` of the quote currency's claims.
contract MockHookC {
    MockPoolManager public immutable pm;
    uint256 public lastGasUsed;
    uint256 public lastReturnSize;

    error HarnessNeedsMoreGas();
    error PluginReturnTooLarge(uint256 size);
    error PluginMalformedReturn(uint256 code);
    error PluginOverAllotment(uint256 total, uint256 available);

    constructor(MockPoolManager pm_) {
        pm = pm_;
    }

    /// @dev CALL with exactly `g` gas. A failed call bubbles the plugin's revert data so tests can name the error.
    function _exact(address plugin, bytes memory cd, uint256 g, uint256 maxSize) internal returns (bytes memory ret) {
        if (gasleft() < g + g / 63 + 20_000) revert HarnessNeedsMoreGas();
        bool ok;
        uint256 size;
        uint256 before = gasleft();
        assembly {
            ok := call(g, plugin, 0, add(cd, 0x20), mload(cd), 0, 0)
            size := returndatasize()
        }
        lastGasUsed = before - gasleft();
        lastReturnSize = size;
        if (!ok) {
            assembly {
                let p := mload(0x40)
                returndatacopy(p, 0, returndatasize())
                revert(p, returndatasize())
            }
        }
        if (size > maxSize) revert PluginReturnTooLarge(size);
        ret = new bytes(size);
        assembly {
            returndatacopy(add(ret, 0x20), 0, size)
        }
    }

    function _word(bytes memory b, uint256 i) internal pure returns (uint256 w) {
        assembly {
            w := mload(add(add(b, 0x20), mul(i, 0x20)))
        }
    }

    /// @notice Point 0: `onLaunch` with the declared launch gas; strict `address[]` (offset 0x20, at most 3).
    function launch(address plugin, IHookPlugin.LaunchCtx memory ctx, bytes memory initData, uint256 gas_)
        external
        returns (address[] memory custody)
    {
        bytes memory ret = _exact(plugin, abi.encodeCall(IHookPlugin.onLaunch, (ctx, initData)), gas_, 160);
        if (ret.length < 64) revert PluginMalformedReturn(1);
        uint256 len = _word(ret, 1);
        if (_word(ret, 0) != 0x20 || len > 3 || ret.length != 64 + 32 * len) revert PluginMalformedReturn(2);
        custody = abi.decode(ret, (address[]));
    }

    /// @notice Point 8: `afterSwapPlugin` with the declared gas; 96 + 96*n bytes, n <= maxIntents.
    function afterSwap(
        address plugin,
        IHookPlugin.AfterSwapCtx memory ctx,
        uint256 gas_,
        uint256 maxIntents,
        bool settle
    ) external returns (uint256 rebate, IHookPlugin.Intent[] memory intents) {
        bytes memory ret = _exact(
            plugin, abi.encodeCall(IHookPlugin.afterSwapPlugin, (ctx)), gas_, 96 + 96 * maxIntents
        );
        if (ret.length < 96) revert PluginMalformedReturn(1);
        uint256 len = _word(ret, 2);
        if (_word(ret, 1) != 0x40 || len > maxIntents || ret.length != 96 + 96 * len) revert PluginMalformedReturn(2);
        (rebate, intents) = abi.decode(ret, (uint256, IHookPlugin.Intent[]));
        if (rebate != 0) revert PluginMalformedReturn(3); // no rebate capability declared
        uint256 total = rebate;
        for (uint256 i = 0; i < intents.length; ++i) {
            IHookPlugin.Intent memory it = intents[i];
            if (it.kind != 1) revert PluginMalformedReturn(4); // only CAP_PAY is declared
            if (it.to == address(0) || it.to == address(this) || it.to == address(pm)) revert PluginMalformedReturn(5);
            uint256 amount = it.amount >> 128 != 0 ? type(uint128).max : it.amount;
            total += amount;
        }
        if (total > ctx.available) revert PluginOverAllotment(total, ctx.available);
        if (settle) {
            uint256 id = uint256(uint160(Currency.unwrap(ctx.quote)));
            for (uint256 i = 0; i < intents.length; ++i) {
                if (intents[i].amount != 0) require(pm.transfer(intents[i].to, id, intents[i].amount), "pay");
            }
        }
    }

    /// @notice Any other point: raw calldata with exactly `gas_`; returns success and the returndata.
    function callRaw(address plugin, bytes memory cd, uint256 gas_) external returns (bool ok, bytes memory ret) {
        if (gasleft() < gas_ + gas_ / 63 + 20_000) revert HarnessNeedsMoreGas();
        (ok, ret) = plugin.call{gas: gas_}(cd);
        lastReturnSize = ret.length;
    }
}

/// @notice ERC-20 with a configurable shape: standard, fee-on-transfer, no return value, or returning false.
contract DoninkTestToken {
    string public name = "Donink Test Token";
    string public symbol = "DTT";
    uint8 public immutable decimals;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    /// @dev 0 standard, 1 fee-on-transfer (1%), 2 no return value, 3 returns false without moving anything.
    uint8 public immutable flavour;

    constructor(uint8 decimals_, uint8 flavour_) {
        decimals = decimals_;
        flavour = flavour_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        return _finish(_move(msg.sender, to, amount));
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (flavour != 3) allowance[from][msg.sender] -= amount;
        return _finish(_move(from, to, amount));
    }

    function _move(address from, address to, uint256 amount) internal virtual returns (bool) {
        if (flavour == 3) return false;
        balanceOf[from] -= amount;
        uint256 fee = flavour == 1 ? amount / 100 : 0;
        balanceOf[to] += amount - fee;
        totalSupply -= fee;
        return true;
    }

    function _finish(bool ok) internal view returns (bool) {
        if (flavour == 2) {
            assembly {
                return(0, 0)
            }
        }
        return ok;
    }
}

interface IVaultPayouts {
    function withdraw(uint256 campaignId, address currency) external returns (uint256);
    function disburse(uint256 campaignId, address currency) external returns (uint256);
    function forward(uint256 campaignId, address currency, bool redeemClaims) external returns (uint256);
}

/// @notice A wallet that tries to re-enter the vault when it is paid native ETH.
contract ReentrantWallet {
    address public vault;
    uint256 public campaignId;
    uint8 public mode; // 0 accept, 1 re-enter withdraw, 2 re-enter disburse, 3 re-enter forward, 4 refuse
    bool public reentryBlocked;

    function arm(address vault_, uint256 campaignId_, uint8 mode_) external {
        vault = vault_;
        campaignId = campaignId_;
        mode = mode_;
    }

    receive() external payable {
        if (mode == 4) revert("refused");
        if (mode == 0) return;
        bytes memory cd = mode == 1
            ? abi.encodeCall(IVaultPayouts.withdraw, (campaignId, address(0)))
            : mode == 2
                ? abi.encodeCall(IVaultPayouts.disburse, (campaignId, address(0)))
                : abi.encodeCall(IVaultPayouts.forward, (campaignId, address(0), false));
        (bool ok, bytes memory ret) = vault.call(cd);
        // the vault's guard must refuse: selector of Reentrancy()
        reentryBlocked = !ok && ret.length == 4 && bytes4(ret) == bytes4(keccak256("Reentrancy()"));
    }
}

/// @notice A contract wallet that simply accepts ETH (a charity wallet with code).
contract CharityWallet {
    receive() external payable {}
}
