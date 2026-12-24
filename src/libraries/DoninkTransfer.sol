// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title DoninkTransfer
/// @notice Native and ERC-20 transfers that tolerate tokens returning nothing and refuse tokens returning false.
/// @dev Every function is internal, so nothing is linked or delegate-called.
library DoninkTransfer {
    error NativeTransferFailed();
    error TokenCallFailed();
    error TokenHasNoCode();

    /// @dev Sends `amount` wei; reverts when the recipient refuses it.
    function sendNative(address to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
    }

    function safeTransfer(address token, address to, uint256 amount) internal {
        _call(token, abi.encodeWithSelector(0xa9059cbb, to, amount)); // transfer(address,uint256)
    }

    function safeTransferFrom(address token, address from, address to, uint256 amount) internal {
        _call(token, abi.encodeWithSelector(0x23b872dd, from, to, amount)); // transferFrom(address,address,uint256)
    }

    function balanceOf(address token, address account) internal view returns (uint256 balance) {
        if (token.code.length == 0) revert TokenHasNoCode();
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(0x70a08231, account));
        if (!ok || ret.length < 32) revert TokenCallFailed();
        balance = abi.decode(ret, (uint256));
    }

    /// @dev A token with no code would make a low-level call succeed silently: refuse it. A call that returns data
    ///      must return exactly `true`.
    function _call(address token, bytes memory data) private {
        if (token.code.length == 0) revert TokenHasNoCode();
        (bool ok, bytes memory ret) = token.call(data);
        if (!ok) revert TokenCallFailed();
        if (ret.length != 0) {
            if (ret.length < 32 || !abi.decode(ret, (bool))) revert TokenCallFailed();
        }
    }
}
