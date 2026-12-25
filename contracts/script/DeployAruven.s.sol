// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {AruvenToken} from "../src/AruvenToken.sol";
import {AruvenVault} from "../src/AruvenVault.sol";
import {AruvenGovernor} from "../src/AruvenGovernor.sol";
import {AruvenFactory} from "../src/AruvenFactory.sol";
import {AruvenFeeHookDeployer} from "../src/AruvenFeeHookDeployer.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

/// @title DeployAruven
/// @notice Full flagship deployment: timelock -> token -> vault -> governor -> factory.
/// @dev Run against the intended chain with explicit environment configuration:
///        EXPECTED_CHAIN_ID=46630 LAUNCH_RECEIVER=0x... AGENT_ADDRESS=0x... \
///        BURNER_ADDRESS=0x... PRIVATE_KEY=... forge script script/DeployAruven.s.sol \
///          --rpc-url $RH_TESTNET_RPC --broadcast --verify -vvv
///      The deployer is removed from DEFAULT_ADMIN_ROLE before the broadcast ends.
///      The timelock retains its self-admin role; Governor is proposer/canceller and
///      the executor role remains open.
contract DeployAruven is Script {
    // Launch parameters (tune before broadcast)
    uint256 constant INITIAL_SUPPLY = 1_000_000_000e18; // full 1B into fair launch receiver
    uint48 constant TIMELOCK_DELAY = 48 hours;
    uint256 constant MAX_TRADE_BPS = 500; // 5% of token balance per trade
    uint256 constant EPOCH_LOSS_BPS = 200; // 2% loss cap from epoch NAV anchor
    uint256 constant MIN_INTERVAL = 3600; // 1h between agent trades
    uint256 constant FACTORY_MIN_SHARE_BPS = 1_000; // 10% minimum revenue share

    function run() external returns (AruvenToken token, AruvenVault vault, AruvenGovernor governor, AruvenFactory factory) {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        uint256 expectedChainId = vm.envUint("EXPECTED_CHAIN_ID");
        address launchReceiver = vm.envAddress("LAUNCH_RECEIVER");
        address agentAddress = vm.envAddress("AGENT_ADDRESS");
        address burnerAddress = vm.envAddress("BURNER_ADDRESS");
        require(expectedChainId != 0 && block.chainid == expectedChainId, "Unexpected chain ID");
        require(launchReceiver != address(0), "Zero launch receiver");
        require(agentAddress != address(0) && burnerAddress != address(0), "Zero operational role address");
        require(agentAddress != deployer && burnerAddress != deployer, "Separate deployer and operators");

        vm.startBroadcast(pk);

        // 1. Timelock: no proposers yet (governor gets it), executor OPEN, timelock self-admin
        address[] memory noProposers = new address[](0);
        address[] memory openExec = new address[](1);
        openExec[0] = address(0);
        TimelockController timelock = new TimelockController(TIMELOCK_DELAY, noProposers, openExec, deployer);

        // 2. Token: owner = timelock, full supply to the fair-launch receiver
        token = new AruvenToken(address(timelock), launchReceiver, INITIAL_SUPPLY);

        // 3. Vault: admin = timelock
        vault = new AruvenVault(address(timelock), address(token), MAX_TRADE_BPS, EPOCH_LOSS_BPS, MIN_INTERVAL);

        // 4. Governor: proposals drive the timelock
        governor = new AruvenGovernor(token, timelock);

        // 5. Factory: third-party launches route >=10% to this vault
        AruvenFeeHookDeployer hookDeployer = new AruvenFeeHookDeployer();
        factory = new AruvenFactory(address(timelock), address(vault), FACTORY_MIN_SHARE_BPS, address(hookDeployer));

        // 6. Wire the operational roles on the timelock. AruvenVault checks these
        //    roles against its immutable admin (the timelock), not against itself.
        timelock.grantRole(timelock.PROPOSER_ROLE(), address(governor));
        timelock.grantRole(timelock.CANCELLER_ROLE(), address(governor));
        timelock.grantRole(vault.AGENT_ROLE(), agentAddress);
        timelock.grantRole(vault.BURNER_ROLE(), burnerAddress);

        // 7. Remove the deployer from the admin set immediately. Timelock retains
        //    DEFAULT_ADMIN_ROLE for itself, so future role changes require governance.
        timelock.revokeRole(bytes32(0), deployer);

        vm.stopBroadcast();

        console2.log("Timelock:  ", address(timelock));
        console2.log("Token:     ", address(token));
        console2.log("Vault:     ", address(vault));
        console2.log("Governor:  ", address(governor));
        console2.log("Factory:   ", address(factory));
        console2.log("Hook deployer: ", address(hookDeployer));
    }
}
