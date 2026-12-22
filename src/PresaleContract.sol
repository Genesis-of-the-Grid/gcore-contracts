// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/utils/Address.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts/utils/math/SafeCast.sol";
import "./IGCOREToken.sol";
import "./IVestingContract.sol";
import "./ILiquidityLock.sol";
import "./IRefundContract.sol";
import "./IOpsWalletRelease.sol";

/// @author Elementi Studios Labs GmbH
/// @notice Chainlink price feed.
/// @dev Only the functions PresaleContract needs (BNB/USD feed).
interface AggregatorV3Interface {
    /// @notice Latest price round of the feed.
    /// @dev Checked for a positive answer, staleness and round completeness.
    function latestRoundData() external view returns (
        uint80 roundId, int256 answer, uint256 startedAt,
        uint256 updatedAt, uint80 answeredInRound
    );
    /// @notice Decimals of the feed answer.
    /// @dev 8 for the Chainlink BNB/USD feed.
    function decimals() external view returns (uint8);
}

/**
 * @title PresaleContract
 * @author Elementi Studios Labs GmbH
 * @notice Manages the 6-phase GCORE presale (Jan 2027 – Oct 2027).
 *
 *  Phases:
 *   I   Genesis Awakens    $0.04  01.01–31.01.2027  50M  Rush×1.50 (opens 12:00 UTC)
 *   II  Echoes of Bastion  $0.05  01.02–28.02.2027  50M  Rush×1.25
 *   III Architects Arise   $0.06  01.03–31.03.2027  50M  Rush×1.20
 *   IV  Founders Assemble  $0.07  01.04–30.04.2027 125M  Rush×1.20
 *   V   The Last Bastion   $0.08  01.05–31.05.2027 125M  Rush×1.25
 *   VI  The Last Gate      $0.09  01.06–31.10.2027 200M  Rush×1.15 (alternating)
 *       Phase VI also takes over the unsold part of the 10M Early Bird
 *       allocation, see rolloverEarlyBird().
 *
 *  Rush: last 7 days per phase (Phase VI: last 11 days, operator-toggled).
 *  Rush multiplier applies to TOKEN QUANTITY, not price.
 *  Softcap: USD 10'000'000  |  Presale end: 31.10.2027
 *
 *  Supply: 90M fixed at deploy + 600M phase pools + 10M Early Bird = 700M max.
 *  Sold Early Bird tokens are minted at finalize from the imported seed
 *  allocations; unsold ones roll over into the Phase VI pool.
 *
 *  DEX liquidity: 4% of the minted total supply, fixed at finalize.
 *  The LiquidityLock holds 28M GCORE (= 4% of 700M) as the upper bound and
 *  burns whatever is not needed. USDT side = GCORE side x USD 0.10.
 *
 * @dev Mint-as-Sold: every purchase mints GCORE straight to the VestingContract.
 *      OPERATOR_ROLE (KYC backend) manages the whitelist and the Phase VI rush;
 *      ADMIN_ROLE (Safe) links contracts, pauses, finalizes and withdraws after a
 *      successful finalize. receive() accepts BNB from other sources.
 */
