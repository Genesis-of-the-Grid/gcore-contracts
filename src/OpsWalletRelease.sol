// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "./IOpsWalletRelease.sol";

/**
 * @title OpsWalletRelease
 * @author Elementi Studios Labs GmbH
 * @notice One-time Ops-Wallet release of USD 550'000 after Softcap.
 *
 *  Amount: USD 550'000 (fixed, one-time)
 *  Trigger: Softcap confirmed on-chain
 *  Mechanism: single release, authorised by the owner Safe
 *
 *  Purpose-restricted to:
 *   1. Legal documentation / full legal opinion
 *   2. KYC/KYB provider runtime costs during presale
 *   3. External smart contract audit
 *
 *  All other raised funds stay in PresaleContract until withdrawToCustody()
 *  (only after a successful finalize) moves them to the custody-bank account.
 *  No extension, no second release — even at Hardcap.
 *
 * @dev Owner is the project Safe. The M-of-N approval lives in the Safe, so this
 *      contract enforces only the release preconditions and the one-time limit.
 *      Ownable2Step: ownership transfer requires the new owner to accept, which
 *      makes it impossible to hand control to an unusable address by mistake.
 */
contract OpsWalletRelease is IOpsWalletRelease, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice USDT token held and released by this contract.
    IERC20 public immutable usdt;

    /// @notice The PresaleContract allowed to call enableRelease(); zero until linked.
    address public presaleContract;

    // ─── State ──────────────────────────────────────────────────────────────
    /// @notice True once the PresaleContract has confirmed the softcap.
    bool    public releaseEnabled;
    /// @notice True after the one release; no further payout is possible.
    bool    public fundsReleased;

    // ─── Custom errors ──────────────────────────────────────────────────────
    error ZeroAddress();
    error AlreadySet();
    error NotPresale();
    error AlreadyEnabled();
    error ReleaseNotEnabled();
    error AlreadyReleased();
    error InsufficientBalance();
    error InvalidAmount();

    // ─── Events ─────────────────────────────────────────────────────────────
    event ReleaseEnabled(uint256 usdtReceived);
    event FundsReleased(address indexed recipient, uint256 amount);
    event PresaleContractSet(address indexed presale);

    /// @notice Restricts a function to the linked PresaleContract.
    /// @dev Only the linked PresaleContract may call.
    modifier onlyPresale() {
        if (msg.sender != presaleContract) revert NotPresale();
        _;
    }

    /// @notice Sets the USDT token and the owner.
    /// @param _usdt  USDT token
    /// @param _owner Initial owner (handed over to the project Safe after deploy)
    constructor(address _usdt, address _owner) Ownable(_owner) {
        if (_usdt == address(0)) revert ZeroAddress();
        usdt = IERC20(_usdt);
    }

    // ─── Setup (one-time, after deploy) ─────────────────────────────────────
    /// @notice Links the PresaleContract (one-time).
    /// @dev Owner only; reverts if already set or if `_presale` is zero.
    function setPresaleContract(address _presale) external onlyOwner {
        if (presaleContract != address(0)) revert AlreadySet();
        if (_presale == address(0))        revert ZeroAddress();
        presaleContract = _presale;
        emit PresaleContractSet(_presale);
    }

    // ─── Called by PresaleContract on Softcap success ───────────────────────
    /// @inheritdoc IOpsWalletRelease
    /// @notice Unlocks the one-time operational release after softcap.
    /// @dev Called by PresaleContract when the softcap release is triggered; one-time.
    function enableRelease() external override onlyPresale {
        if (releaseEnabled) revert AlreadyEnabled();
        releaseEnabled = true;
        emit ReleaseEnabled(usdt.balanceOf(address(this)));
    }

    // ─── Release (one-time, Safe-authorised) ────────────────────────────────
    /// @notice Pays out the operational budget once. After this call no further
    ///         release is possible — any remaining balance stays locked, by design.
    /// @dev Owner (Safe) only. State is updated before the transfer (CEI).
    function release(address recipient, uint256 usdtAmount)
        external nonReentrant onlyOwner
    {
        if (!releaseEnabled)         revert ReleaseNotEnabled();
        if (fundsReleased)           revert AlreadyReleased();
        if (recipient == address(0)) revert ZeroAddress();
        if (usdtAmount == 0)         revert InvalidAmount();

        uint256 available = usdt.balanceOf(address(this));
        if (usdtAmount > available) revert InsufficientBalance();

        fundsReleased = true;

        emit FundsReleased(recipient, usdtAmount);
        usdt.safeTransfer(recipient, usdtAmount);
    }

    /// @notice USDT currently held by this contract.
    /// @dev Convenience view for dashboards.
    function usdtBalance() external view returns (uint256) {
        return usdt.balanceOf(address(this));
    }
}
