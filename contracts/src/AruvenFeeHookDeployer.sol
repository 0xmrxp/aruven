// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {AruvenFeeHook} from "./AruvenFeeHook.sol";

/// @title AruvenFeeHookDeployer
/// @notice CREATE2 deployer for the official AFTER_SWAP-only AruvenFeeHook.
/// @dev The deployer is permissionless. A caller must mine a salt for which
///      the resulting hook address has the required Uniswap v4 permission bits.
///      The factory independently recomputes the CREATE2 address before it
///      accepts a hook registration.
contract AruvenFeeHookDeployer {
    function initCodeHash(address poolManager, address router, address governance)
        public
        pure
        returns (bytes32)
    {
        return keccak256(
            abi.encodePacked(
                type(AruvenFeeHook).creationCode,
                abi.encode(IPoolManager(poolManager), router, governance)
            )
        );
    }

    function predictAddress(address poolManager, address router, address governance, bytes32 salt)
        public
        view
        returns (address)
    {
        bytes32 codeHash = initCodeHash(poolManager, router, governance);
        return address(
            uint160(
                uint256(
                    keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, codeHash))
                )
            )
        );
    }

    function deploy(address poolManager, address router, address governance, bytes32 salt)
        external
        returns (address hook)
    {
        hook = address(
            new AruvenFeeHook{salt: salt}(IPoolManager(poolManager), router, governance)
        );
    }
}
