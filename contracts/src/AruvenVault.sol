// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20Burnable} from "./IERC20Burnable.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @notice Chainlink-compatible USD price feed.
interface IAruvenPriceFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

interface IAruvenVault {
    /// @notice A strategy swap executed by the agent.
    /// @param tokenIn   asset sold from the vault
    /// @param tokenOut  asset bought into the vault
    /// @param amountIn  amount of tokenIn swapped
    /// @param amountOut amount of tokenOut received
    /// @param reasonHash keccak256 of the agent's journaled reason string
    event TradeExecuted(address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut, bytes32 reasonHash);

    /// @notice Protocol fee routed in by the hook.
    /// @param token   asset received
    /// @param amount  amount received
    event FeeReceived(address indexed token, uint256 amount);

    /// @notice Vault-held $ARUVEN burned forever.
    event VaultBurn(uint256 amount);

    /// @notice An epoch checkpoint was recorded (journal head hash).
    event EpochCheckpoint(uint256 indexed epoch, bytes32 journalHead);

    /// @notice Risk parameters updated by governance.
    event RiskParamsUpdated(uint256 maxTradeBps, uint256 dailyLossBps, uint256 minInterval);

    /// @notice Strategy token list updated by governance.
    event StrategyTokenUpdated(address indexed token, bool allowed);
    event RouterUpdated(address indexed router, bool allowed);
    event PriceFeedUpdated(address indexed token, address indexed feed, uint32 maxAge);
    event NativePriceFeedUpdated(address indexed feed, uint32 maxAge);
    event EpochNavUpdated(uint256 indexed epoch, uint256 nav, uint256 loss);

    // ---- errors ----
    error NotAgent();
    error NotBurner();
    error NotAdmin();
    error TokenNotAllowed();
    error TradeTooLarge();
    error DailyLossCapHit();
    error CooldownActive();
    error ZeroAddress();
    error BadAmount();
    error WrongToken();
    error BadRouterCall();
    error TooLittleOut();
    error RouterNotApproved();
    error RiskNotInitialized();
    error PriceFeedMissing();
    error InvalidPrice();
    error StalePrice();
    error InvalidRiskParams();
    error ManualLossReportingDisabled();
}

/// @title AruvenVault
/// @notice Non-custodial treasury for the ARUVEN ecosystem. Receives protocol
///         fees from the AruvenHook, hosts the agent's trading capital, and
///         exposes full on-chain accounting (holdings, NAV inputs, fee inflow,
///         trade history). Withdrawals are executed only via the timelock.
///
/// @dev Role model (roles are granted by the deploying governance):
///      - AGENT_ROLE: may call `executeSwap`, bounded by hard risk limits.
///        This is the ONLY privileged write path an external agent ever has.
///      - BURNER_ROLE: may burn the vault's $ARUVEN balance (deflation leg).
///      - GOVERNANCE (timelock): the vault's admin role holder; the only path
///        that can change parameters or rescue non-strategy assets.
///
///      Risk limits are enforced IN CONTRACT, not in agent code: even a fully
///      compromised agent cannot drain the treasury — worst case it trades
///      badly within the per-trade and epoch-loss caps.

