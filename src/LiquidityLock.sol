// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/utils/math/SafeCast.sol";
import "./ILiquidityLock.sol";

/// @author Elementi Studios Labs GmbH
/// @notice PancakeSwap V2 router, only used to look up the factory.
/// @dev The router itself is never called for liquidity, see LiquidityLock.
interface IPancakeRouter {
    /// @notice Address of the PancakeSwap V2 factory.
    /// @dev Read once in addLiquidityToPancakeSwap().
    function factory() external view returns (address);
}

/// @author Elementi Studios Labs GmbH
/// @notice PancakeSwap V2 factory.
/// @dev Used to find or create the GCORE/USDT pair.
interface IPancakeFactory {
    /// @notice The pair of two tokens, or zero if none exists.
    /// @dev Token order does not matter.
    function getPair(address tokenA, address tokenB) external view returns (address pair);
    /// @notice Creates the pair of two tokens.
    /// @dev Reverts if the pair already exists.
    function createPair(address tokenA, address tokenB) external returns (address pair);
}

/// @author Elementi Studios Labs GmbH
/// @notice PancakeSwap V2 pair.
/// @dev Only the functions LiquidityLock needs.
interface IPancakePair {
    /// @notice The lower-sorted token of the pair.
    /// @dev Determines the order of the reserves.
    function token0() external view returns (address);
    /// @notice Total LP token supply.
    /// @dev Zero while nobody holds LP tokens.
    function totalSupply() external view returns (uint256);
    /// @notice Reserves of the pair.
    /// @dev In token0/token1 order.
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    /// @notice Mints LP tokens for the tokens sent to the pair.
    /// @dev Both tokens must be transferred to the pair first.
    function mint(address to) external returns (uint256 liquidity);
}

/// @author Elementi Studios Labs GmbH
/// @notice Burn function of the GCORE token.
/// @dev Implemented by GCOREToken (ERC20Burnable).
interface IBurnableGCORE {
    /// @notice Burns `amount` GCORE from the caller.
    /// @dev ERC20Burnable.burn.
    function burn(uint256 amount) external;
}

/**
 * @title LiquidityLock
 * @author Elementi Studios Labs GmbH
 * @notice DEX Liquidity Time-Lock for PancakeSwap launch.
 *
 *  Holdings: 4% of the minted GCORE supply + the matching USDT at USD 0.10
 *            (max. 28'000'000 GCORE + USD 2'800'000 USDT at 700M supply)
 *  Lock: 24 months (immutable, enforced by the contract)
 *  DEX: PancakeSwap V2 (BNB Chain)
 *  DEX launch: planned about 1 week after finalize() (target, not enforced on-chain)
 *  DEX launch price: USD 0.10 per GCORE
 *
 *  Flow:
 *   1. GCORE minted here at deployment (28M = upper bound)
 *   2. PresaleContract.finalize() (success) sends the USDT and calls
 *      configureLiquidity(): pool amounts are fixed, unused GCORE is burned
 *   3. Admin calls addLiquidityToPancakeSwap() → LP tokens received
 *   4. LP tokens locked for 24 months
 *   5. After lock: admin can withdraw LP tokens
 *
 *  Pair handling: anyone can create the GCORE/USDT pair on the factory before
 *  the project does, and anyone can send tokens to it and call sync(). The
 *  router would then price our deposit from those reserves and revert (or leave
 *  tokens behind). This contract therefore skips the router: it sends both
 *  tokens straight to the pair and calls pair.mint(). As long as nobody holds
 *  LP tokens of the pair, mint() prices the deposit by the amounts sent, so the
 *  pool opens at the configured price; tokens someone sent to the pair before
 *  become part of the pool, which this contract then owns. Only if the pair
 *  already has LP holders does its price apply, and then it must be within
 *  `slippageBps` of the target price.
 *
 * @dev PRESALE_ROLE (PresaleContract) fixes the amounts once; ADMIN_ROLE (Safe)
 *      adds the liquidity and, after LOCK_DURATION, withdraws the LP tokens.
 */
