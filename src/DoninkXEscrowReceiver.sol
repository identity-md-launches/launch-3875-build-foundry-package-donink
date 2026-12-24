// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {DoninkTransfer} from "./libraries/DoninkTransfer.sol";

/// @notice The four PoolManager functions a receiver needs to turn ERC-6909 claims into the underlying currency.
/// @dev `currency` is Uniswap v4's `Currency` (an address, zero for native ETH), so the selectors are the
///      PoolManager's own.
interface IPoolManagerClaims {
    function balanceOf(address owner, uint256 id) external view returns (uint256);
    function unlock(bytes calldata data) external returns (bytes memory);
    function burn(address from, uint256 id, uint256 amount) external;
    function take(address currency, address to, uint256 amount) external;
}

/// @title DoninkXEscrowReceiver
/// @notice The deposit address of one DoninkCharityVault campaign, created by the vault with CREATE2. It is the PAY
///         target of a Hookit pool: Master hook C settles a PAY intent as ERC-6909 claims on the PoolManager, so
///         this contract can redeem its claims (unlock, burn, take) and it also accepts plain ETH and ERC-20.
/// @dev It has no owner and no way out except `flush`, which only the vault can call and which sends everything to
///      the vault. The vault's `forward` is permissionless and credits the campaign with exactly what arrived.
contract DoninkXEscrowReceiver {
    /// @notice The vault that created this receiver and the only destination of its funds.
    address public immutable vault;
    /// @notice The Uniswap v4 PoolManager whose ERC-6909 claims this receiver redeems.
    IPoolManagerClaims public immutable poolManager;
    /// @notice The vault campaign this receiver belongs to.
    uint256 public immutable campaignId;

    error NotVault();
    error NotPoolManager();
    error UnexpectedUnlockResult();

    constructor(address poolManager_, uint256 campaignId_) {
        vault = msg.sender;
        poolManager = IPoolManagerClaims(poolManager_);
        campaignId = campaignId_;
    }

    /// @notice Plain ETH is accepted from anyone (a PoolManager `take`, a donor, a mis-sent payment).
    receive() external payable {}

    /// @notice Vault only: optionally redeems this receiver's PoolManager claims of `currency`, then sends its whole
    ///         balance of `currency` to the vault.
    /// @param currency The currency (zero for native ETH).
    /// @param redeemClaims Whether to redeem ERC-6909 claims first. False moves only what is already here, which
    ///        never depends on the PoolManager.
    /// @return redeemed The claims redeemed.
    function flush(address currency, bool redeemClaims) external returns (uint256 redeemed) {
        if (msg.sender != vault) revert NotVault();
        if (redeemClaims) {
            redeemed = poolManager.balanceOf(address(this), uint256(uint160(currency)));
            if (redeemed != 0) {
                if (poolManager.unlock(abi.encode(currency, redeemed)).length != 0) revert UnexpectedUnlockResult();
            }
        }
        if (currency == address(0)) {
            uint256 native = address(this).balance;
            if (native != 0) DoninkTransfer.sendNative(msg.sender, native);
        } else {
            uint256 tokens = DoninkTransfer.balanceOf(currency, address(this));
            if (tokens != 0) DoninkTransfer.safeTransfer(currency, msg.sender, tokens);
        }
    }

    /// @notice PoolManager only, inside the unlock `flush` opened: burns the claims and takes the currency here.
    /// @dev The PoolManager calls back whoever called `unlock`, and only `flush` does, so nobody else can reach
    ///      this with this receiver as the caller; the currency can only land on this receiver.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (address currency, uint256 amount) = abi.decode(data, (address, uint256));
        poolManager.burn(address(this), uint256(uint160(currency)), amount);
        poolManager.take(currency, address(this), amount);
        return "";
    }
}
