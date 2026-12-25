// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AruvenVault} from "./AruvenVault.sol";

/// @title AruvenRevenueShareRouter
/// @notice Splits fee tokens received from an AruvenHook between the local
///         strategy vault and the flagship ARUVEN treasury.
/// @dev The hook must be deployed with this router as its immutable fee
///      recipient. Anyone may trigger distribution; destinations and the
///      split are immutable, so the caller cannot redirect or change fees.
contract AruvenRevenueShareRouter is ReentrancyGuard {
    using SafeERC20 for IERC20;

    AruvenVault public immutable localVault;
    AruvenVault public immutable flagshipVault;
    uint16 public immutable feeShareBps;

    error ZeroAddress();
    error InvalidShare();
    error BadAmount();

    event RevenueDistributed(
        address indexed token,
        uint256 totalAmount,
        uint256 flagshipAmount,
        uint256 localAmount
    );

    constructor(address localVault_, address flagshipVault_, uint16 feeShareBps_) {
        if (localVault_ == address(0) || flagshipVault_ == address(0)) revert ZeroAddress();
        if (localVault_ == flagshipVault_ || feeShareBps_ > 2_000) revert InvalidShare();
        localVault = AruvenVault(localVault_);
        flagshipVault = AruvenVault(flagshipVault_);
        feeShareBps = feeShareBps_;
    }

    /// @notice Accept native ETH protocol fees from the official hook.
    function onNativeFeeReceived() external payable {
        if (msg.value == 0) revert BadAmount();
    }

    /// @notice Permissionlessly split accumulated native ETH fees.
    function distributeNative(uint256 amount) external nonReentrant {
        if (amount == 0 || amount > address(this).balance) revert BadAmount();
        uint256 flagshipAmount = Math.mulDiv(amount, feeShareBps, 10_000);
        uint256 localAmount = amount - flagshipAmount;

        if (localAmount != 0) localVault.onNativeFeeReceived{value: localAmount}();
        if (flagshipAmount != 0) flagshipVault.onNativeFeeReceived{value: flagshipAmount}();

        emit RevenueDistributed(address(0), amount, flagshipAmount, localAmount);
    }

    function distribute(address token, uint256 amount) external nonReentrant {
        if (token == address(0) || amount == 0 || amount > IERC20(token).balanceOf(address(this))) {
            revert BadAmount();
        }

        uint256 flagshipAmount = Math.mulDiv(amount, feeShareBps, 10_000);
        uint256 localAmount = amount - flagshipAmount;

        if (localAmount != 0) {
            IERC20(token).forceApprove(address(localVault), localAmount);
            localVault.onFeeReceived(token, localAmount);
            IERC20(token).forceApprove(address(localVault), 0);
        }
        if (flagshipAmount != 0) {
            IERC20(token).forceApprove(address(flagshipVault), flagshipAmount);
            flagshipVault.onFeeReceived(token, flagshipAmount);
            IERC20(token).forceApprove(address(flagshipVault), 0);
        }

        emit RevenueDistributed(token, amount, flagshipAmount, localAmount);
    }
}
