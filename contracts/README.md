# contracts

Foundry project: the full ARUVEN contract suite.

## Layout

| Contract | Purpose |
|---|---|
| `src/AruvenToken.sol` | ERC-20 (burnable, permit, votes) with a hard 1B cap and a permanent mint-disable switch |
| `src/AruvenVault.sol` | Treasury + strategy host: fee intake, approved-router swaps, oracle-valued NAV and contract-enforced epoch loss cap |
| `src/AruvenHook.sol` / `src/AruvenFeeHook.sol` | Uniswap v4 hook: takes a per-pool protocol fee and transfers it to its immutable fee recipient |
| `src/AruvenGovernor.sol` | OZ Governor (CountingSimple + Votes + 5% quorum + TimelockControl): the only privileged path |
| `src/AruvenFactory.sol` | Deploys third-party token/vault stacks and an immutable fee-split router |\n| `src/AruvenRevenueShareRouter.sol` | Splits received fees between the local vault and flagship treasury using immutable destinations and BPS |\n| `src/AruvenFeeHookDeployer.sol` | CREATE2 deployer that produces the official v4 hook at an AFTER_SWAP-permission address |
| `script/DeployAruven.s.sol` | Full flagship deployment (timelock → token → vault → governor → factory) |

## Build & test

```
forge build
forge test -vvv
```

## Security model (summary)

- The executor wallet receives only `AGENT_ROLE` through the timelock. `executeSwap` requires a governance-approved router and strategy-token allowlisting.
- The 2%-of-NAV epoch loss cap is calculated on-chain from configured USD price feeds and live token balances, including native ETH whenever the vault holds it. A native ETH balance without a configured fresh feed causes NAV reads and trading to fail closed. The agent cannot skip or self-report the loss check. Trading remains disabled until governance configures all required feeds and rolls the first epoch.
- Per-trade size and cooldown remain contract-enforced. Slippage protection is checked against the actual token balance delta.
- Withdrawals and parameter changes remain behind Governor → 48h Timelock.
- Hook fees are capped at 300 bps. For third-party launches, the hook must use the factory-created `AruvenRevenueShareRouter` as its immutable fee recipient; anyone can trigger distribution, but the destinations and split cannot be changed.
- `rescue()` cannot touch strategy tokens or $ARUVEN.

### Required governance configuration before enabling an agent

1. Register each strategy token with `setStrategyToken(token, true)`.
2. Set a trusted Chainlink-compatible USD feed and max age for every strategy token with `setPriceFeed(token, feed, maxAge)`.
3. Approve the exact router address with `setRouter(router, true)`.
4. If the vault may hold native ETH, configure its USD feed with `setNativePriceFeed(feed, maxAge)`.
5. Seed the vault, then call `rollEpoch(journalHead)` through the timelock to establish the oracle-valued NAV anchor.
6. Grant operational roles through the timelock; the deployment script now requires explicit agent and burner addresses and removes the deployer from TimelockController admin before completion.

Do not approve arbitrary routers. A price feed is a trust assumption: use the correct quote denomination, decimals, heartbeat, and network deployment.

## Deployment script requirements

`DeployAruven.s.sol` now requires `EXPECTED_CHAIN_ID`, `LAUNCH_RECEIVER`, `AGENT_ADDRESS`, `BURNER_ADDRESS`, and `PRIVATE_KEY`. The script checks the connected chain, rejects zero operational addresses, grants agent/burner roles on the timelock, and revokes the deployer's `DEFAULT_ADMIN_ROLE` before stopping the broadcast. Keep the deployer key offline after deployment; subsequent privileged changes must flow through Governor → Timelock.

## Not yet done (Phase 1 backlog)

- [ ] Uniswap v4 PoolManager integration test (hook fee on a real pool) — requires deploying a PoolManager in tests
- [ ] Testnet deployment on Robinhood Chain (chainId 46630) + Blockscout verification
- [ ] External audit
