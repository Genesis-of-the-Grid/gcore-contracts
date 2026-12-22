// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/**
 * @title IGCOREToken
 * @author Elementi Studios Labs GmbH
 * @notice What PresaleContract needs from the GCORE token.
 * @dev Implemented by GCOREToken. totalSupply() comes from IERC20.
 */
interface IGCOREToken is IERC20 {
    /// @notice Mints `amount` GCORE to `to` (MINTER_ROLE only).
    /// @dev Must revert above the maximum supply.
    function mint(address to, uint256 amount) external;
}
