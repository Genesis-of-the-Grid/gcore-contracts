// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "./IGCOREToken.sol";

/**
 * @title GCOREToken
 * @author Elementi Studios Labs GmbH
 * @notice BEP-20 Genesis Core Token — 700'000'000 GCORE max supply.
 *         Presale portion (610M) is Mint-as-Sold via PresaleContract.
 *         Fixed allocations are minted at deployment to respective contracts.
 *
 * Deployment order:
 *   1. Deploy LiquidityLock and TeamVesting first (the ecosystem reserve wallet is the project Safe)
 *   2. Deploy GCOREToken (mints fixed allocations in constructor)
 *   3. Call setPresaleContract(presaleAddress) — one-time, grants MINTER_ROLE
 *
 * @dev ERC20 with burn, EIP-2612 permit, role-based access and pause. MINTER_ROLE is
 *      granted exactly once, to the PresaleContract, through setPresaleContract().
 *      MAX_SUPPLY is enforced in mint(). Pausing blocks every balance change,
 *      including mint and burn.
 */
contract GCOREToken is IGCOREToken, ERC20, ERC20Burnable, ERC20Permit, AccessControl, Pausable {
    /// @notice Role that may pause, unpause and link the PresaleContract.
    bytes32 public constant ADMIN_ROLE  = keccak256("ADMIN_ROLE");
    /// @notice Role that may mint; held only by the PresaleContract.
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");

    /// @notice Hard upper limit of the total supply (700M GCORE, 18 decimals).
    uint256 public constant MAX_SUPPLY = 700_000_000 * 1e18;

    // Fixed allocations
    /// @notice GCORE minted to the LiquidityLock at deployment (upper bound of the DEX pool).
    uint256 public constant LIQUIDITY_ALLOCATION =  28_000_000 * 1e18; // 4.00%
    /// @notice GCORE minted to TeamVesting at deployment.
    uint256 public constant TEAM_ALLOCATION      =  52_000_000 * 1e18; // 7.43%
    /// @notice GCORE minted to the ecosystem reserve wallet at deployment.
    uint256 public constant ECOSYSTEM_ALLOCATION =  10_000_000 * 1e18; // 1.43%
    // Remaining 610_000_000 (87.14%) = Mint-as-Sold via PresaleContract
    uint256 private constant _INITIAL_MINT =
        LIQUIDITY_ALLOCATION + TEAM_ALLOCATION + ECOSYSTEM_ALLOCATION; // 90_000_000

    // ─── Presale contract link (set once) ───────────────────────────────────
    /// @notice The PresaleContract that holds MINTER_ROLE; zero until linked.
    address public presaleContract;

    // ─── Custom errors ──────────────────────────────────────────────────────
    error ZeroAddress();
    error ExceedsMaxSupply();
    error PresaleContractAlreadySet();

    event TokensMinted(address indexed to, uint256 amount);
    event PresaleContractSet(address indexed presale);
    event PauseStatusChanged(address indexed admin, bool isPaused);

    /// @notice Mints the fixed allocations (90M GCORE) and gives `admin` the admin roles.
    /// @param liquidityLock   LiquidityLock contract, receives 28M
    /// @param teamVesting     TeamVesting contract, receives 52M
    /// @param ecosystemWallet Ecosystem reserve wallet, receives 10M
    /// @param admin           Initial holder of DEFAULT_ADMIN_ROLE and ADMIN_ROLE
    constructor(
        address liquidityLock,
        address teamVesting,
        address ecosystemWallet,
        address admin
    ) ERC20("Genesis Core Token", "GCORE") ERC20Permit("Genesis Core Token") {
        if (admin == address(0)) revert ZeroAddress();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ADMIN_ROLE, admin);

        _mintAlloc(liquidityLock,   LIQUIDITY_ALLOCATION);
        _mintAlloc(teamVesting,     TEAM_ALLOCATION);
        _mintAlloc(ecosystemWallet, ECOSYSTEM_ALLOCATION);

        assert(totalSupply() == _INITIAL_MINT);
    }

    /**
     * @notice Links the PresaleContract and grants it MINTER_ROLE. Can only be called once.
     * @dev The one-time check on `presaleContract` makes it impossible to add a second minter
     *      through this function.
     * @param _presale Address of the deployed PresaleContract
     */
    function setPresaleContract(address _presale) external onlyRole(ADMIN_ROLE) {
        if (presaleContract != address(0)) revert PresaleContractAlreadySet();
        if (_presale == address(0)) revert ZeroAddress();
        presaleContract = _presale;
        _grantRole(MINTER_ROLE, _presale);
        emit PresaleContractSet(_presale);
    }

    /// @notice Mints one fixed allocation during deployment.
    /// @dev Only called from the constructor; rejects the zero address.
    function _mintAlloc(address to, uint256 amount) private {
        if (to == address(0)) revert ZeroAddress();
        _mint(to, amount);
        emit TokensMinted(to, amount);
    }

    /// @inheritdoc IGCOREToken
    /// @notice Mint-as-Sold: called by PresaleContract on each purchase.
    /// @dev Reverts with ExceedsMaxSupply if the mint would pass MAX_SUPPLY.
    function mint(address to, uint256 amount) external override onlyRole(MINTER_ROLE) {
        if (to == address(0)) revert ZeroAddress();
        if (totalSupply() + amount > MAX_SUPPLY) revert ExceedsMaxSupply();
        _mint(to, amount);
        emit TokensMinted(to, amount);
    }

    /// @notice Pauses all transfers, mints and burns.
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

    /// @inheritdoc ERC20
    /// @notice Moves, mints or burns tokens unless the token is paused.
    /// @dev Blocks all transfers (including mint/burn) when paused.
    function _update(address from, address to, uint256 value)
        internal override(ERC20) whenNotPaused
    {
        super._update(from, to, value);
    }
}
