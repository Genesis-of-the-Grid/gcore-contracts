// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/utils/math/SafeCast.sol";
import "./IRefundContract.sol";

/// @author Elementi Studios Labs GmbH
/// @notice Purchase records read from PresaleContract.
/// @dev Implemented by PresaleContract; the struct mirrors PresaleContract.InvestorData.
interface IPresaleData {
    struct InvestorData {
        uint256 gcoreAllocated;
        uint256 usdtPaid;
        bool    whitelisted;
    }
    /// @notice Purchase record of `investor`.
    /// @dev Used by claimRefund() to determine the refund amount.
    function getInvestorData(address investor) external view returns (InvestorData memory);
}

/**
 * @title RefundContract
 * @author Elementi Studios Labs GmbH
 * @notice Investor-initiated refund on Softcap failure.
 *
 *  Triggered by: Softcap not reached by 31.10.2027.
 *  Claim window: 180 days from enableRefund(), i.e. from finalize() on the
 *  failure path (finalize on 01.11.2027 → window until 29.04.2028).
 *  Pull-pattern: investor initiates claimRefund() — no automatic refund.
 *  Gas fees: paid by investor.
 *  Refund in USDT, the only payment currency of the presale.
 *
 *  INVARIANT: enableRefund() is only reachable via PresaleContract.finalize() on
 *             the failure path, and only once — the success path never funds this
 *             contract.
 *
 * @dev Pull pattern: each investor claims their own refund. The contract accepts no BNB.
 */
contract RefundContract is IRefundContract, AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Role that may resolve unclaimed funds after the claim window.
    bytes32 public constant ADMIN_ROLE   = keccak256("ADMIN_ROLE");
    /// @notice Role of the PresaleContract (enableRefund).
    bytes32 public constant PRESALE_ROLE = keccak256("PRESALE_ROLE");

    /// @notice USDT token refunded by this contract.
    IERC20          public immutable usdt;
    /// @notice PresaleContract, source of the purchase records.
    IPresaleData    public immutable presale;

    /// @notice Length of the refund window after enableRefund().
    uint256 public constant CLAIM_WINDOW = 180 days;
    /// @notice Start of the refund window; 0 until enabled.
    uint48  public refundStartTime;
    /// @notice True once the PresaleContract has opened the refunds.
    bool    public refundEnabled;

    /// @notice True once `investor` has claimed their refund.
    mapping(address investor => bool claimed) public refundClaimed;

    // ─── Custom errors ──────────────────────────────────────────────────────
    error ZeroAddress();
    error AlreadyEnabled();
    error RefundNotActive();
    error ClaimWindowExpired();
    error AlreadyClaimed();
    error NoInvestment();
    error WindowStillOpen();

    event RefundEnabled(uint256 indexed totalUSDT);
    event RefundClaimed(address indexed investor, uint256 usdtAmount);
    event UnclaimedFundsResolved(address indexed recipient, uint256 usdt);

    /// @notice Sets the USDT token and the PresaleContract, and gives `admin` the admin roles.
    /// @param _usdt    USDT token
    /// @param _presale PresaleContract, source of the purchase records
    /// @param admin    Initial holder of DEFAULT_ADMIN_ROLE and ADMIN_ROLE
    constructor(address _usdt, address _presale, address admin) {
        if (_usdt    == address(0)) revert ZeroAddress();
        if (_presale == address(0)) revert ZeroAddress();
        if (admin    == address(0)) revert ZeroAddress();

        usdt    = IERC20(_usdt);
        presale = IPresaleData(_presale);

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ADMIN_ROLE, admin);
    }

    // ─── Called by PresaleContract on finalize (fail) ───────────────────────
    /// @inheritdoc IRefundContract
    /// @notice Opens the refund window.
    /// @dev PRESALE_ROLE only, one-time. The window starts now. The USDT arrives
    ///      beforehand; the event reports the balance.
    function enableRefund() external override onlyRole(PRESALE_ROLE) {
        if (refundEnabled) revert AlreadyEnabled();
        refundEnabled   = true;
        refundStartTime = SafeCast.toUint48(block.timestamp);
        emit RefundEnabled(usdt.balanceOf(address(this)));
    }

    // ─── Investor: claim refund ─────────────────────────────────────────────
    /// @notice Refunds the caller's USDT payments in full.
    /// @dev Pull pattern, one claim per wallet within the claim window. The claim is
    ///      recorded before the transfer (CEI); the amount is capped to the balance.
    function claimRefund() external nonReentrant {
        if (!refundEnabled)                                         revert RefundNotActive();
        if (block.timestamp > refundStartTime + CLAIM_WINDOW)       revert ClaimWindowExpired();
        if (refundClaimed[msg.sender])                              revert AlreadyClaimed();

        uint256 usdtRefund = presale.getInvestorData(msg.sender).usdtPaid;
        if (usdtRefund == 0)                                        revert NoInvestment();

        refundClaimed[msg.sender] = true;

        // Cap to available balance (safety)
        uint256 usdtBal = usdt.balanceOf(address(this));
        /// @dev Never pay out more USDT than the contract holds.
        if (usdtRefund > usdtBal) {
            usdtRefund = usdtBal;
        }

        emit RefundClaimed(msg.sender, usdtRefund);

        /// @dev Transfers only a non-zero amount.
        if (usdtRefund > 0) {
            usdt.safeTransfer(msg.sender, usdtRefund);
        }
    }

    // ─── Admin: resolve unclaimed funds after 180-day window ────────────────
    // Disposition per legal guidance.
    /// @notice Sends all remaining USDT to `recipient` after the claim window.
    /// @dev ADMIN_ROLE only, only after the 180-day window has closed.
    function resolveUnclaimed(address recipient) external onlyRole(ADMIN_ROLE) {
        if (!refundEnabled)                                          revert RefundNotActive();
        if (block.timestamp <= refundStartTime + CLAIM_WINDOW)       revert WindowStillOpen();
        if (recipient == address(0))                                 revert ZeroAddress();

        uint256 usdtBal = usdt.balanceOf(address(this));

        emit UnclaimedFundsResolved(recipient, usdtBal);

        /// @dev Transfers only a non-zero amount.
        if (usdtBal > 0) {
            usdt.safeTransfer(recipient, usdtBal);
        }
    }

    /// @notice End of the refund window; 0 while refunds are not enabled.
    /// @dev refundStartTime + CLAIM_WINDOW.
    function claimWindowExpiry() external view returns (uint256) {
        if (!refundEnabled) return 0;
        return refundStartTime + CLAIM_WINDOW;
    }
}
