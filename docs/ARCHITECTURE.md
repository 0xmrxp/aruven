# ARUVEN Architecture

Complete system breakdown: contracts, agent, backend, frontend, and the economics.

## 1. System overview

```
┌────────────────────────────── Robinhood Chain (testnet chainId 46630) ─────────────────────────────┐
│                                                                                           │
│   Uniswap v4 PoolManager                                                                 │
│   ├── Pool: $ARUVEN / $NVDA-token   ── AruvenFeeHook                                      │
│   └── Pool: $ARUVEN / $USDG         ── AruvenFeeHook                                      │
│         │ swap fees                                                                       │
│         ▼                                                                                 │
│   AruvenRevenueShareRouter ── immutable split ── local vault + flagship treasury         │
│         │                                                                                 │
│         ▼                                                                                 │
│   AruvenVault  ── holds: NVDA-token, USDG, $ARUVEN, ETH                                   │
│   │   • receives protocol fees from the hook                                              │
│   │   • only the Agent executor may swap from it (whitelisted strategy address)           │
│   │   • withdrawals only via TimelockController (48h) after Governor approval             │
│   │   • proof-of-reserve view functions: holdings(), nav(), feeInflow(), pnl()            │
│   │                                                                                       │
│   Governor (OZ Governor)  ── voting token: $ARUVEN                                       │
│   TimelockController      ── proposer: Governor, executor: open                           │
│                                                                                           │
└───────────────────────────────────────────────────────────────────────────────────────────┘
         ▲ RPC reads                          ▲ signed txs (agent wallet)
         │                                     │
┌────────┴──────────┐              ┌───────────┴──────────────┐
│  aruven-backend   │              │  aruven-agent            │
│  • RPC indexer    │◄─── events ──│  • ARUVEN pipeline      │
│  • vault state    │   journal    │  • risk-gated executor   │
│  • REST/GraphQL   │              │  • journal publisher     │
│  • burn scheduler │              └──────────────────────────┘
└────────┬──────────┘
         │ REST
┌────────┴──────────┐
│  aruven-frontend  │
│  • proof-of-reserve dashboard (holdings, NAV, PnL, fee inflow)
│  • live agent journal (every decision, every trade)
│  • governance UI (proposals, votes)
│  • buy $ARUVEN (embedded Uniswap swap)
└───────────────────┘
```

## 2. Contracts (Foundry, Solidity 0.8.x)

| Contract | Purpose | Key design decisions |
|---|---|---|
| `AruvenToken` | ERC-20, capped supply 1B, burnable | Standard OZ `ERC20Burnable` + `ERC20Capped` — no owner functions that mint. Ownership renounced post-launch. |
| `AruvenHook` | Uniswap v4 hook on both pools | `afterSwap` → takes protocol fee (bps, governance-settable, capped at e.g. 300bps) → routes to vault. Also exposes `lastFeeEvent()` for indexing. |
| `AruvenVault` | Treasury + strategy host | Holds strategy assets. `executeSwap` requires a timelock-approved router, token allowlist, fresh USD feeds for ERC-20 and native ETH holdings, per-trade cap, cooldown, and oracle-valued epoch loss cap. |\n| `AruvenRevenueShareRouter` | Immutable fee split | Splits fees between the local vault and flagship treasury. The third-party hook must use this router as its immutable fee recipient. |\n| `AruvenFeeHookDeployer` | CREATE2 hook deployment | Mines/deploys the official AFTER_SWAP hook; the factory recomputes the CREATE2 address and checks router/governance wiring before marking the share active. |
| `Governor + Timelock` | OZ GovernorVotes + TimelockController | Proposal threshold ~0.4% supply, voting period 3 days, quorum 5%, timelock 48h. |

