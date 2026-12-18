// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts/utils/math/SafeCast.sol";
import "./IVestingContract.sol";

/// @author Elementi Studios Labs GmbH
/// @notice Burn function of the GCORE token.
interface IBurnable {
    function burn(uint256 amount) external;
}

/// @author Elementi Studios Labs GmbH
/// @notice Read access to the Early Bird contract.
interface ISeedContract {
    function investorCount() external view returns (uint256);
    function getInvestors(uint256 offset, uint256 limit) external view returns (address[] memory);
    function allocation(address investor) external view returns (uint256);
    function totalSold() external view returns (uint256);
    function saleActive() external view returns (bool);
}

/**
 * @title VestingContract
 * @author Elementi Studios Labs GmbH
 * @notice Dynamic vesting for presale investors.
 *
 *  All investors receive the SAME vesting tier, regardless of purchase phase.
 *  Tier is determined by total USD raised, fixed once at finalize().
 *
 *  NO TGE unlock. 0% at launch, fixed. Pure per-second linear vesting from
 *  tgeTimestamp over the tier duration — no cliff, no monthly steps.
 *
 *  Funding level           Vesting duration
 *  Tier 1  Softcap $10M     12 months
 *  Tier 2  ≥$20M            15 months
 *  Tier 3  ≥$28M            18 months
 *  Tier 4  ≥$36M            21 months
 *  Tier 5  ≥$44M (Hardcap)  24 months
 *
 *  GCORE tokens are held here (Mint-as-Sold from PresaleContract).
 *  Early-Bird allocations are imported via importFromSeed() and minted here by
 *  the PresaleContract at a successful finalize (totalSeedImported).
 *  Investors call claimTokens() to receive vested amounts post-TGE.
 */
