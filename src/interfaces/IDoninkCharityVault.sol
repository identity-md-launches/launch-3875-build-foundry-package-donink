// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice What DoninkCharityHook reads from DoninkCharityVault at launch (never during a swap).
interface IDoninkCharityVault {
    /// @notice The plugin bound to the vault (zero until `bindPlugin`).
    function plugin() external view returns (address);

    /// @notice The fee route of a campaign.
    /// @return kind 0 unknown, 1 direct verified-charity campaign, 2 X-escrow campaign.
    /// @return subject The charity id (direct) or the X profile key (X).
    /// @return target The verified charity wallet (direct) or the campaign's CREATE2 receiver (X).
    /// @return active Direct: the charity is still verified. X: always true for an open escrow.
    function campaignRoute(uint256 campaignId)
        external
        view
        returns (uint8 kind, bytes32 subject, address target, bool active);
}