contract AruvenVault is IAruvenVault, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct SwapResult { uint256 amountSpent; uint256 amountOut; }

    // ---- roles ----
    bytes32 public constant AGENT_ROLE = keccak256("AGENT_ROLE");
    bytes32 public constant BURNER_ROLE = keccak256("BURNER_ROLE");

    /// @notice The governance admin (a TimelockController). Sole holder of
    ///         admin rights: parameter changes, role grants, and rescue.
    address public immutable admin;

    // ---- risk limits (contract-enforced) ----
    /// @notice Max fraction of a token's vault balance swap-able in one trade, in bps (e.g. 500 = 5%).
    uint256 public maxTradeBps;
    /// @notice Max net loss of the vault NAV from the current epoch anchor,
    ///         expressed in bps of anchor NAV (e.g. 200 = 2%). This is not a rolling 24h limit.
    uint256 public dailyLossBps;
    /// @notice Minimum seconds between agent trades (anti-spam / circuit breaker time).
    uint256 public minInterval;
    /// @notice Anchor NAV for epoch-loss accounting, set by rollEpoch().
    uint256 public epochAnchorNav;
    /// @notice Loss accumulated in the current epoch (in "loss units": stablecoin-denominated value).
    uint256 public epochLossUnits;
    /// @notice Current epoch id (epochs are rolled by governance/ops script).
    uint256 public epoch;

    // ---- state ----
    /// @notice The ARUVEN token (for burns and NAV accounting).
    IERC20Burnable public immutable aruven;
    /// @notice Tokens the agent may trade (whitelist).
    mapping(address => bool) public strategyToken;
    address[] private _strategyTokens;
    mapping(address => bool) private _strategyTokenTracked;
    mapping(address => bool) public approvedRouter;
    mapping(address => address) public priceFeed;
    mapping(address => uint32) public maxPriceAge;
    /// @notice USD price feed and freshness bound for native ETH held by the vault.
    address public nativePriceFeed;
    uint32 public nativeMaxPriceAge;
    /// @notice Timestamp of the last agent trade.
    uint64 public lastTradeAt;

    /// @param admin_      governance timelock
    /// @param aruven_     the $ARUVEN token
    /// @param maxTradeBps_ initial per-trade cap (bps of vault balance)
    /// @param dailyLossBps_ initial epoch loss cap (bps of anchor NAV)
    /// @param minInterval_  initial min seconds between trades
    constructor(address admin_, address aruven_, uint256 maxTradeBps_, uint256 dailyLossBps_, uint256 minInterval_) {
        if (admin_ == address(0) || aruven_ == address(0)) revert ZeroAddress();
        admin = admin_;
        aruven = IERC20Burnable(aruven_);
        if (maxTradeBps_ > 10_000 || dailyLossBps_ > 10_000) revert InvalidRiskParams();
        maxTradeBps = maxTradeBps_;
        dailyLossBps = dailyLossBps_;
        minInterval = minInterval_;
        epochAnchorNav = 0; // rolled in via `rollEpoch` once fees start flowing
    }

    // ---- modifiers ----
    modifier onlyAgent() {
        if (!IAccessControl(admin).hasRole(AGENT_ROLE, msg.sender)) revert NotAgent();
        _;
    }
    modifier onlyBurner() {
        if (!IAccessControl(admin).hasRole(BURNER_ROLE, msg.sender)) revert NotBurner();
        _;
    }
    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    // ---- fee intake ----
    /// @notice Receive native-ETH protocol fees from the hook or revenue router.
    function onNativeFeeReceived() external payable nonReentrant {
        if (msg.value == 0) revert BadAmount();
        emit FeeReceived(address(0), msg.value);
    }

    /// @notice Receive ERC-20 protocol fees from the hook or revenue router.
    function onFeeReceived(address token, uint256 amount) external nonReentrant {
        if (token == address(0) || amount == 0) revert BadAmount();
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        emit FeeReceived(token, amount);
    }

    // ---- agent execution ----
    /// @notice Execute a strategy swap from the vault. Only AGENT_ROLE.
    /// @dev `amountOutMin` is the slippage bound; the router must return at
    ///      least it. The caller (agent) cannot receive tokens — output always
    ///      stays in the vault.
    function executeSwap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address router,
        bytes calldata routerData,
        bytes32 reasonHash
    ) external nonReentrant onlyAgent {
        _validateSwap(tokenIn, tokenOut, amountIn, router);
        lastTradeAt = uint64(block.timestamp);

        SwapResult memory result = _performSwap(
            tokenIn, tokenOut, amountIn, amountOutMin, router, routerData
        );
        _enforceDailyLossCap();
        emit TradeExecuted(tokenIn, tokenOut, result.amountSpent, result.amountOut, reasonHash);
    }

    function _validateSwap(address tokenIn, address tokenOut, uint256 amountIn, address router)
        internal
        view
    {
        if (router == address(0)) revert ZeroAddress();
        if (!approvedRouter[router]) revert RouterNotApproved();
        if (!strategyToken[tokenIn] || !strategyToken[tokenOut]) revert TokenNotAllowed();
        if (tokenIn == tokenOut) revert WrongToken();
        if (amountIn == 0) revert BadAmount();
        if (block.timestamp < lastTradeAt + minInterval) revert CooldownActive();
        if (epochAnchorNav == 0) revert RiskNotInitialized();

        uint256 balance = IERC20(tokenIn).balanceOf(address(this));
        if (amountIn > Math.mulDiv(balance, maxTradeBps, 10_000)) revert TradeTooLarge();
    }

    function _performSwap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address router,
        bytes calldata routerData
    ) internal returns (SwapResult memory result) {
        uint256 beforeIn = IERC20(tokenIn).balanceOf(address(this));
        uint256 beforeOut = IERC20(tokenOut).balanceOf(address(this));

        IERC20(tokenIn).forceApprove(router, amountIn);
        // solhint-disable-next-line avoid-low-level-calls
        (bool ok,) = router.call(routerData);
        if (!ok) revert BadRouterCall();

        uint256 afterIn = IERC20(tokenIn).balanceOf(address(this));
        uint256 afterOut = IERC20(tokenOut).balanceOf(address(this));
        if (afterIn > beforeIn || afterOut < beforeOut) revert BadRouterCall();

        result.amountSpent = beforeIn - afterIn;
        result.amountOut = afterOut - beforeOut;
        if (result.amountSpent == 0 || result.amountSpent > amountIn) revert BadRouterCall();
        if (result.amountOut < amountOutMin) revert TooLittleOut();

        IERC20(tokenIn).forceApprove(router, 0);
    }

    function _enforceDailyLossCap() internal {
        uint256 currentNav = _currentNav();
        uint256 actualLoss = currentNav < epochAnchorNav ? epochAnchorNav - currentNav : 0;
        uint256 lossCap = Math.mulDiv(epochAnchorNav, dailyLossBps, 10_000);
        if (actualLoss > lossCap) revert DailyLossCapHit();
        epochLossUnits = actualLoss;
        emit EpochNavUpdated(epoch, currentNav, actualLoss);
    }

    // ---- burn leg ----
    /// @notice Burn vault-held $ARUVEN (BURNER_ROLE, e.g. epoch burn scheduler).
    function burnVaultTokens(uint256 amount) external onlyBurner {
        if (amount == 0) revert BadAmount();
        aruven.burn(amount);
        emit VaultBurn(amount);
    }

    // ---- epochs & journal checkpoints ----
    /// @notice Roll the epoch: record journal head hash + anchor NAV. Admin only
    ///         (called by an ops script through the timelock's executor or a
    ///         designated keeper).
    function rollEpoch(bytes32 journalHead) external onlyAdmin {
        uint256 nav = _currentNav();
        if (nav == 0) revert InvalidPrice();
        epoch += 1;
        epochAnchorNav = nav;
        epochLossUnits = 0;
        emit EpochCheckpoint(epoch, journalHead);
        emit EpochNavUpdated(epoch, nav, 0);
    }

    /// @notice Agent-reported loss accounting is no longer authoritative.
    ///         Loss is derived from on-chain balances and trusted feeds in
    ///         executeSwap, so a compromised agent cannot skip the check.
    function chargeLoss(uint256) external pure {
        revert ManualLossReportingDisabled();
    }

    function _currentNav() internal view returns (uint256 nav) {
        for (uint256 i; i < _strategyTokens.length; ++i) {
            address token = _strategyTokens[i];
            if (strategyToken[token]) nav += _tokenValue(token);
        }
        // Native ETH can enter through protocol fees. Include it in NAV so
        // epoch loss checks cannot ignore treasury value held outside ERC-20s.
        if (address(this).balance != 0) nav += _nativeValue();
    }

    function _nativeValue() internal view returns (uint256) {
        address feed = nativePriceFeed;
        uint32 ageLimit = nativeMaxPriceAge;
        if (feed == address(0) || ageLimit == 0) revert PriceFeedMissing();
        IAruvenPriceFeed oracle = IAruvenPriceFeed(feed);
        uint8 feedDecimals = oracle.decimals();
        if (feedDecimals > 36) revert InvalidPrice();
        (uint80 roundId, int256 answer,, uint256 updatedAt, uint80 answeredInRound) = oracle.latestRoundData();
        if (
            answer <= 0 || uint256(answer) > type(uint128).max || updatedAt == 0
                || answeredInRound < roundId || updatedAt > block.timestamp
        ) revert InvalidPrice();
        if (block.timestamp - updatedAt > ageLimit) revert StalePrice();
        // ETH balance is denominated in wei (18 decimals); result is USD 1e18.
        return Math.mulDiv(address(this).balance, uint256(answer), 10 ** uint256(feedDecimals));
    }

    function _tokenValue(address token) internal view returns (uint256) {
        address feed = priceFeed[token];
        uint32 ageLimit = maxPriceAge[token];
        if (feed == address(0) || ageLimit == 0) revert PriceFeedMissing();
        IAruvenPriceFeed oracle = IAruvenPriceFeed(feed);
        uint8 feedDecimals = oracle.decimals();
        uint8 tokenDecimals = IERC20Metadata(token).decimals();
        if (feedDecimals > 36 || tokenDecimals > 36) revert InvalidPrice();
        (uint80 roundId, int256 answer,, uint256 updatedAt, uint80 answeredInRound) = oracle.latestRoundData();
        if (answer <= 0 || uint256(answer) > type(uint128).max || updatedAt == 0 || answeredInRound < roundId || updatedAt > block.timestamp) revert InvalidPrice();
        if (block.timestamp - updatedAt > ageLimit) revert StalePrice();
        uint256 scale = 10 ** (uint256(feedDecimals) + uint256(tokenDecimals));
        uint256 balance = IERC20(token).balanceOf(address(this));
        return Math.mulDiv(balance, uint256(answer) * 1e18, scale);
    }

    // ---- accounting views ----
    /// @notice Balance of any held asset (the dashboard reads these directly).
    function holdings(address token) external view returns (uint256) {
        return IERC20(token).balanceOf(address(this));
    }

    // ---- governance parameter updates ----
    function setRiskParams(uint256 maxTradeBps_, uint256 dailyLossBps_, uint256 minInterval_) external onlyAdmin {
        if (maxTradeBps_ > 10_000 || dailyLossBps_ > 10_000) revert InvalidRiskParams();
        maxTradeBps = maxTradeBps_;
        dailyLossBps = dailyLossBps_;
        minInterval = minInterval_;
        emit RiskParamsUpdated(maxTradeBps_, dailyLossBps_, minInterval_);
    }

    function setStrategyToken(address token, bool allowed) external onlyAdmin {
        if (token == address(0)) revert ZeroAddress();
        strategyToken[token] = allowed;
        if (allowed && !_strategyTokenTracked[token]) {
            _strategyTokenTracked[token] = true;
            _strategyTokens.push(token);
        }
        emit StrategyTokenUpdated(token, allowed);
    }

    function setRouter(address router, bool allowed) external onlyAdmin {
        if (router == address(0)) revert ZeroAddress();
        approvedRouter[router] = allowed;
        emit RouterUpdated(router, allowed);
    }

    function setPriceFeed(address token, address feed, uint32 maxAge) external onlyAdmin {
        if (token == address(0) || feed == address(0) || maxAge == 0) revert ZeroAddress();
        if (IAruvenPriceFeed(feed).decimals() > 36 || IERC20Metadata(token).decimals() > 36) revert InvalidPrice();
        priceFeed[token] = feed;
        maxPriceAge[token] = maxAge;
        emit PriceFeedUpdated(token, feed, maxAge);
    }

    /// @notice Configure the trusted USD feed used to value native ETH holdings.
    function setNativePriceFeed(address feed, uint32 maxAge) external onlyAdmin {
        if (feed == address(0) || maxAge == 0) revert ZeroAddress();
        if (IAruvenPriceFeed(feed).decimals() > 36) revert InvalidPrice();
        nativePriceFeed = feed;
        nativeMaxPriceAge = maxAge;
        emit NativePriceFeedUpdated(feed, maxAge);
    }

    function currentNav() external view returns (uint256) {
        return _currentNav();
    }

    /// @notice Governance rescue for non-strategy assets accidentally sent here.
    ///         Strategy tokens and $ARUVEN are NOT rescuable — treasury stays.
    function rescue(address token, address to) external onlyAdmin {
        if (strategyToken[token] || token == address(aruven)) revert TokenNotAllowed();
        IERC20(token).safeTransfer(to, IERC20(token).balanceOf(address(this)));
    }
}
