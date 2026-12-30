// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/**
 * @title IRefundContract
 * @author Elementi Studios Labs GmbH
 * @notice What PresaleContract needs from RefundContract.
 * @dev Implemented by RefundContract.
 */
interface IRefundContract {
    /// @notice Opens the refund window.
    /// @dev Called once by PresaleContract on the failure path of finalize(),
    ///      right after it transferred the raised USDT.
    function enableRefund() external;
}
