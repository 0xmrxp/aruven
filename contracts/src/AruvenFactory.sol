// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AruvenToken} from "./AruvenToken.sol";
import {AruvenVault} from "./AruvenVault.sol";
import {AruvenRevenueShareRouter} from "./AruvenRevenueShareRouter.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";

interface IAruvenFeeHookDeployer {
    function predictAddress(address poolManager, address router, address governance, bytes32 salt) external view returns (address);
}

interface IAruvenFeeHookRegistration {
    function vault() external view returns (address);
    function hookGovernance() external view returns (address);
    function poolManager() external view returns (address);
    function getHookPermissions() external pure returns (Hooks.Permissions memory);
}

/// @title AruvenFactory
/// @notice Deploys the ARUVEN stack (token + vault) for the flagship $ARUVEN
///         launch AND for third-party "agent-run token" deployments.
///
/// @dev The factory deploys an immutable revenue-split router for every
///      third-party vault. The deployment's AruvenFeeHook MUST use that router
///      as its immutable fee recipient. The hook address is deployed separately
///      because Uniswap v4 hook addresses require permission-bit mining. Until
///      that hook is wired to the router, the fee share is not active.
///
///      For the flagship launch `feeShareBps = 0` (the flagship vault IS the
///      treasury). For third-party launches the factory enforces a minimum
///      share (immutable at construction).
contract AruvenFactory {
    /// @notice Third-party deployments emitted for indexer discovery.
    /// @param token deployed token
    /// @param vault deployed vault
    /// @param creator the deploying address
    /// @param feeShareBps share of protocol fees routed to the ARUVEN treasury
    /// @param metaHash keccak256 of the deployment's metadata blob (name, symbol, socials)
    event Launch(address indexed token, address indexed vault, address indexed creator, uint256 feeShareBps, bytes32 metaHash);
    event RevenueRouterCreated(address indexed vault, address indexed router, uint256 feeShareBps);
    event RevenueShareActivated(address indexed vault, address indexed router, address indexed hook, uint256 feeShareBps);

    /// @notice Governance/admin of the flagship ecosystem (timelock).
    address public immutable aruvenGovernance;
    /// @notice The flagship treasury: receives revenue shares.
    address public immutable flagshipVault;
    /// @notice Minimum share (bps) enforced for third-party launches.
    uint256 public immutable minShareBps;
    address public immutable hookDeployer;

    /// @notice Router deployed for each third-party vault.
    mapping(address => address) public revenueRouterForVault;
    mapping(address => address) public creatorForVault;
    mapping(address => address) public hookGovernanceForVault;
    mapping(address => address) public feeHookForVault;

    /// @notice Hard cap on fee share so governance can never set absurd levels.
    uint256 public constant MAX_SHARE_BPS = 2_000; // 20%

    error ShareTooLow();
    error ShareTooHigh();
    error ZeroAddress();
    error BadParams();
    error UnknownVault();
    error NotLaunchCreator();
    error HookAlreadyRegistered();
    error InvalidFeeHook();

    /// @param aruvenGovernance_ flagship governance timelock
    /// @param flagshipVault_   flagship treasury (revenue share receiver)
    /// @param minShareBps_     minimum enforced share for third parties (e.g. 1000 = 10%)
    constructor(address aruvenGovernance_, address flagshipVault_, uint256 minShareBps_, address hookDeployer_) {
        if (aruvenGovernance_ == address(0) || flagshipVault_ == address(0) || hookDeployer_ == address(0)) revert ZeroAddress();
        if (minShareBps_ > MAX_SHARE_BPS) revert ShareTooHigh();
        aruvenGovernance = aruvenGovernance_;
        flagshipVault = flagshipVault_;
        minShareBps = minShareBps_;
        hookDeployer = hookDeployer_;
    }

    /// @notice Deploy a third-party agent-run token stack.
    /// @param initialOwner     the deployer's own governance/timelock
    /// @param receiver         who receives the initial token distribution
    /// @param supply           initial mint amount
    /// @param feeShareBps      share of protocol fees to the flagship vault (>= minShareBps)
    /// @param riskMaxTradeBps  vault per-trade cap (bps)
    /// @param riskDailyLossBps vault daily loss cap (bps)
    /// @param riskMinInterval  vault trade cooldown (seconds)
    /// @param metaHash         keccak256 of metadata blob for the directory
    /// @return token the deployed token
    /// @return vault the deployed vault
    function launch(
        address initialOwner,
        address receiver,
        uint256 supply,
        uint256 feeShareBps,
        uint256 riskMaxTradeBps,
        uint256 riskDailyLossBps,
        uint256 riskMinInterval,
        bytes32 metaHash
    ) external returns (address token, address vault) {
        if (initialOwner == address(0) || receiver == address(0)) revert ZeroAddress();
        if (feeShareBps < minShareBps) revert ShareTooLow();
        if (feeShareBps > MAX_SHARE_BPS) revert ShareTooHigh();

        AruvenToken t = new AruvenToken(initialOwner, receiver, supply);
        AruvenVault v = new AruvenVault(
            initialOwner, // deployer's governance holds admin
            address(t),
            riskMaxTradeBps,
            riskDailyLossBps,
            riskMinInterval
        );
        AruvenRevenueShareRouter revenueRouter = new AruvenRevenueShareRouter(
            address(v),
            flagshipVault,
            uint16(feeShareBps)
        );

        token = address(t);
        vault = address(v);
        revenueRouterForVault[vault] = address(revenueRouter);
        creatorForVault[vault] = msg.sender;
        hookGovernanceForVault[vault] = initialOwner;
        emit RevenueRouterCreated(vault, address(revenueRouter), feeShareBps);
        emit Launch(token, vault, msg.sender, feeShareBps, metaHash);
    }
    /// @notice Register the Uniswap v4 hook wired to this launch's immutable
    ///         revenue router. Fee-share activation is explicit and auditable.
    /// @dev The hook itself must be deployed at an AFTER_SWAP permission address
    ///      (low 14 bits == 0x40), normally via CREATE2 salt mining.
    function isRevenueShareActive(address vault) external view returns (bool) {
        return feeHookForVault[vault] != address(0);
    }

    function registerFeeHook(address vault, address poolManager, bytes32 salt, address hook) external {
        address router = revenueRouterForVault[vault];
        if (router == address(0)) revert UnknownVault();
        if (msg.sender != creatorForVault[vault]) revert NotLaunchCreator();
        if (feeHookForVault[vault] != address(0)) revert HookAlreadyRegistered();
        if (hook == address(0) || hook.code.length == 0) revert InvalidFeeHook();
        if ((uint160(hook) & 0x3fff) != 0x40) revert InvalidFeeHook();
        if (poolManager == address(0)) revert InvalidFeeHook();
        address expected = IAruvenFeeHookDeployer(hookDeployer).predictAddress(
            poolManager, router, hookGovernanceForVault[vault], salt
        );
        if (expected != hook) revert InvalidFeeHook();

        IAruvenFeeHookRegistration candidate = IAruvenFeeHookRegistration(hook);
        if (
            candidate.vault() != router ||
            candidate.hookGovernance() != hookGovernanceForVault[vault] ||
            candidate.poolManager() != poolManager
        ) revert InvalidFeeHook();

        Hooks.Permissions memory p = candidate.getHookPermissions();
        if (
            !p.afterSwap ||
            p.beforeInitialize || p.afterInitialize ||
            p.beforeAddLiquidity || p.afterAddLiquidity ||
            p.beforeRemoveLiquidity || p.afterRemoveLiquidity ||
            p.beforeSwap || p.beforeDonate || p.afterDonate ||
            p.beforeSwapReturnDelta || p.afterSwapReturnDelta ||
            p.afterAddLiquidityReturnDelta || p.afterRemoveLiquidityReturnDelta
        ) revert InvalidFeeHook();

        feeHookForVault[vault] = hook;
        emit RevenueShareActivated(vault, router, hook, AruvenRevenueShareRouter(router).feeShareBps());
    }

}