contract PresaleContract is AccessControl, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Contract version.
    string  public constant VERSION        = "1.0.0";
    /// @notice Role that may link contracts, pause, finalize and withdraw.
    bytes32 public constant ADMIN_ROLE    = keccak256("ADMIN_ROLE");
    /// @notice Role of the KYC backend: whitelist and Phase VI rush toggle.
    bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");

    // ─── Custom errors ──────────────────────────────────────────────────────
    error ZeroAddress();
    error AlreadySet();
    error AlreadyFinalized();
    error PresaleStillActive();
    error ContractsNotSet();
    error LiquidityLockNotSet();
    error TGEInPast();
    error NotPhaseVI();
    error PresaleClosed();
    error NoBNBSent();
    error NotWhitelisted();
    error NoUSDTSent();
    error NotFinalizedOrSuccess();
    error AlreadyTriggered();
    error SoftcapNotReached();
    error BelowMinTicket();
    error PhasePoolExhausted();
    error InvalidOraclePrice();
    error StaleOraclePrice();
    error StaleOracleRound();
    error SeedImportIncomplete();
    error PresaleNotStarted();

    // ─── External contracts ─────────────────────────────────────────────────
    /// @notice The GCORE token.
    IGCOREToken       public immutable gcore;
    /// @notice The USDT token accepted for purchases.
    IERC20            public immutable usdt;
    /// @notice VestingContract that holds the sold GCORE; set once via setContracts().
    IVestingContract  public vestingContract;
    /// @notice RefundContract used if the softcap is missed; set once via setContracts().
    IRefundContract   public refundContract;
    /// @notice OpsWalletRelease that receives the operational budget; set once via setContracts().
    IOpsWalletRelease public opsWallet;
    /// @notice Chainlink BNB/USD price feed.
    AggregatorV3Interface public immutable bnbPriceFeed; // Chainlink BNB/USD

    // ─── Constants ──────────────────────────────────────────────────────────
    /// @notice Minimum total raised for a successful presale (USD, 18 decimals).
    uint256 public constant SOFTCAP_USD      = 10_000_000 * 1e18; // USD 10M (18 dec)
    /// @notice USDT sent to OpsWalletRelease when the softcap is reached.
    uint256 public constant OPS_RELEASE_USDT = 550_000 * 1e18;    // USD 550k
    /// @notice Maximum age of the Chainlink price, in seconds.
    uint256 public constant CHAINLINK_STALENESS = 3600;            // 1 hour max age

    // DEX liquidity: 4% of the minted total supply (incl. the pool itself).
    /// @notice DEX pool share of the minted supply, in basis points.
    uint256 public constant DEX_LIQUIDITY_BPS     = 400;                 // 4.00%
    /// @notice Upper bound of the DEX pool, minted to the LiquidityLock at deployment.
    uint256 public constant DEX_LIQUIDITY_MAX     = 28_000_000 * 1e18;   // minted to LiquidityLock at deploy
    /// @notice DEX listing price per GCORE (USD, 18 decimals).
    uint256 public constant DEX_LISTING_PRICE_USD = 0.10 ether;          // USD per GCORE, 18 dec

    // Early Bird: the unsold part rolls over into Phase VI.
    /// @notice GCORE reserved for the Early Bird.
    uint256 public constant EARLY_BIRD_ALLOCATION = 10_000_000 * 1e18;

    // ─── Phase definitions ──────────────────────────────────────────────────
    struct Phase {
        uint256 startTime;
        uint256 endTime;
        uint256 pricePerGcore;  // USD per GCORE, 18 decimals (e.g. 0.04e18)
        uint256 tokenPool;      // GCORE available, 18 decimals
        uint256 tokensSold;     // GCORE sold, 18 decimals
        uint256 minTicketUSD;   // Minimum purchase USD, 18 decimals
        uint256 rushMultiplier; // e.g. 1.5e18 for ×1.50
        uint256 rushStartTime;  // When rush begins
        bool    rushAlternating;// Phase VI: rush toggled by operator
    }

    /// @notice The six presale phases.
    Phase[6] public phases;
    /// @notice True while the operator has the Phase VI rush switched on.
    bool     public phaseVIRushActive; // Operator-controlled rush toggle for Phase VI
    /// @notice True once rolloverEarlyBird() has run.
    bool     public earlyBirdRolledOver; // Unsold Early Bird tokens added to Phase VI

    // ─── Investor records ───────────────────────────────────────────────────
    struct InvestorData {
        uint256 gcoreAllocated; // Total GCORE to receive
        uint256 bnbPaid;        // BNB paid (wei)
        uint256 usdtPaid;       // USDT paid (18 dec)
        uint256 totalUSDPaid;   // USD value at purchase time (18 dec)
        bool    whitelisted;
    }

    /// @notice Purchase record and whitelist status per wallet.
    mapping(address investor => InvestorData data) public investors;
    /// @notice Every wallet that was ever whitelisted, in order.
    address[] public investorList;
    mapping(address investor => bool listed) private _inInvestorList;

    // ─── Presale state ──────────────────────────────────────────────────────
    /// @notice Total raised in USD (18 decimals), BNB valued at purchase time.
    uint256 public totalRaisedUSD;    // Cumulative USD raised, 18 dec
    /// @notice Total BNB paid for purchases.
    uint256 public totalBNBCollected; // Total BNB in contract
    /// @notice Total USDT paid for purchases.
    uint256 public totalUSDTCollected;// Total USDT in contract
    /// @notice True once finalize() has run.
    bool    public finalized;
    /// @notice True if finalize() found the softcap reached.
    bool    public presaleSuccess;
    /// @notice True once the operational budget has been released.
    bool    public softcapTriggered;
    /// @notice TGE timestamp: optional before finalize, fixed at a successful finalize.
    uint48  public tgeTimestamp;
    /// @notice GCORE for the DEX pool, fixed at a successful finalize.
    uint256 public dexLiquidityGcore; // Set at finalize (success)
    /// @notice USDT for the DEX pool, fixed at a successful finalize.
    uint256 public dexLiquidityUsdt;  // Set at finalize (success)

    // ─── Events ─────────────────────────────────────────────────────────────
    event TokensPurchased(
        address indexed buyer,
        uint256 usdAmount,
        uint256 gcoreAmount,
        uint8   phase,
        bool    isRush
    );
    event WhitelistAdded(address indexed investor);
    event WhitelistRemoved(address indexed investor);
    event PresaleFinalized(bool indexed softcapReached, uint256 totalRaisedUSD);
    event SoftcapReleaseTriggered(uint256 indexed totalRaisedUSD, uint256 usdtSentToOps);
    event RushToggled(bool active);
    event PhaseExhausted(uint8 indexed phaseIdx, address indexed closer, bool wasSweep);
    event ContractsLinked(address indexed vesting, address indexed refund, address indexed ops);
    event SeedAllocationsMinted(uint256 gcoreAmount);
    event EarlyBirdRolledOver(uint256 unsoldGcore, uint256 indexed newPhaseVIPool);
    event DexLiquidityConfigured(uint256 indexed gcoreAmount, uint256 usdtAmount, uint256 usdtSent);
    event TGETimestampSet(uint256 tgeTimestamp);
    event LiquidityLockSet(address indexed liquidityLock);
    event FundsWithdrawn(address indexed custody, uint256 bnbAmount, uint256 usdtAmount);
    event PauseStatusChanged(address indexed admin, bool isPaused);

    // ─── Modifiers ──────────────────────────────────────────────────────────
    /// @notice Restricts purchases to the time before finalize().
    /// @dev Purchases are only possible before finalize().
    modifier whenSaleOpen() {
        if (finalized) revert PresaleClosed();
        _;
    }

    /// @notice Restricts purchases to whitelisted wallets.
    /// @dev Only KYC-approved wallets may buy.
    modifier onlyWhitelisted() {
        if (!investors[msg.sender].whitelisted) revert NotWhitelisted();
        _;
    }

    // ─── Constructor ────────────────────────────────────────────────────────
    /// @notice Sets the token addresses and the price feed, gives `admin` the admin roles and
    ///         sets up the six phases.
    /// @param _gcore        GCORE token
    /// @param _usdt         USDT token
    /// @param _bnbPriceFeed Chainlink BNB/USD price feed
    /// @param admin         Initial holder of DEFAULT_ADMIN_ROLE and ADMIN_ROLE
    constructor(
        address _gcore,
        address _usdt,
        address _bnbPriceFeed,
        address admin
    ) {
        if (_gcore        == address(0)) revert ZeroAddress();
        if (_usdt         == address(0)) revert ZeroAddress();
        if (_bnbPriceFeed == address(0)) revert ZeroAddress();
        if (admin         == address(0)) revert ZeroAddress();

        gcore        = IGCOREToken(_gcore);
        usdt         = IERC20(_usdt);
        bnbPriceFeed = AggregatorV3Interface(_bnbPriceFeed);

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ADMIN_ROLE, admin);

        _initPhases();
    }

    /// @notice Link dependent contracts after deployment.
    /// @dev ADMIN_ROLE only, one-time.
    function setContracts(
        address _vesting,
        address _refund,
        address _ops
    ) external onlyRole(ADMIN_ROLE) {
        if (address(vestingContract) != address(0)) revert AlreadySet();
        if (_vesting == address(0)) revert ZeroAddress();
        if (_refund  == address(0)) revert ZeroAddress();
        if (_ops     == address(0)) revert ZeroAddress();

        vestingContract = IVestingContract(_vesting);
        refundContract  = IRefundContract(_refund);
        opsWallet       = IOpsWalletRelease(_ops);

        emit ContractsLinked(_vesting, _refund, _ops);
    }

    // ─── Whitelist ──────────────────────────────────────────────────────────
    /// @notice Whitelists a KYC-approved wallet.
    /// @dev OPERATOR_ROLE only. Already whitelisted wallets are left unchanged.
    function addToWhitelist(address investor) external onlyRole(OPERATOR_ROLE) {
        if (investor == address(0)) revert ZeroAddress();
        /// @dev Only wallets not yet whitelisted; each wallet enters investorList once.
        if (!investors[investor].whitelisted) {
            investors[investor].whitelisted = true;
            /// @dev Each wallet enters investorList once.
            if (!_inInvestorList[investor]) {
                _inInvestorList[investor] = true;
                investorList.push(investor);
            }
            emit WhitelistAdded(investor);
        }
    }

    /// @notice Whitelists several wallets in one transaction.
    /// @dev OPERATOR_ROLE only. Zero addresses and whitelisted wallets are skipped.
    function addToWhitelistBatch(address[] calldata addrs) external onlyRole(OPERATOR_ROLE) {
        uint256 count = addrs.length;
        /// @dev Same steps as addToWhitelist() for each address.
        for (uint256 i = 0; i < count; ++i) {
            /// @dev Skip zero addresses and wallets that are already whitelisted.
            if (addrs[i] != address(0) && !investors[addrs[i]].whitelisted) {
                investors[addrs[i]].whitelisted = true;
                /// @dev Each wallet enters investorList once.
                if (!_inInvestorList[addrs[i]]) {
                    _inInvestorList[addrs[i]] = true;
                    investorList.push(addrs[i]);
                }
                emit WhitelistAdded(addrs[i]);
            }
        }
    }

    /// @notice Removes a wallet from the whitelist.
    /// @dev OPERATOR_ROLE only. Existing allocations stay untouched.
    function removeFromWhitelist(address investor) external onlyRole(OPERATOR_ROLE) {
        if (investor == address(0)) revert ZeroAddress();
        investors[investor].whitelisted = false;
        emit WhitelistRemoved(investor);
    }

    // ─── Rush toggle (Phase VI only) ────────────────────────────────────────
    /// @notice Switches the Phase VI rush on or off.
    /// @dev OPERATOR_ROLE only, only while Phase VI is active.
    function setPhaseVIRush(bool active) external onlyRole(OPERATOR_ROLE) {
        if (_activePhaseIndex() != 5) revert NotPhaseVI();
        phaseVIRushActive = active;
        emit RushToggled(active);
    }

    // ─── Early Bird rollover into Phase VI ──────────────────────────────────
    /// @notice Adds the Early Bird tokens that were not sold to the Phase VI pool.
    ///         Permissionless and one-time: the amount follows from the imported
    ///         seed allocations, the caller cannot influence it. Needs the Early
    ///         Bird to be closed and fully imported, and the presale started.
    /// @dev New Phase VI pool = 200M + (10M − imported Early Bird allocations).
    function rolloverEarlyBird() external {
        if (earlyBirdRolledOver)                    revert AlreadySet();
        if (block.timestamp < phases[0].startTime)  revert PresaleNotStarted();
        if (!vestingContract.seedImportComplete())  revert SeedImportIncomplete();

        earlyBirdRolledOver = true;
        uint256 unsold  = EARLY_BIRD_ALLOCATION - vestingContract.totalSeedImported();
        uint256 newPool = phases[5].tokenPool + unsold;
        phases[5].tokenPool = newPool;

        emit EarlyBirdRolledOver(unsold, newPool);
    }

    // ─── Purchase: BNB ──────────────────────────────────────────────────────
    /// @notice Buys GCORE with BNB at the current phase price.
    /// @dev BNB is valued with the Chainlink feed. The GCORE is minted to the VestingContract.
    function buyWithBNB() external payable nonReentrant whenNotPaused whenSaleOpen onlyWhitelisted {
        if (msg.value == 0) revert NoBNBSent();

        uint256 bnbPriceUSD = _getBNBPriceUSD();
        uint256 usdValue    = (msg.value * bnbPriceUSD) / 1e18;

        uint8 phaseIdx = uint8(_activePhaseIndex());
        bool  isRush   = _isRushPeriod(phaseIdx);

        uint256 gcoreAmount = _processPurchase(msg.sender, usdValue);

        investors[msg.sender].bnbPaid       += msg.value;
        investors[msg.sender].totalUSDPaid  += usdValue;
        totalBNBCollected                   += msg.value;
        totalRaisedUSD                      += usdValue;

        gcore.mint(address(vestingContract), gcoreAmount);
        vestingContract.addAllocation(msg.sender, gcoreAmount);

        emit TokensPurchased(msg.sender, usdValue, gcoreAmount, phaseIdx + 1, isRush);
    }

    // ─── Purchase: USDT ─────────────────────────────────────────────────────
    /// @notice Buys GCORE with USDT at the current phase price.
    /// @dev Needs a prior USDT approval. The GCORE is minted to the VestingContract.
    function buyWithUSDT(uint256 usdtAmount) external nonReentrant whenNotPaused whenSaleOpen onlyWhitelisted {
        if (usdtAmount == 0) revert NoUSDTSent();

        usdt.safeTransferFrom(msg.sender, address(this), usdtAmount);

        uint8 phaseIdx = uint8(_activePhaseIndex());
        bool  isRush   = _isRushPeriod(phaseIdx);

        uint256 gcoreAmount = _processPurchase(msg.sender, usdtAmount);

        investors[msg.sender].usdtPaid      += usdtAmount;
        investors[msg.sender].totalUSDPaid  += usdtAmount;
        totalUSDTCollected                  += usdtAmount;
        totalRaisedUSD                      += usdtAmount;

        gcore.mint(address(vestingContract), gcoreAmount);
        vestingContract.addAllocation(msg.sender, gcoreAmount);

        emit TokensPurchased(msg.sender, usdtAmount, gcoreAmount, phaseIdx + 1, isRush);
    }

    // ─── Finalize ───────────────────────────────────────────────────────────
    /// @notice Optional TGE date, set before finalize(). finalize() keeps it only if it is
    ///         earlier than the default (finalize + 30 days) and still in the future.
    /// @dev ADMIN_ROLE only, before finalize(). Values above uint48 are rejected.
    function setTGETimestamp(uint256 ts) external onlyRole(ADMIN_ROLE) {
        if (finalized) revert AlreadyFinalized();
        tgeTimestamp = SafeCast.toUint48(ts);
        emit TGETimestampSet(ts);
    }

    /// @notice Finalizes presale. Callable after 31.10.2027 or if all pools exhausted.
    /// @dev ADMIN_ROLE only, one-time. Success: TGE, Early Bird mint, ops release, DEX
    ///      liquidity. Failure: all funds go to the RefundContract.
    function finalize() external nonReentrant onlyRole(ADMIN_ROLE) {
        if (finalized) revert AlreadyFinalized();
        if (block.timestamp <= phases[5].endTime && !_allPoolsExhausted()) revert PresaleStillActive();
        if (address(vestingContract) == address(0)) revert ContractsNotSet();

        finalized = true;
        presaleSuccess = totalRaisedUSD >= SOFTCAP_USD;

        /// @dev Success path: fix the TGE before anything is distributed.
        if (presaleSuccess) {
            if (liquidityLock == address(0)) revert LiquidityLockNotSet();
            // Default: TGE = now + 30 days. Manual setTGETimestamp() is respected
            // only if it is earlier — it cannot push TGE beyond the 30-day default.
            /// @dev Fall back to the default if no earlier TGE was set.
            if (tgeTimestamp == 0 || tgeTimestamp > block.timestamp + 30 days) {
                tgeTimestamp = SafeCast.toUint48(block.timestamp + 30 days);
            }
            if (tgeTimestamp <= block.timestamp) revert TGEInPast();
        }

        vestingContract.setFundingLevel(totalRaisedUSD);
        emit PresaleFinalized(presaleSuccess, totalRaisedUSD);

        /// @dev Distribute on success, otherwise hand everything to the refunds.
        if (presaleSuccess) {
            _distributeOnSuccess(tgeTimestamp);
        } else {
            _transferToRefund();
        }
    }

    // ─── Admin: withdraw raised funds to custody (post-finalize, success) ───
    /// @notice Moves all raised BNB and USDT to the custody account.
    /// @dev ADMIN_ROLE only, only after a successful finalize.
    function withdrawToCustody(address custodyAddress) external nonReentrant onlyRole(ADMIN_ROLE) {
        if (!finalized || !presaleSuccess) revert NotFinalizedOrSuccess();
        if (custodyAddress == address(0))  revert ZeroAddress();

        uint256 bnbBalance  = address(this).balance;
        uint256 usdtBalance = usdt.balanceOf(address(this));

        emit FundsWithdrawn(custodyAddress, bnbBalance, usdtBalance);

        /// @dev Transfers only non-zero amounts.
        if (bnbBalance > 0) {
            Address.sendValue(payable(custodyAddress), bnbBalance);
        }
        /// @dev Transfers only non-zero amounts.
        if (usdtBalance > 0) {
            usdt.safeTransfer(custodyAddress, usdtBalance);
        }
    }

    // ─── View helpers ───────────────────────────────────────────────────────
    /// @notice Current phase (1–6) and whether its rush is active.
    /// @dev Reverts with "No active phase" before the start and after the last phase.
    function getCurrentPhase() external view returns (uint8 phase, bool isRush) {
        uint256 idx = _activePhaseIndex();
        phase  = uint8(idx + 1);
        isRush = _isRushPeriod(uint8(idx));
    }

    /// @notice Purchase record of `investor`.
    /// @dev Read by the RefundContract.
    function getInvestorData(address investor) external view returns (InvestorData memory) {
        return investors[investor];
    }

    /// @notice Full data of phase `idx` (0–5).
    /// @dev Reverts for an index above 5.
    function getPhase(uint8 idx) external view returns (Phase memory) {
        return phases[idx];
    }

    /// @notice Number of wallets that were ever whitelisted.
    /// @dev Length of `investorList`.
    function investorCount() external view returns (uint256) {
        return investorList.length;
    }

    /// @notice DEX liquidity (GCORE + USDT) as it would be set if the presale
    ///         finalized successfully right now. After finalize: the fixed values.
    ///         Before finalize, imported Early-Bird allocations are counted even
    ///         though they are only minted at finalize.
    /// @dev Same formula as finalize(), see _dexLiquidity().
    function previewDexLiquidity() external view returns (uint256 gcoreAmount, uint256 usdtAmount) {
        /// @dev After finalize the fixed values, before it the live calculation.
        if (finalized) {
            gcoreAmount = dexLiquidityGcore;
            usdtAmount  = dexLiquidityUsdt;
        } else {
            uint256 seedPending = address(vestingContract) == address(0)
                ? 0
                : vestingContract.totalSeedImported();
            (gcoreAmount, usdtAmount) = _dexLiquidity(gcore.totalSupply() + seedPending);
        }
    }

    // ─── Admin: trigger softcap release (mid-presale) ───────────────────────
    /// @notice Releases the operational budget once the softcap is reached.
    /// @dev ADMIN_ROLE only, one-time, before finalize(). Otherwise finalize() does it.
    function triggerSoftcapRelease() external nonReentrant onlyRole(ADMIN_ROLE) {
        if (softcapTriggered)           revert AlreadyTriggered();
        if (finalized)                  revert AlreadyFinalized();
        if (totalRaisedUSD < SOFTCAP_USD) revert SoftcapNotReached();
        _executeSoftcapRelease();
    }

    // ─── Pause ──────────────────────────────────────────────────────────────
    /// @notice Pauses purchases.
    /// @dev ADMIN_ROLE only. Emits Paused (OpenZeppelin) and PauseStatusChanged.
    function pause() external onlyRole(ADMIN_ROLE) {
        _pause();
        emit PauseStatusChanged(msg.sender, true);
    }

    /// @notice Lifts the pause.
    /// @dev ADMIN_ROLE only. Emits Unpaused (OpenZeppelin) and PauseStatusChanged.
    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
        emit PauseStatusChanged(msg.sender, false);
    }

    // ─── Internal: purchase logic ───────────────────────────────────────────
    /// @notice Books a purchase in the active phase and returns the GCORE amount.
    /// @dev Applies the minimum ticket, the rush multiplier, the phase pool and the dust sweep.
    function _processPurchase(address buyer, uint256 usdValue) internal returns (uint256 gcoreAmount) {
        if (!investors[buyer].whitelisted) revert NotWhitelisted();

        uint256 phaseIdx    = _activePhaseIndex();
        Phase storage phase = phases[phaseIdx];

        if (usdValue < phase.minTicketUSD) revert BelowMinTicket();

        gcoreAmount = (usdValue * 1e18) / phase.pricePerGcore;

        /// @dev The rush multiplier applies to the token quantity, not the price.
        if (_isRushPeriod(uint8(phaseIdx))) {
            gcoreAmount = (gcoreAmount * phase.rushMultiplier) / 1e18;
        }

        if (phase.tokensSold + gcoreAmount > phase.tokenPool) revert PhasePoolExhausted();
        phase.tokensSold += gcoreAmount;

        /// @dev Phase sold out exactly, or a remainder below one minimum ticket is swept.
        if (phase.tokensSold == phase.tokenPool) {
            emit PhaseExhausted(uint8(phaseIdx), buyer, false);
        } else if (phase.tokenPool > phase.tokensSold) {
            uint256 dust     = phase.tokenPool - phase.tokensSold;
            uint256 minGcore = phase.minTicketUSD > 0
                ? (phase.minTicketUSD * 1e18) / phase.pricePerGcore
                : 0;
            // Always use rush-adjusted effectiveMin so that dust which would
            // become unsellable once rush starts is swept immediately.
            uint256 effectiveMin = minGcore > 0
                ? (minGcore * phase.rushMultiplier) / 1e18
                : 0;
            /// @dev Give the unsellable remainder to this buyer.
            if (effectiveMin > 0 && dust < effectiveMin) {
                phase.tokensSold  = phase.tokenPool;
                gcoreAmount      += dust;
                emit PhaseExhausted(uint8(phaseIdx), buyer, true);
            }
        }

        investors[buyer].gcoreAllocated += gcoreAmount;
    }

    // ─── Internal: phase detection ──────────────────────────────────────────
    /// @notice Index (0–5) of the phase that currently sells.
    /// @dev A sold-out phase passes on to the next one even before its start date.
    function _activePhaseIndex() internal view returns (uint256) {
        uint256 active = 6;          // 6 = no phase found
        bool prevExhausted = false;
        /// @dev Walks the phases in order and stops at the first one that is neither
        ///      sold out nor over: it sells if it has started or its predecessor sold out.
        for (uint256 i = 0; i < 6; ++i) {
            /// @dev Sold out (running or ended): remember it and move on.
            if (phases[i].tokensSold >= phases[i].tokenPool) {
                prevExhausted = true;
                continue;
            }
            if (block.timestamp > phases[i].endTime) continue; // ended with tokens left
            /// @dev Started, or opened early by the sell-out of the previous phase.
            if (block.timestamp >= phases[i].startTime || prevExhausted) {
                active = i;
            }
            break;
        }
        if (active == 6) revert("No active phase");
        return active;
    }

    /// @notice True if the rush multiplier applies in phase `phaseIdx`.
    /// @dev Phase VI additionally needs the operator toggle.
    function _isRushPeriod(uint8 phaseIdx) internal view returns (bool) {
        Phase storage phase = phases[phaseIdx];
        /// @dev Phase VI: rush only while the operator has it switched on.
        if (phaseIdx == 5) {
            return phaseVIRushActive &&
                   block.timestamp >= phase.rushStartTime;
        }
        return block.timestamp >= phase.rushStartTime;
    }

    // ─── Internal: Chainlink BNB price ──────────────────────────────────────
    /// @notice BNB price in USD with 18 decimals.
    /// @dev Rejects non-positive, stale (older than CHAINLINK_STALENESS) and incomplete rounds.
    function _getBNBPriceUSD() internal view returns (uint256) {
        (
            uint80  roundId,
            int256  answer,
            ,
            uint256 updatedAt,
            uint80  answeredInRound
        ) = bnbPriceFeed.latestRoundData();

        if (answer <= 0)                                          revert InvalidOraclePrice();
        if (updatedAt < block.timestamp - CHAINLINK_STALENESS)   revert StaleOraclePrice();
        if (answeredInRound < roundId)                            revert StaleOracleRound();

        return uint256(answer) * 1e10;
    }

    // ─── Internal: finalize helpers ─────────────────────────────────────────
    /// @notice Enables the ops release and sends up to OPS_RELEASE_USDT.
    /// @dev Sends what is there if the USDT balance is smaller.
    function _executeSoftcapRelease() internal {
        softcapTriggered = true;
        opsWallet.enableRelease();

        uint256 usdtBal = usdt.balanceOf(address(this));
        uint256 toSend  = usdtBal < OPS_RELEASE_USDT ? usdtBal : OPS_RELEASE_USDT;
        if (toSend > 0) usdt.safeTransfer(address(opsWallet), toSend);

        emit SoftcapReleaseTriggered(totalRaisedUSD, toSend);
    }

    /// @notice Success path of finalize().
    /// @dev Mints the Early Bird allocations, sets the TGE, releases the ops budget if still
    ///      pending and configures the DEX liquidity.
    function _distributeOnSuccess(uint48 _tgeTimestamp) internal {
        // 1. Early Bird: every seed allocation must be imported, then backed by
        //    minted GCORE. importFromSeed() is locked once vesting is active, so
        //    an incomplete import here would leave seed buyers without tokens.
        if (!vestingContract.seedImportComplete()) revert SeedImportIncomplete();
        uint256 seedTotal = vestingContract.totalSeedImported();
        /// @dev Back the imported Early Bird allocations with minted GCORE.
        if (seedTotal > 0) {
            gcore.mint(address(vestingContract), seedTotal);
            emit SeedAllocationsMinted(seedTotal);
        }

        vestingContract.setTGE(_tgeTimestamp);

        /// @dev Release the ops budget if triggerSoftcapRelease() was never called.
        if (!softcapTriggered) {
            _executeSoftcapRelease();
        }

        // 2. DEX liquidity: 4% of the now final minted supply.
        (uint256 liqGcore, uint256 liqUsdt) = _dexLiquidity(gcore.totalSupply());
        dexLiquidityGcore = liqGcore;
        dexLiquidityUsdt  = liqUsdt;

        // If buyers paid mostly in BNB, the USDT balance can be short. Send what
        // is there; the LiquidityLock reports the shortfall (usdtShortfall()) and
        // only adds liquidity once it holds the full target amount.
        uint256 usdtBal = usdt.balanceOf(address(this));
        uint256 usdtSent = usdtBal < liqUsdt ? usdtBal : liqUsdt;
        if (usdtSent > 0) usdt.safeTransfer(liquidityLock, usdtSent);

        ILiquidityLock(liquidityLock).configureLiquidity(liqGcore, liqUsdt);
        emit DexLiquidityConfigured(liqGcore, liqUsdt, usdtSent);
    }

    /// @notice DEX pool amounts for a given minted supply.
    /// @dev Pool = 4% of the minted total supply, the pool itself included:
    ///      pool = (supply - 28M) x 4 / 96. At 700M supply this is exactly 28M.
    ///      `supplyInclMaxPool` must contain the full 28M minted to the lock.
    function _dexLiquidity(uint256 supplyInclMaxPool)
        internal pure returns (uint256 gcoreAmount, uint256 usdtAmount)
    {
        uint256 supplyExclPool = supplyInclMaxPool - DEX_LIQUIDITY_MAX;
        gcoreAmount = Math.mulDiv(supplyExclPool, DEX_LIQUIDITY_BPS, 10_000 - DEX_LIQUIDITY_BPS);
        if (gcoreAmount > DEX_LIQUIDITY_MAX) gcoreAmount = DEX_LIQUIDITY_MAX;
        usdtAmount = (gcoreAmount * DEX_LISTING_PRICE_USD) / 1e18;
    }

    /// @notice Failure path of finalize(): moves all funds to the RefundContract.
    /// @dev Marks the vesting as failed, then transfers USDT and BNB.
    function _transferToRefund() internal {
        vestingContract.markPresaleFailed();

        uint256 usdtBalance = usdt.balanceOf(address(this));
        /// @dev Transfers only a non-zero USDT balance.
        if (usdtBalance > 0) {
            usdt.safeTransfer(address(refundContract), usdtBalance);
            refundContract.depositUSDT(usdtBalance);
        }

        uint256 bnbBalance = address(this).balance;
        refundContract.enableRefund{value: bnbBalance}();
    }

    /// @notice True if every phase pool is sold out.
    /// @dev Not exhausted before the Early Bird rollover: until then Phase VI can
    ///      still grow, so an early finalize would cut off those tokens.
    function _allPoolsExhausted() internal view returns (bool) {
        if (!earlyBirdRolledOver) return false;
        bool allSold = true;
        /// @dev Stops at the first phase with tokens left.
        for (uint256 i = 0; i < 6 && allSold; ++i) {
            allSold = phases[i].tokensSold >= phases[i].tokenPool;
        }
        return allSold;
    }

    // ─── LiquidityLock address (set separately to break circular dep) ───────
    /// @notice The LiquidityLock; set once via setLiquidityLock().
    address public liquidityLock;

    /// @notice Links the LiquidityLock (one-time).
    /// @dev ADMIN_ROLE only. Separate from setContracts() to break a circular dependency.
    function setLiquidityLock(address _liqLock) external onlyRole(ADMIN_ROLE) {
        if (liquidityLock != address(0)) revert AlreadySet();
        if (_liqLock == address(0))      revert ZeroAddress();
        liquidityLock = _liqLock;
        emit LiquidityLockSet(_liqLock);
    }

    // ─── Phase initialization ───────────────────────────────────────────────
    // Timestamps (UTC):
    //   Jan 1, 2027 12:00 = 1798804800   Feb 1 = 1801440000   Mar 1 = 1803859200
    //   Apr 1, 2027 = 1806537600   May 1, 2027 = 1809129600
    //   Jun 1, 2027 = 1811808000   Nov 1, 2027 = 1825027200
    /// @notice Sets the six phases.
    /// @dev Called once from the constructor.
    function _initPhases() private {
        // Phase I — Genesis Awakens
        phases[0] = Phase({
            startTime:      1798804800,          // 01.01.2027 12:00 UTC (13:00 CET)
            endTime:        1801439999,          // 31.01.2027 23:59:59
            pricePerGcore:  0.04 ether,          // $0.04
            tokenPool:      50_000_000 * 1e18,
            tokensSold:     0,
            minTicketUSD:   100 * 1e18,          // $100
            rushMultiplier: 1.50 ether,          // ×1.50
            rushStartTime:  1800835200,          // 25.01.2027 (last 7 days)
            rushAlternating:false
        });

        // Phase II — Echoes of the Bastion
        phases[1] = Phase({
            startTime:      1801440000,          // 01.02.2027
            endTime:        1803859199,          // 28.02.2027 23:59:59
            pricePerGcore:  0.05 ether,          // $0.05
            tokenPool:      50_000_000 * 1e18,
            tokensSold:     0,
            minTicketUSD:   100 * 1e18,          // $100
            rushMultiplier: 1.25 ether,          // ×1.25
            rushStartTime:  1803254400,          // 22.02.2027 (last 7 days)
            rushAlternating:false
        });

        // Phase III — Architects Arise
        phases[2] = Phase({
            startTime:      1803859200,          // 01.03.2027
            endTime:        1806537599,          // 31.03.2027 23:59:59
            pricePerGcore:  0.06 ether,          // $0.06
            tokenPool:      50_000_000 * 1e18,
            tokensSold:     0,
            minTicketUSD:   100 * 1e18,          // $100
            rushMultiplier: 1.20 ether,          // ×1.20
            rushStartTime:  1805932800,          // 25.03.2027 (last 7 days)
            rushAlternating:false
        });

        // Phase IV — Founders Assemble
        phases[3] = Phase({
            startTime:      1806537600,          // 01.04.2027
            endTime:        1809129599,          // 30.04.2027 23:59:59
            pricePerGcore:  0.07 ether,          // $0.07
            tokenPool:      125_000_000 * 1e18,
            tokensSold:     0,
            minTicketUSD:   100 * 1e18,          // $100
            rushMultiplier: 1.20 ether,          // ×1.20
            rushStartTime:  1808524800,          // 24.04.2027 (last 7 days)
            rushAlternating:false
        });

        // Phase V — The Last Bastion
        phases[4] = Phase({
            startTime:      1809129600,          // 01.05.2027
            endTime:        1811807999,          // 31.05.2027 23:59:59
            pricePerGcore:  0.08 ether,          // $0.08
            tokenPool:      125_000_000 * 1e18,
            tokensSold:     0,
            minTicketUSD:   100 * 1e18,          // $100
            rushMultiplier: 1.25 ether,          // ×1.25
            rushStartTime:  1811203200,          // 25.05.2027 (last 7 days)
            rushAlternating:false
        });

        // Phase VI — The Last Gate (alternating rush, operator-controlled)
        phases[5] = Phase({
            startTime:      1811808000,          // 01.06.2027
            endTime:        1825027199,          // 31.10.2027 23:59:59
            pricePerGcore:  0.09 ether,          // $0.09
            tokenPool:      200_000_000 * 1e18,  // 210M - 10M Early Bird; unsold part: rolloverEarlyBird()
            tokensSold:     0,
            minTicketUSD:   100 * 1e18,          // $100
            rushMultiplier: 1.15 ether,          // ×1.15
            rushStartTime:  1824076800,          // 21.10.2027 (last 11 days)
            rushAlternating:true
        });
    }

    /// @notice Accepts BNB from other sources.
    /// @dev Wanted: lets funds from other channels be paid in.
    receive() external payable {}
}
