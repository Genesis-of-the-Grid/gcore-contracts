// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/**
 * @title IOpsWalletRelease
 * @author Elementi Studios Labs GmbH
 * @notice What PresaleContract needs from OpsWalletRelease.
 * @dev Implemented by OpsWalletRelease.
 */
interface IOpsWalletRelease {
    /// @notice Unlocks the one-time operational release after softcap.
    /// @dev Only callable by the linked PresaleContract.
    function enableRelease() external;
}
