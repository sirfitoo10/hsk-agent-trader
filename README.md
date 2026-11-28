# Guarded Mean-Reversion Agent — HSK Chain Horizon, AI Agent Trading track

An autonomous trading agent on **HashKey Chain** whose strategy is fully stated below and
whose risk limits are **enforced by a smart contract**, not by the agent's own code: the
agent's key can only swap, only through its rails, and the owner can pause or revoke it
on-chain at any time.

## Strategy (exactly as implemented in `agent/trader.ts`)

**Mean reversion against a rolling TWAP.**

1. The agent polls the MiniAMM spot price of TKX (in HSKD) and keeps a rolling TWAP over
   its last `TWAP_WINDOW` observations (default 8 samples in tests; 30 samples at a 4 s
   poll ≈ a 2-minute window for live runs — a longer window keeps the reference slow, so
   genuine dislocations stay actionable for more than one trade).
2. When `|spot − TWAP| / TWAP ≥ DEVIATION_BPS` (default 150 bps = 1.5%), the move is
   treated as a temporary dislocation, and the agent trades **against** it:
   spot above TWAP → TKX is rich → **sell TKX**; spot below TWAP → TKX is cheap → **buy TKX**.
   Fixed `TRADE_SIZE` per trade (default 40). The agent never chases momentum.
3. Before sending, the agent re-reads every on-chain rail (paused, per-trade cap,
   remaining daily volume, cooldown) and clamps its size to what the rails allow.
   `minOut` is the AMM quote minus `SLIPPAGE_BPS` (default 1%), so if the market moved,
   the trade reverts instead of filling badly.
4. Every observation and decision is logged as one JSON line — price, TWAP, deviation,
   guard state, action, tx hash — so the whole loop can be replayed and audited.

## Execution logic

```
agent (off-chain, TypeScript/viem)
  read spot + TWAP → signal? → read rails → size clamp → minOut
        │ executeSwap(tokenIn, amountIn, minOut)
        ▼
AgentTrader (on-chain rails: max trade · daily volume cap · cooldown · pause/revoke)
        │ swapExactIn (re-checks everything at execution)
        ▼
MiniAMM (constant-product x·y=k, 0.3% fee, slippage guard)  →  TradeExecuted event
```

- **`MiniAMM`** — a minimal, auditable constant-product AMM (LP shares are its own
  ERC-20). It gives the agent a real on-chain market on HashKey testnet: prices are
  public reserve states and every trade is a public transaction. (If HSKSwap exposes a
  usable testnet deployment, the trader can be pointed at it instead; the rails and the
  agent do not change.)
- **`AgentTrader`** — holds the trading funds. Only the owner can fund/withdraw, set the
  agent, change the rails, pause, or revoke. The agent address can call exactly one
  function. Each `TradeExecuted` event records the pre-trade spot price, so judges can
  verify the agent traded *because* the stated signal fired.
- **`TestToken`** — mintable testnet-only tokens (TKX / HSKD) used to seed the market.

## Local rehearsal (what was run, and what it proved)

```bash
forge install OpenZeppelin/openzeppelin-contracts@v5.1.0 foundry-rs/forge-std@v1.9.6
                                             # dependencies (lib/ is not committed)
forge test                                   # 13/13: AMM math, fee, slippage, every rail
anvil --hardfork shanghai --port 8545        # local chain
AGENT_ADDRESS=<agent> forge script script/Deploy.s.sol --broadcast …   # seed 10,000/10,000
# a second account dumps 800 TKX (price shock: spot 1.0000 → 0.8575)
npx tsx agent/trader.ts                      # agent reacts on its own
```

Observed, and verified on-chain afterwards: at deviation **1269 bps** the agent bought
TKX with 40 HSKD (tx `0x09448d…f427c`), receiving exactly the quoted 46.306 TKX; the
trader's balances moved 1,000 → 960 HSKD and 1,000 → 1,046.306 TKX; `volumeToday` read
40; the cooldown rail then **blocked** three further attempts while the deviation was
still above threshold; as the TWAP converged, the agent returned to `hold`. A trade
above the per-trade cap, a trade by a non-agent key, a trade while paused, and a trade
after revocation all revert — each is covered by a unit test.

## Deploy to HashKey Chain testnet (chain 133)

```bash
# fund a TEST-ONLY deployer wallet with tHSK from the HashKey testnet faucet
# (https://faucet.hskchain.net/faucet — the RPC root https://testnet.hsk.xyz is the
# endpoint; the /rpc path does not exist)
AGENT_ADDRESS=<agent address> forge script script/Deploy.s.sol \
  --rpc-url hsk --broadcast --account <deployer keystore>
# then run the agent with RPC_URL / CHAIN_ID=133 and the deployed addresses (see agent/)
```

**Deployment (HashKey testnet, chain 133)** — deployed 2026-11-28 from deployer
`0xc3Cfa7997690571B31eB1d51917Ad8143557b1Ce`, agent `0x744aCcFDdd7Ab1CF5231653C4cf59a8D43fAfF5d`.
Explorer: https://testnet-explorer.hskchain.net

- TKX (Token X): [0xe522faFCCD2168E144f8902c67eD5642157972c7](https://testnet-explorer.hskchain.net/address/0xe522faFCCD2168E144f8902c67eD5642157972c7)
- HSKD (HashKey Dollar): [0x8A6ab05E76135aA13369a562E6db6A7FeAc2ad07](https://testnet-explorer.hskchain.net/address/0x8A6ab05E76135aA13369a562E6db6A7FeAc2ad07)
- MiniAMM: [0xf11f530a30Ca272b633716288D7bE8332F069e98](https://testnet-explorer.hskchain.net/address/0xf11f530a30Ca272b633716288D7bE8332F069e98) — seeded 10,000 TKX / 10,000 HSKD
- AgentTrader: [0x867Ee6C2D2B1C165B2727556cD69222d38d16001](https://testnet-explorer.hskchain.net/address/0x867Ee6C2D2B1C165B2727556cD69222d38d16001) — funded 1,000 TKX + 1,000 HSKD; rails: 50 max trade / 500 daily cap / 60 s cooldown

**Live agent trade on testnet (2026-11-28):** the deployer sold 800 TKX into the pool
([dump tx](https://testnet-explorer.hskchain.net/tx/0x6e6b6314dbf2c8d77e0d3f027939e50cc427e3cb6e243718fe9b9e0ee188c3d2)),
pushing spot to 0.8575 against the agent's rolling TWAP of 0.9822 (deviation 1,269 bps).
The agent bought the dip within its rails — 40 HSKD → 46.306 TKX
([agent trade tx](https://testnet-explorer.hskchain.net/tx/0x142dfa6e3fe19c14fcea5d6245fd7dbe2169dede550379fc46135eb10f9f3bd4)) —
then correctly held while the cooldown blocked further ticks and the TWAP converged.
AgentTrader balances after: 1,046.306 TKX / 960 HSKD.

## Why this design

Hackathon trading agents usually hand a private key to a script and hope. This one
separates *deciding* (off-chain strategy, fully logged) from *being able to act*
(on-chain rails the strategy cannot exceed). The worst day this agent can have is
bounded by three numbers the owner chose — max trade, daily volume, and the pause
switch — and every action it ever took is replayable from its own logs and events.

## Stack & license

Solidity 0.8.24 · Foundry · OpenZeppelin Contracts · TypeScript + viem. Written for this
hackathon during the event window; MIT (see LICENSE). Test tokens and test wallets only —
no real funds are used anywhere in this project.
