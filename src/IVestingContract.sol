// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/**
 * @title IVestingContract
 * @author Elementi Studios Labs GmbH
 * @notice What PresaleContract needs from VestingContract.
 */
interface IVestingContract {
    /// @notice Records a purchase for `investor`.
    function addAllocation(address investor, uint256 gcoreAmount) external;
    /// @notice Fixes the vesting tier from the total raised (18 decimals).
    function setFundingLevel(uint256 totalRaisedUSD) external;
    /// @notice Marks the presale as failed (softcap missed).
    function markPresaleFailed() external;
    /// @notice Sets the TGE timestamp, once.
    function setTGE(uint256 _tgeTimestamp) external;
    /// @notice GCORE imported from the Early Bird contract so far.
    function totalSeedImported() external view returns (uint256);
    /// @notice True once every Early Bird allocation is imported.
    function seedImportComplete() external view returns (bool);
}
