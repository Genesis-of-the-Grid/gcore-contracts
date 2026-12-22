// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/utils/Address.sol";
import "@openzeppelin/contracts/utils/math/SafeCast.sol";
import "./IRefundContract.sol";

/// @author Elementi Studios Labs GmbH
/// @notice Purchase records read from PresaleContract.
/// @dev Implemented by PresaleContract; the struct mirrors PresaleContract.InvestorData.
interface IPresaleData {
    struct InvestorData {
        uint256 gcoreAllocated;
        uint256 bnbPaid;
        uint256 usdtPaid;
        uint256 totalUSDPaid;
        bool    whitelisted;
    }
    /// @notice Purchase record of `investor`.
    /// @dev Used by claimRefund() to determine the refund amounts.
    function getInvestorData(address investor) external view returns (InvestorData memory);
    /// @notice Address at position `index` of the investor list.
    /// @dev Part of the PresaleContract view surface.
    function investorList(uint256 index) external view returns (address);
    /// @notice Number of whitelisted or buying wallets.
    /// @dev Part of the PresaleContract view surface.
    function investorCount() external view returns (uint256);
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
 *  Refund in original payment currency (BNB + USDT proportional).
 *
 *  INVARIANT: enableRefund() is only reachable via PresaleContract.finalize() on
 *             the failure path, and only once — the success path never funds this
 *             contract.
 *
 * @dev Pull pattern: each investor claims their own refund, so a reverting
 *      receiver only affects itself. receive() accepts BNB sent directly.
 */
contract RefundContract is IRefundContract, AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Role that may resolve unclaimed funds after the claim window.
    bytes32 public constant ADMIN_ROLE   = keccak256("ADMIN_ROLE");
    /// @notice Role of the PresaleContract (enableRefund, depositUSDT).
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

    event RefundEnabled(uint256 indexed totalBNB, uint256 totalUSDT);
    event USDTDeposited(uint256 amount);
    event RefundClaimed(address indexed investor, uint256 bnbAmount, uint256 usdtAmount);
    event UnclaimedFundsResolved(address indexed recipient, uint256 bnb, uint256 usdt);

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
    /// @notice Opens the refund window and takes over the raised BNB.
    /// @dev PRESALE_ROLE only, one-time. The window starts now.
    function enableRefund() external payable override onlyRole(PRESALE_ROLE) {
        if (refundEnabled) revert AlreadyEnabled();
        refundEnabled   = true;
        refundStartTime = SafeCast.toUint48(block.timestamp);
        emit RefundEnabled(address(this).balance, usdt.balanceOf(address(this)));
    }

    /// @inheritdoc IRefundContract
    /// @notice Reports the USDT that was transferred for refunds.
    /// @dev PRESALE_ROLE only. Only emits an event; the USDT is transferred beforehand.
    function depositUSDT(uint256 amount) external override onlyRole(PRESALE_ROLE) {
        emit USDTDeposited(amount);
    }

    // ─── Investor: claim refund ─────────────────────────────────────────────
    /// @notice Refunds the caller's BNB and USDT payments in full.
    /// @dev Pull pattern, one claim per wallet within the claim window. The claim is
    ///      recorded before the transfers (CEI); amounts are capped to the balance.
    function claimRefund() external nonReentrant {
        if (!refundEnabled)                                         revert RefundNotActive();
        if (block.timestamp > refundStartTime + CLAIM_WINDOW)       revert ClaimWindowExpired();
        if (refundClaimed[msg.sender])                              revert AlreadyClaimed();

        IPresaleData.InvestorData memory data = presale.getInvestorData(msg.sender);
        if (data.bnbPaid == 0 && data.usdtPaid == 0)               revert NoInvestment();

        refundClaimed[msg.sender] = true;

        uint256 bnbRefund  = data.bnbPaid;
        uint256 usdtRefund = data.usdtPaid;

        // Cap to available balance (safety)
        /// @dev Never pay out more BNB than the contract holds.
        if (bnbRefund > address(this).balance) {
            bnbRefund = address(this).balance;
        }
        uint256 usdtBal = usdt.balanceOf(address(this));
        /// @dev Never pay out more USDT than the contract holds.
        if (usdtRefund > usdtBal) {
            usdtRefund = usdtBal;
        }

        emit RefundClaimed(msg.sender, bnbRefund, usdtRefund);

        /// @dev Transfers only non-zero amounts.
        if (bnbRefund > 0) {
            Address.sendValue(payable(msg.sender), bnbRefund);
        }
        /// @dev Transfers only non-zero amounts.
        if (usdtRefund > 0) {
            usdt.safeTransfer(msg.sender, usdtRefund);
        }
    }

    // ─── Admin: resolve unclaimed funds after 180-day window ────────────────
    // Disposition per legal guidance.
    /// @notice Sends all remaining BNB and USDT to `recipient` after the claim window.
    /// @dev ADMIN_ROLE only, only after the 180-day window has closed.
    function resolveUnclaimed(address recipient) external onlyRole(ADMIN_ROLE) {
        if (!refundEnabled)                                          revert RefundNotActive();
        if (block.timestamp <= refundStartTime + CLAIM_WINDOW)       revert WindowStillOpen();
        if (recipient == address(0))                                 revert ZeroAddress();

        uint256 bnbBal  = address(this).balance;
        uint256 usdtBal = usdt.balanceOf(address(this));

        emit UnclaimedFundsResolved(recipient, bnbBal, usdtBal);

        /// @dev Transfers only non-zero amounts.
        if (bnbBal > 0) {
            Address.sendValue(payable(recipient), bnbBal);
        }
        /// @dev Transfers only non-zero amounts.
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

    /// @notice Accepts BNB sent directly to this contract.
    /// @dev The refund BNB normally arrives through enableRefund().
    receive() external payable {}
}
