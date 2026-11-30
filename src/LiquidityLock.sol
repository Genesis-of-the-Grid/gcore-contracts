// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IPancakeRouter {
    function addLiquidity(
        address tokenA, address tokenB,
        uint256 amountADesired, uint256 amountBDesired,
        uint256 amountAMin, uint256 amountBMin,
        address to, uint256 deadline
    ) external returns (uint256 amountA, uint256 amountB, uint256 liquidity);

    function factory() external pure returns (address);
}

interface IPancakeFactory {
    function getPair(address tokenA, address tokenB) external view returns (address pair);
}

interface IBurnableGCORE {
    function burn(uint256 amount) external;
}

/**
 * @title LiquidityLock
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
 */
contract LiquidityLock is AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    bytes32 public constant ADMIN_ROLE   = keccak256("ADMIN_ROLE");
    bytes32 public constant PRESALE_ROLE = keccak256("PRESALE_ROLE"); // PresaleContract

    IERC20          public gcore;
    IERC20          public immutable usdt;
    IPancakeRouter  public immutable pancakeRouter;

    bool    public tokenSet;

    // ─── Lock state ─────────────────────────────────────────────────────────
    uint256 public constant LOCK_DURATION = 730 days; // 24 months
    uint256 public lockStartTime;
    uint256 public lockEndTime;
    bool    public liquidityAdded;

    // ─── Pool amounts (set once by PresaleContract at finalize) ─────────────
    bool    public liquidityConfigured;
    uint256 public gcoreForLiquidity;
    uint256 public usdtForLiquidity;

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

    // ─── Events ─────────────────────────────────────────────────────────────
    event TokenSet(address gcore);
    event USDTReceived(uint256 amount);
    event LiquidityConfigured(uint256 gcoreAmount, uint256 usdtAmount, uint256 gcoreBurned);
    event LiquidityAdded(uint256 gcoreAmount, uint256 usdtAmount, uint256 lpAmount);
    event LiquidityWithdrawn(address recipient, uint256 lpAmount);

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

    function setToken(address _gcore) external onlyRole(ADMIN_ROLE) {
        if (tokenSet)              revert AlreadySet();
        if (_gcore == address(0))  revert ZeroAddress();
        gcore    = IERC20(_gcore);
        tokenSet = true;
        emit TokenSet(_gcore);
    }

    // ─── Configure pool amounts (PresaleContract, at finalize) ──────────────
    /// @notice Fixes the pool amounts and burns the GCORE that is not needed.
    ///         Called once by PresaleContract on a successful finalize.
    /// @param gcoreAmount  GCORE for the pool (4% of minted supply, ≤ balance)
    /// @param usdtAmount   USDT for the pool (gcoreAmount x USD 0.10)
    function configureLiquidity(uint256 gcoreAmount, uint256 usdtAmount)
        external onlyRole(PRESALE_ROLE) nonReentrant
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
    /// @param slippageBps  Slippage tolerance in basis points (e.g. 100 = 1%)
    function addLiquidityToPancakeSwap(uint256 slippageBps)
        external onlyRole(ADMIN_ROLE) nonReentrant
    {
        if (liquidityAdded)       revert LiquidityAlreadyAdded();
        if (!liquidityConfigured) revert NotConfigured();
        if (slippageBps > 500)    revert SlippageTooHigh();

        uint256 gcoreAmount = gcoreForLiquidity;
        uint256 usdtAmount  = usdtForLiquidity;
        if (gcore.balanceOf(address(this)) < gcoreAmount) revert InsufficientGCORE();
        if (usdt.balanceOf(address(this))  < usdtAmount)  revert InsufficientUSDT();

        uint256 minGcore = gcoreAmount - (gcoreAmount * slippageBps) / 10_000;
        uint256 minUSDT  = usdtAmount  - (usdtAmount  * slippageBps) / 10_000;

        gcore.forceApprove(address(pancakeRouter), gcoreAmount);
        usdt.forceApprove(address(pancakeRouter), usdtAmount);

        (, , uint256 lpAmount) = pancakeRouter.addLiquidity(
            address(gcore),
            address(usdt),
            gcoreAmount,
            usdtAmount,
            minGcore,
            minUSDT,
            address(this),
            block.timestamp + 15 minutes
        );
        if (lpAmount == 0) revert NoLPReceived();

        // Identify and store LP token contract
        address factory = pancakeRouter.factory();
        address lpAddr  = IPancakeFactory(factory).getPair(address(gcore), address(usdt));
        lpToken = IERC20(lpAddr);

        liquidityAdded = true;
        lockStartTime  = block.timestamp;
        lockEndTime    = block.timestamp + LOCK_DURATION;

        emit LiquidityAdded(gcoreAmount, usdtAmount, lpAmount);
    }

    // ─── Withdraw LP tokens after 24-month lock ─────────────────────────────
    function withdrawLP(address recipient) external onlyRole(ADMIN_ROLE) nonReentrant {
        if (!liquidityAdded)                    revert LiquidityNotAdded();
        if (block.timestamp < lockEndTime)       revert StillLocked();
        if (recipient == address(0))             revert ZeroAddress();

        uint256 lpBal = lpToken.balanceOf(address(this));
        if (lpBal == 0) revert NoLPTokens();

        emit LiquidityWithdrawn(recipient, lpBal);
        lpToken.safeTransfer(recipient, lpBal);
    }

    // ─── View ───────────────────────────────────────────────────────────────
    function remainingLockTime() external view returns (uint256) {
        if (!liquidityAdded || block.timestamp >= lockEndTime) return 0;
        return lockEndTime - block.timestamp;
    }

    /// @notice USDT still missing for the configured pool (e.g. presale paid mostly in BNB).
    function usdtShortfall() external view returns (uint256) {
        uint256 bal = usdt.balanceOf(address(this));
        return bal >= usdtForLiquidity ? 0 : usdtForLiquidity - bal;
    }

    function gcoreBalance()  external view returns (uint256) { return gcore.balanceOf(address(this)); }
    function usdtBalance()   external view returns (uint256) { return usdt.balanceOf(address(this)); }
    function lpBalance()     external view returns (uint256) {
        if (address(lpToken) == address(0)) return 0;
        return lpToken.balanceOf(address(this));
    }
}
