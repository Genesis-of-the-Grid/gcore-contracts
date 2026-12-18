// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/**
 * @title IOpsWalletRelease
 * @author Elementi Studios Labs GmbH
 * @notice What PresaleContract needs from OpsWalletRelease.
 */
interface IOpsWalletRelease {
    /// @notice Unlocks the one-time operational release after softcap.
    function enableRelease() external;
}