contract LiquidityLock is ILiquidityLock, AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Role that may add the liquidity and withdraw the LP tokens after the lock.
    bytes32 public constant ADMIN_ROLE   = keccak256("ADMIN_ROLE");
    /// @notice Role of the PresaleContract (configureLiquidity).
    bytes32 public constant PRESALE_ROLE = keccak256("PRESALE_ROLE"); // PresaleContract

    /// @notice The GCORE token; set once via setToken().
    IERC20          public gcore;
    /// @notice The USDT token (pool quote side).
    IERC20          public immutable usdt;
    /// @notice PancakeSwap V2 router, used only to find the factory.
    IPancakeRouter  public immutable pancakeRouter;

    /// @notice True once setToken() has been called.
    bool    public tokenSet;

    // ─── Lock state ─────────────────────────────────────────────────────────
    /// @notice How long the LP tokens stay locked after the liquidity is added.
    uint256 public constant LOCK_DURATION = 730 days; // 24 months
    /// @notice When the liquidity was added; 0 before.
    uint48  public lockStartTime;
    /// @notice When the LP tokens can be withdrawn; 0 before the liquidity is added.
    uint48  public lockEndTime;
    /// @notice True once the liquidity has been added.
    bool    public liquidityAdded;

    // ─── Pool amounts (set once by PresaleContract at finalize) ─────────────
    /// @notice True once configureLiquidity() has fixed the amounts.
    bool    public liquidityConfigured;
    /// @notice GCORE that goes into the pool.
    uint256 public gcoreForLiquidity;
    /// @notice USDT that goes into the pool.
    uint256 public usdtForLiquidity;

    /// @notice The LP token (the PancakeSwap pair); zero before the liquidity is added.
    IERC20  public lpToken;

    // ─── Custom errors ──────────────────────────────────────────────────────
    error ZeroAddress();
    error AlreadySet();
    error LiquidityAlreadyAdded();
    error TokenNotSet();
    error ZeroAmounts();
    error InsufficientGCORE();
    error InsufficientUSDT();
    error SlippageTooHigh();
    error NoLPReceived();
    error LiquidityNotAdded();
    error StillLocked();
    error NoLPTokens();
    error NotConfigured();
    error PoolPriceOutOfRange();

    // ─── Events ─────────────────────────────────────────────────────────────
    event TokenSet(address indexed gcore);
    event LiquidityConfigured(uint256 indexed gcoreAmount, uint256 usdtAmount, uint256 gcoreBurned);
    event LiquidityAdded(uint256 gcoreAmount, uint256 usdtAmount, uint256 indexed lpAmount);
    event LiquidityWithdrawn(address indexed recipient, uint256 lpAmount);

    /// @notice Sets the USDT token and the PancakeSwap router, and gives `admin` the admin roles.
    /// @param _usdt          USDT token
    /// @param _pancakeRouter PancakeSwap V2 router
    /// @param admin          Initial holder of DEFAULT_ADMIN_ROLE and ADMIN_ROLE
    constructor(
        address _usdt,
        address _pancakeRouter,
        address admin
    ) {
        if (_usdt          == address(0)) revert ZeroAddress();
        if (_pancakeRouter == address(0)) revert ZeroAddress();
        if (admin          == address(0)) revert ZeroAddress();

        usdt          = IERC20(_usdt);
        pancakeRouter = IPancakeRouter(_pancakeRouter);

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ADMIN_ROLE, admin);
    }

    /// @notice Sets the GCORE token (one-time).
    /// @dev ADMIN_ROLE only; reverts if already set or if `_gcore` is zero.
    function setToken(address _gcore) external onlyRole(ADMIN_ROLE) {
        if (tokenSet)              revert AlreadySet();
        if (_gcore == address(0))  revert ZeroAddress();
        gcore    = IERC20(_gcore);
        tokenSet = true;
        emit TokenSet(_gcore);
    }

    // ─── Configure pool amounts (PresaleContract, at finalize) ──────────────
    /// @inheritdoc ILiquidityLock
    /// @notice Fixes the pool amounts and burns the GCORE that is not needed.
    ///         Called once by PresaleContract on a successful finalize.
    /// @dev PRESALE_ROLE only, one-time.
    /// @param gcoreAmount  GCORE for the pool (4% of minted supply, ≤ balance)
    /// @param usdtAmount   USDT for the pool (gcoreAmount x USD 0.10)
    function configureLiquidity(uint256 gcoreAmount, uint256 usdtAmount)
        external override nonReentrant onlyRole(PRESALE_ROLE)
    {
        if (liquidityConfigured) revert AlreadySet();
        if (!tokenSet)           revert TokenNotSet();
        if (gcoreAmount == 0 || usdtAmount == 0) revert ZeroAmounts();

        uint256 bal = gcore.balanceOf(address(this));
        if (bal < gcoreAmount) revert InsufficientGCORE();

        liquidityConfigured = true;
        gcoreForLiquidity   = gcoreAmount;
        usdtForLiquidity    = usdtAmount;

        uint256 excess = bal - gcoreAmount;
        if (excess > 0) IBurnableGCORE(address(gcore)).burn(excess);

        emit LiquidityConfigured(gcoreAmount, usdtAmount, excess);
    }

    // ─── Add liquidity to PancakeSwap ───────────────────────────────────────
    /// @notice Admin calls this to add liquidity and lock LP tokens.
    ///         Planned about 1 week after finalize() (not enforced on-chain).
    ///         Amounts are fixed by configureLiquidity(); the USDT balance must
    ///         cover usdtForLiquidity (see usdtShortfall()).
    ///         Deposits directly into the pair (no router), see the contract notes.
    /// @dev ADMIN_ROLE only, one-time. The lock starts with this call.
    /// @param slippageBps  Only used if the pair already has LP holders: maximum
    ///         deviation of its price from the target price, in basis points
    ///         (e.g. 100 = 1%). A pair without LP holders is filled at the
    ///         configured amounts, whatever it holds.
    function addLiquidityToPancakeSwap(uint256 slippageBps)
        external nonReentrant onlyRole(ADMIN_ROLE)
    {
        if (liquidityAdded)       revert LiquidityAlreadyAdded();
        if (!liquidityConfigured) revert NotConfigured();
        if (slippageBps > 500)    revert SlippageTooHigh();

        uint256 gcoreAmount = gcoreForLiquidity;
        uint256 usdtAmount  = usdtForLiquidity;
        if (gcoreAmount == 0 || usdtAmount == 0) revert ZeroAmounts();
        if (gcore.balanceOf(address(this)) < gcoreAmount) revert InsufficientGCORE();
        if (usdt.balanceOf(address(this))  < usdtAmount)  revert InsufficientUSDT();

        IPancakeFactory factory = IPancakeFactory(pancakeRouter.factory());
        address pair = factory.getPair(address(gcore), address(usdt));
        if (pair == address(0)) pair = factory.createPair(address(gcore), address(usdt));

        /// @dev A pair with LP holders must already trade near the target price.
        if (IPancakePair(pair).totalSupply() > 0) {
            _checkPoolPrice(pair, gcoreAmount, usdtAmount, slippageBps);
        }

        lpToken        = IERC20(pair);
        liquidityAdded = true;
        lockStartTime  = SafeCast.toUint48(block.timestamp);
        lockEndTime    = SafeCast.toUint48(block.timestamp + LOCK_DURATION);

        // Send both sides and mint in the same transaction: nothing can happen
        // in between, so the pair cannot be re-priced after the check above.
        gcore.safeTransfer(pair, gcoreAmount);
        usdt.safeTransfer(pair, usdtAmount);
        uint256 lpAmount = IPancakePair(pair).mint(address(this));
        if (lpAmount == 0) revert NoLPReceived();

        emit LiquidityAdded(gcoreAmount, usdtAmount, lpAmount);
    }

    /// @notice Reverts if the pair's price is too far from the target price.
    /// @dev Pool price (USDT per GCORE from the reserves) must be within
    ///      slippageBps of the target price usdtAmount / gcoreAmount.
    ///      Compared cross-multiplied: reserveUsdt * gcoreAmount vs reserveGcore * usdtAmount.
    function _checkPoolPrice(address pair, uint256 gcoreAmount, uint256 usdtAmount, uint256 slippageBps)
        internal view
    {
        (uint112 r0, uint112 r1, ) = IPancakePair(pair).getReserves();
        (uint256 rGcore, uint256 rUsdt) = IPancakePair(pair).token0() == address(gcore)
            ? (uint256(r0), uint256(r1))
            : (uint256(r1), uint256(r0));
        if (rGcore == 0 || rUsdt == 0) revert PoolPriceOutOfRange();

        uint256 poolSide   = rUsdt  * gcoreAmount;
        uint256 targetSide = rGcore * usdtAmount;
        uint256 diff = poolSide > targetSide ? poolSide - targetSide : targetSide - poolSide;
        if (diff * 10_000 > targetSide * slippageBps) revert PoolPriceOutOfRange();
    }

    // ─── Withdraw LP tokens after 24-month lock ─────────────────────────────
    /// @notice Sends all LP tokens to `recipient` once the lock has ended.
    /// @dev ADMIN_ROLE only. The event is emitted before the transfer.
    function withdrawLP(address recipient) external nonReentrant onlyRole(ADMIN_ROLE) {
        if (!liquidityAdded)                    revert LiquidityNotAdded();
        if (block.timestamp < lockEndTime)       revert StillLocked();
        if (recipient == address(0))             revert ZeroAddress();

        uint256 lpBal = lpToken.balanceOf(address(this));
        if (lpBal == 0) revert NoLPTokens();

        emit LiquidityWithdrawn(recipient, lpBal);
        lpToken.safeTransfer(recipient, lpBal);
    }

    // ─── View ───────────────────────────────────────────────────────────────
    /// @notice Seconds until the LP tokens can be withdrawn; 0 if not locked.
    /// @dev 0 before the liquidity is added and after the lock has ended.
    function remainingLockTime() external view returns (uint256) {
        if (!liquidityAdded || block.timestamp >= lockEndTime) return 0;
        return lockEndTime - block.timestamp;
    }

    /// @notice USDT still missing for the configured pool (e.g. presale paid mostly in BNB).
    /// @dev 0 once the balance covers usdtForLiquidity.
    function usdtShortfall() external view returns (uint256) {
        uint256 bal = usdt.balanceOf(address(this));
        return bal >= usdtForLiquidity ? 0 : usdtForLiquidity - bal;
    }

    /// @notice GCORE currently held by this contract.
    /// @dev Convenience view for dashboards.
    function gcoreBalance()  external view returns (uint256) { return gcore.balanceOf(address(this)); }
    /// @notice USDT currently held by this contract.
    /// @dev Convenience view for dashboards.
    function usdtBalance()   external view returns (uint256) { return usdt.balanceOf(address(this)); }
    /// @notice LP tokens currently held by this contract.
    /// @dev 0 before the liquidity is added.
    function lpBalance()     external view returns (uint256) {
        if (address(lpToken) == address(0)) return 0;
        return lpToken.balanceOf(address(this));
    }
}
