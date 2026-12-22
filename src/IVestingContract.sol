// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/**
 * @title IVestingContract
 * @author Elementi Studios Labs GmbH
 * @notice What PresaleContract needs from VestingContract.
 * @dev Implemented by VestingContract.
 */
interface IVestingContract {
    /// @notice Records a purchase for `investor`.
    /// @dev Called by PresaleContract on every purchase.
    function addAllocation(address investor, uint256 gcoreAmount) external;
    /// @notice Fixes the vesting tier from the total raised (18 decimals).
    /// @dev Called once by PresaleContract at finalize.
    function setFundingLevel(uint256 totalRaisedUSD) external;
    /// @notice Marks the presale as failed (softcap missed).
    /// @dev Called once by PresaleContract on the failure path of finalize().
    function markPresaleFailed() external;
    /// @notice Sets the TGE timestamp, once.
    /// @dev Called by PresaleContract on the success path of finalize().
    function setTGE(uint256 _tgeTimestamp) external;
    /// @notice GCORE imported from the Early Bird contract so far.
    /// @dev Minted to VestingContract at a successful finalize.
    function totalSeedImported() external view returns (uint256);
    /// @notice True once every Early Bird allocation is imported.
    /// @dev Required by PresaleContract before a successful finalize.
    function seedImportComplete() external view returns (bool);
}
