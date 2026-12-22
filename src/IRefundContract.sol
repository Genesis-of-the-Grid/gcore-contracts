// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/**
 * @title IRefundContract
 * @author Elementi Studios Labs GmbH
 * @notice What PresaleContract needs from RefundContract.
 * @dev Implemented by RefundContract.
 */
interface IRefundContract {
    /// @notice Opens the refund window and takes over the raised BNB.
    /// @dev Called once by PresaleContract on the failure path of finalize().
    function enableRefund() external payable;
    /// @notice Reports the USDT that was transferred for refunds.
    /// @dev Called by PresaleContract right after the USDT transfer.
    function depositUSDT(uint256 amount) external;
}