contract VestingContract is IVestingContract, AccessControl, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    bytes32 public constant ADMIN_ROLE    = keccak256("ADMIN_ROLE");
    bytes32 public constant PRESALE_ROLE  = keccak256("PRESALE_ROLE"); // PresaleContract

    IERC20  public gcore;
    bool    public tokenSet;

    // ─── Vesting tiers ──────────────────────────────────────────────────────
    struct VestingTier {
        uint256 vestingMonths; // Linear vesting duration in months (no TGE unlock)
    }

    // Thresholds in USD (18 decimals) — highest matching tier wins
    uint256 public constant TIER2_THRESHOLD = 20_000_000 * 1e18;
    uint256 public constant TIER3_THRESHOLD = 28_000_000 * 1e18;
    uint256 public constant TIER4_THRESHOLD = 36_000_000 * 1e18;
    uint256 public constant TIER5_THRESHOLD = 44_000_000 * 1e18;

    VestingTier[5] public tiers;

    // ─── State ──────────────────────────────────────────────────────────────
    mapping(address => uint256) public allocation;    // Total GCORE allocated
    mapping(address => uint256) public claimed;       // Total GCORE claimed
    address[] public investors;
    mapping(address => bool) private _isInvestor;

    uint256 public activeTier;        // 0–4, set at finalize
    uint48  public tgeTimestamp;      // Set by PresaleContract in finalize() (success)
    bool    public vestingActive;     // True after setFundingLevel called
    bool    public presaleFailed;     // True if softcap not reached — enables burnOnFailure

    address public seedContract;
    bool    public seedContractSet;
    mapping(address => bool) public seedAllocationImported;
    uint256 public override totalSeedImported;                    // minted at finalize (success)

    // ─── Custom errors ──────────────────────────────────────────────────────
    error ZeroAddress();
    error ZeroAmount();
    error AlreadySet();
    error VestingNotActive();
    error AlreadyMarked();
    error TGEAlreadySet();
    error TGENotInFuture();
    error PresaleNotFailed();
    error NothingToBurn();
    error SeedContractNotSet();
    error VestingAlreadyActive();
    error SeedSaleStillActive();
    error TGENotReached();
    error NothingToClaim();

    // ─── Events ─────────────────────────────────────────────────────────────
    event AllocationAdded(address indexed investor, uint256 gcoreAmount);
    event PresaleFailedMarked();
    event FundingLevelSet(uint256 totalRaisedUSD, uint256 tierIndex);
    event TGESet(uint256 tgeTimestamp);
    event TokensClaimed(address indexed investor, uint256 amount);
    event TokensBurned(uint256 amount);
    event SeedContractSet(address indexed seedContract);
    event TokenSet(address indexed gcore);
    event VestingTierSet(uint256 indexed tierIndex, uint256 vestingMonths);
    event PauseStatusChanged(address indexed admin, bool isPaused);

    /// @notice Gives `admin` the admin roles and sets the five vesting tiers.
    /// @param admin Initial holder of DEFAULT_ADMIN_ROLE and ADMIN_ROLE
    constructor(address admin) {
        if (admin == address(0)) revert ZeroAddress();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ADMIN_ROLE, admin);
        _initTiers();
    }

    /// @notice Set GCORE token address (called after GCOREToken deployment).
    function setToken(address _gcore) external onlyRole(ADMIN_ROLE) {
        if (tokenSet)              revert AlreadySet();
        if (_gcore == address(0))  revert ZeroAddress();
        gcore    = IERC20(_gcore);
        tokenSet = true;
        emit TokenSet(_gcore);
    }

    // ─── Called by PresaleContract on each purchase ─────────────────────────
    function addAllocation(address investor, uint256 gcoreAmount)
        external override onlyRole(PRESALE_ROLE)
    {
        if (investor == address(0)) revert ZeroAddress();
        if (gcoreAmount == 0)       revert ZeroAmount();

        if (!_isInvestor[investor]) {
            _isInvestor[investor] = true;
            investors.push(investor);
        }
        allocation[investor] += gcoreAmount;
        emit AllocationAdded(investor, gcoreAmount);
    }

    // ─── Called by PresaleContract at finalize (failure path) ───────────────
    function markPresaleFailed() external override onlyRole(PRESALE_ROLE) {
        if (!vestingActive)  revert VestingNotActive();
        if (presaleFailed)   revert AlreadyMarked();
        presaleFailed = true;
        emit PresaleFailedMarked();
    }

    // ─── Called by PresaleContract at finalize ──────────────────────────────
    function setFundingLevel(uint256 totalRaisedUSD)
        external override onlyRole(PRESALE_ROLE)
    {
        if (vestingActive) revert AlreadySet();
        vestingActive = true;

        if      (totalRaisedUSD >= TIER5_THRESHOLD) activeTier = 4;
        else if (totalRaisedUSD >= TIER4_THRESHOLD) activeTier = 3;
        else if (totalRaisedUSD >= TIER3_THRESHOLD) activeTier = 2;
        else if (totalRaisedUSD >= TIER2_THRESHOLD) activeTier = 1;
        else                                         activeTier = 0;

        emit FundingLevelSet(totalRaisedUSD, activeTier);
    }

    /// @notice Sets the TGE timestamp. Called once by PresaleContract.finalize() (success).
    function setTGE(uint256 _tgeTimestamp) external override onlyRole(PRESALE_ROLE) {
        if (!vestingActive)                    revert VestingNotActive();
        if (tgeTimestamp != 0)                 revert TGEAlreadySet();
        if (_tgeTimestamp <= block.timestamp)  revert TGENotInFuture();
        tgeTimestamp = SafeCast.toUint48(_tgeTimestamp);
        emit TGESet(_tgeTimestamp);
    }

    // ─── Admin: burn stuck tokens after presale failure ─────────────────────
    /// @notice Burns all GCORE held here if presale failed (Softcap not reached).
    function burnOnFailure() external nonReentrant onlyRole(ADMIN_ROLE) {
        if (!presaleFailed) revert PresaleNotFailed();

        uint256 balance = gcore.balanceOf(address(this));
        if (balance == 0) revert NothingToBurn();

        emit TokensBurned(balance);
        IBurnable(address(gcore)).burn(balance);
    }

    // ─── Seed import ────────────────────────────────────────────────────────
    /// @notice Register the SeedContract address (one-time, admin only).
    function setSeedContract(address _seed) external onlyRole(ADMIN_ROLE) {
        if (seedContractSet)        revert AlreadySet();
        if (_seed == address(0))    revert ZeroAddress();
        seedContract    = _seed;
        seedContractSet = true;
        emit SeedContractSet(_seed);
    }

    /// @notice Permissionless paginated import of seed allocations into VestingContract.
    ///         Only possible after the seed sale is closed (saleActive == false) and
    ///         before presale finalization (vestingActive == false). Each investor
    ///         is imported once; a closed seed sale cannot change allocations.
    function importFromSeed(uint256 offset, uint256 limit) external nonReentrant {
        if (!seedContractSet) revert SeedContractNotSet();
        if (vestingActive)    revert VestingAlreadyActive();

        ISeedContract seed = ISeedContract(seedContract);
        if (seed.saleActive()) revert SeedSaleStillActive();

        address[] memory addrs = seed.getInvestors(offset, limit);

        for (uint256 i; i < addrs.length; i++) {
            address inv = addrs[i];
            if (seedAllocationImported[inv]) continue;
            uint256 amount = seed.allocation(inv);
            if (amount == 0) continue;

            seedAllocationImported[inv] = true;
            totalSeedImported          += amount;
            if (!_isInvestor[inv]) {
                _isInvestor[inv] = true;
                investors.push(inv);
            }
            allocation[inv] += amount;
            emit AllocationAdded(inv, amount);
        }
    }

    /// @notice True once every GCORE sold in the SeedContract has been imported.
    ///         Checked by PresaleContract.finalize() on success. False while no
    ///         SeedContract is set, so the import cannot be skipped by accident.
    function seedImportComplete() external view override returns (bool) {
        if (!seedContractSet) return false;
        return totalSeedImported == ISeedContract(seedContract).totalSold();
    }

    // ─── Investor: claim vested tokens ──────────────────────────────────────
    function claimTokens() external nonReentrant whenNotPaused {
        if (!vestingActive)                                    revert VestingNotActive();
        if (tgeTimestamp == 0 || block.timestamp < tgeTimestamp) revert TGENotReached();

        uint256 claimable = claimableAmount(msg.sender);
        if (claimable == 0) revert NothingToClaim();

        claimed[msg.sender] += claimable;
        gcore.safeTransfer(msg.sender, claimable);
        emit TokensClaimed(msg.sender, claimable);
    }

    // ─── View: claimable amount ─────────────────────────────────────────────
    function claimableAmount(address investor) public view returns (uint256) {
        if (!vestingActive || tgeTimestamp == 0 || block.timestamp < tgeTimestamp) {
            return 0;
        }

        uint256 total = allocation[investor];
        if (total == 0) return 0;

        // Pure per-second linear vesting — no TGE unlock, no monthly steps.
        // 1 month = exactly 30 days (invariant).
        uint256 duration = tiers[activeTier].vestingMonths * 30 days;

        uint256 elapsed = block.timestamp - tgeTimestamp;
        if (elapsed > duration) elapsed = duration;

        uint256 totalVested    = Math.mulDiv(total, elapsed, duration);
        uint256 alreadyClaimed = claimed[investor];

        if (totalVested <= alreadyClaimed) return 0;
        return totalVested - alreadyClaimed;
    }

    /// @notice Full vesting state for an investor, for off-chain (website) recompute.
    ///         No TGE unlock — vesting is pure per-second linear over
    ///         durationSeconds starting at tgeTimestamp.
    function vestingSchedule(address investor) external view returns (
        uint256 totalAllocation,
        uint256 tge,
        uint256 durationSeconds,
        uint256 vestingMonths,
        uint256 alreadyClaimed,
        uint256 claimable
    ) {
        vestingMonths   = tiers[activeTier].vestingMonths;
        totalAllocation = allocation[investor];
        tge             = tgeTimestamp;
        durationSeconds = vestingMonths * 30 days;
        alreadyClaimed  = claimed[investor];
        claimable       = claimableAmount(investor);
    }

    function pause() external onlyRole(ADMIN_ROLE) {
        _pause();
        emit PauseStatusChanged(msg.sender, true);
    }

    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
        emit PauseStatusChanged(msg.sender, false);
    }

    function investorCount() external view returns (uint256) {
        return investors.length;
    }

    // ─── Tier initialization ────────────────────────────────────────────────
    function _initTiers() private {
        // No TGE unlock in any tier — pure linear over the duration.
        _setTier(0, 12); // Tier 1: Softcap $10M
        _setTier(1, 15); // Tier 2: ≥$20M
        _setTier(2, 18); // Tier 3: ≥$28M
        _setTier(3, 21); // Tier 4: ≥$36M
        _setTier(4, 24); // Tier 5: ≥$44M Hardcap
    }

    function _setTier(uint256 index, uint256 vestingMonths) private {
        tiers[index] = VestingTier({ vestingMonths: vestingMonths });
        emit VestingTierSet(index, vestingMonths);
    }
}
