// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/**
 * @title ILiquidityLock
 * @author Elementi Studios Labs GmbH
 * @notice What PresaleContract needs from LiquidityLock.
 */
interface ILiquidityLock {
    /// @notice Fixes the DEX pool amounts and burns the GCORE that is not needed.
    function configureLiquidity(uint256 gcoreAmount, uint256 usdtAmount) external;
}
