// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/**
 * @title IRefundContract
 * @author Elementi Studios Labs GmbH
 * @notice What PresaleContract needs from RefundContract.
 */
interface IRefundContract {
    /// @notice Opens the refund window and takes over the raised BNB.
    function enableRefund() external payable;
    /// @notice Reports the USDT that was transferred for refunds.
    function depositUSDT(uint256 amount) external;
}