**What we explicitly do NOT do** (lessons from auditing the $AI pattern):
- No "creator fee" pass-through to an opaque receiver (80/20 splits you can't verify).
- No claimed burns without on-chain events; burn count is `totalSupply()` delta, nothing else.
- No admin multisig with token control. Governance is the only privileged path.

## 3. Agent (the "autonomous trader")

The autonomous trader pipeline, built for Robinhood Chain testnet (chainId 46630):

1. **Screen** — liquidity, volume, spread, volatility of the vault's tradable pairs.
2. **Score** — strategy ranking from journal history + on-chain pool state.
3. **Strategy** — mean-reversion / momentum on $ARUVEN pairs, delta-neutral USDG parking.
4. **Risk gate** — hard limits enforced both in agent code AND in the vault contract (max position %, epoch-anchored loss cap, drawdown halt).
5. **LLM review** — final sanity check on each proposed trade (model call with structured output; the review is journaled).
6. **Execute** — swap from vault via `executeSwap`, slippage-bounded.
7. **Journal** — append every decision + tx hash to the public journal (signed, hash-chained; the head hash is checkpointed on-chain each epoch).

**Security posture:** the agent wallet can only call `vault.executeSwap` through a governance-approved router and whitelisted tokens. The vault computes NAV from configured, fresh USD feeds for ERC-20 and native ETH holdings after each swap and rejects trades that exceed the epoch loss budget. The loss budget is measured from `epochAnchorNav`; it is not a rolling 24-hour limit and changes only when governance rolls an epoch. Oracle selection and router approval remain explicit governance trust assumptions.

## 4. Backend

- **Indexer**: subscribes to `TradeExecuted`, hook fee events, `Transfer` of vault assets; maintains the canonical state that the frontend reads. Written so that a skeptical third party can re-derive every number from raw logs (public `verify` endpoint).
- **API**: single small service (FastAPI or Node) exposing `/vault`, `/journal`, `/proposals`, `/verify`.
- **Burn scheduler**: EIP-712-signed batch burn of the $ARUVEN half of fees, executed on a fixed epoch, only from the vault's own balance — the "supply shrinks" leg is a script anyone can audit and re-run.
- **Ops**: runs on the user's VPS (outside the $15 budget); Docker compose; public status page.

## 5. Frontend

Next.js app, single purpose: **prove, then sell**.

- Hero: live vault NAV + "verify on-chain" link (deep-link to Blockscout per holding).
- The agent journal rendered as a live feed: every screen/score/decision/trade with tx links.
- PnL chart of the vault vs. buy-and-hold-NVDA benchmark. This is the core trust artifact: the agent must justify its existence vs. doing nothing.
- Governance tab, swap embed, FAQ written in plain Indonesian + English.

## 6. Tokenomics & buyer value

- **Supply**: 1,000,000,000 $ARUVEN, fixed. ~100% into fair launch (bonding-curve style via a Doppler-like flow or programmable.market custom launch) — no team tranche, no investor tranche.
- **Fee flow**: buy fees → vault (denominated in the pair asset); sell fees → 50% vault / 50% burned. All splits are hook-enforced and event-visible, not landing-page claims.
- **Value accrual**: vault NAV per holder is not a claim (no redemption) — that's disclosed plainly. The claim is: burns reduce supply while volume fills the vault, and the agent is contractually bound (by vault code) to trade only within risk limits. ARUVEN sells the *verified agent + growing treasury* narrative, honestly.
- **What attracts buyers**:
  1. **Verifiability as a differentiator** — in a chain full of unverifyable "vault" tokens, being the one project where every number is a read call is the moat.
  2. **Real agent, open source** — the Robinhood Agentic Trading narrative with actual shipped code.
  3. **Anti-meme discipline** — the audience burned by $AI-style projects is the target market.

## 7. SaaS / revenue layer (beyond the token)

- **ARUVEN-as-a-service**: the vault + hook + agent stack, deployed by third parties through the **AruvenFactory** — never by hand-copying source. See §7a for how the revenue share is enforced.
- **Journal/proof API**: read endpoints free; alerting + analytics as a paid tier for traders and terminals (Dexscreener-style integration).

### 7a. Revenue enforcement model

Open-source code cannot force anyone to pay. Enforcement comes from WHERE the fee split lives, in four layers:

| Layer | Mechanism | Strength |
|---|---|---|
| Agent/backend code | fee routing in Python | none — deletable in a fork. Never the primary path. |
| Hand-deployed contracts | copy source, change treasury address | weak — immutability locks a deployed instance, not the fork. |
| **AruvenFactory + RevenueShareRouter (primary)** | factory deploys an immutable router with fixed local/flagship destinations and BPS. The third-party `AruvenFeeHook` must be deployed with that router as its immutable fee recipient and registered through `registerFeeHook`; `isRevenueShareActive(vault)` remains false until registration. The share is not active before this wiring | strong after hook wiring — router callers cannot alter the split or destinations. |
| Non-technical (support) | Source-available license (Uniswap-BSL-style: free use, commercial = pay), "ARUVEN-powered" badge, indexer/dashboard integration only for factory launches, cluster liquidity & shared agent infra | soft moat — serious teams comply for clean legal/listing posture and visibility. |

Honest limits: nothing stops a from-scratch clone signing "ARUVEN-style" (as pump.fun clones prove). What we retain: the name, the audited code, the dashboard, and the easiest on-ramp.

### 7b. Deployments directory (frontend)

Every launch through the factory is indexed and listed on the ARUVEN frontend:

- Auto-discovery: `Launch(token, vault, creator, feeShareBps, metaHash)` and `RevenueRouterCreated(vault, router, feeShareBps)` events from the factory → indexer → public directory.
- Per-deployment page: token name/symbol/CA, vault CA + live holdings/NAV, hook fee config, agent journal feed (same components as the main $ARUVEN dashboard), PnL vs benchmark, creator links.
- Verified badge only for factory launches; forks/clones are not indexed — this is the visibility moat in §7a.
- API: `/deployments` on the public API for terminals and other apps to consume.


## 8. $15 budget breakdown

| Item | Cost | Note |
|---|---|---|
| Domain (aruven.xyz / .com) | ~$2–12/yr | .xyz first choice; .com if available cheap |
| Deployment gas (token, vault, hook, governor, pools) | ~$5–8 | Robinhood Chain gas is ETH-denominated but cheap (gas price ~$0.01/tx observed) |
| Initial liquidity | ~$0 from budget | seed from launch proceeds, not the $15 |
| VPS | $0 | already owned |
| Headroom | remainder | for a second domain or extra gas if mainnet gas spikes |

The historical $15 estimate is not a deployment guarantee; verify current gas, RPC, verification, liquidity, and operational costs before deployment. The real cost is dev time; that's the founder's equity.
