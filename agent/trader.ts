/**
 * Guarded mean-reversion trading agent for HashKey Chain (HSK Track 1).
 *
 * STRATEGY (stated for the judges, exactly as implemented):
 *  - The agent observes the MiniAMM spot price of TKX in HSKD and maintains a rolling
 *    TWAP over its own observation window (TWAP_WINDOW samples).
 *  - When the spot deviates from the TWAP by more than DEVIATION_BPS, the dislocation
 *    is treated as temporary: the agent trades AGAINST it — selling TKX into strength
 *    (spot above TWAP) or buying TKX into weakness (spot below TWAP) — with a fixed
 *    TRADE_SIZE, expecting the price to revert toward the TWAP. It never chases momentum.
 *  - Every candidate trade is checked against the on-chain rails in AgentTrader
 *    (paused? per-trade cap? remaining daily volume? cooldown?) before it is sent, and
 *    the contract re-checks them at execution. minOut is the AMM quote minus
 *    SLIPPAGE_BPS, so a moved market rejects the trade instead of filling badly.
 *  - Every observation and decision is logged as one JSON line (stdout): judges can
 *    replay the whole loop — price, TWAP, deviation, guard state, action, tx hash.
 *
 * EXECUTION LOGIC: agent key → AgentTrader.executeSwap → MiniAMM.swapExactIn.
 * The agent key holds no funds and cannot withdraw; the owner can pause or revoke it
 * on-chain at any time.
 *
 * Env: RPC_URL, CHAIN_ID, AGENT_PRIVATE_KEY, AMM_ADDRESS, TRADER_ADDRESS,
 *      TOKEN_A, TOKEN_B, POLL_MS (default 4000), TWAP_WINDOW (default 8),
 *      DEVIATION_BPS (default 150 = 1.5%), TRADE_SIZE (base units, default 40e18),
 *      SLIPPAGE_BPS (default 100 = 1%), MAX_TICKS (default 0 = run forever).
 */
import {
  createPublicClient,
  createWalletClient,
  http,
  formatUnits,
  type Address,
  type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";

function required(name: string): string {
  const v = process.env[name];
  if (!v) throw new Error(`missing env ${name}`);
  return v;
}

const RPC_URL = process.env.RPC_URL ?? "http://127.0.0.1:8545";
const CHAIN_ID = Number(process.env.CHAIN_ID ?? 31337);
const AMM = required("AMM_ADDRESS") as Address;
const TRADER = required("TRADER_ADDRESS") as Address;
const TOKEN_A = required("TOKEN_A") as Address;
const TOKEN_B = required("TOKEN_B") as Address;
const POLL_MS = Number(process.env.POLL_MS ?? 4000);
const TWAP_WINDOW = Number(process.env.TWAP_WINDOW ?? 8);
const DEVIATION_BPS = BigInt(process.env.DEVIATION_BPS ?? 150);
const TRADE_SIZE = BigInt(process.env.TRADE_SIZE ?? "40000000000000000000");
const SLIPPAGE_BPS = BigInt(process.env.SLIPPAGE_BPS ?? 100);
const MAX_TICKS = Number(process.env.MAX_TICKS ?? 0);

const ammAbi = [
  { type: "function", name: "getReserves", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }, { type: "uint256" }] },
  { type: "function", name: "spotPriceAinB", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
] as const;
const traderAbi = [
  { type: "function", name: "paused", stateMutability: "view", inputs: [], outputs: [{ type: "bool" }] },
  { type: "function", name: "maxTradeAmount", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "dailyVolumeCap", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "volumeToday", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "lastTradeAt", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "minIntervalSeconds", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "executeSwap", stateMutability: "nonpayable", inputs: [
    { name: "tokenIn", type: "address" }, { name: "amountIn", type: "uint256" }, { name: "minOut", type: "uint256" }],
    outputs: [{ type: "uint256" }] },
] as const;

const chain = { id: CHAIN_ID, name: "hsk-agent", nativeCurrency: { name: "t", symbol: "t", decimals: 18 }, rpcUrls: { default: { http: [RPC_URL] } } } as const;
const pub = createPublicClient({ chain, transport: http(RPC_URL) });
const account = privateKeyToAccount(required("AGENT_PRIVATE_KEY") as Hex);
const wallet = createWalletClient({ account, chain, transport: http(RPC_URL) });

function log(obj: Record<string, unknown>) {
  console.log(JSON.stringify({ t: new Date().toISOString(), ...obj }));
}

/** AMM quote for an exact input, mirroring MiniAMM's math (0.3% fee). */
function quoteOut(amountIn: bigint, reserveIn: bigint, reserveOut: bigint): bigint {
  const afterFee = amountIn - (amountIn * 30n) / 10_000n;
  return (afterFee * reserveOut) / (reserveIn + afterFee);
}

const samples: bigint[] = [];
let ticks = 0;

async function tick(): Promise<void> {
  ticks++;
  const spot = await pub.readContract({ address: AMM, abi: ammAbi, functionName: "spotPriceAinB" });
  samples.push(spot);
  if (samples.length > TWAP_WINDOW) samples.shift();
  const twap = samples.reduce((a, b) => a + b, 0n) / BigInt(samples.length);
  const deviationBps = twap === 0n ? 0n : ((spot > twap ? spot - twap : twap - spot) * 10_000n) / twap;
  const base = { tick: ticks, spot: formatUnits(spot, 18), twap: formatUnits(twap, 18), deviationBps: deviationBps.toString() };

  if (samples.length < TWAP_WINDOW) return log({ ...base, action: "warmup" });
  if (deviationBps < DEVIATION_BPS) return log({ ...base, action: "hold", reason: "deviation below threshold" });

  // Dislocation: trade against it. Spot above TWAP → TKX is rich → sell TKX (A in).
  // Spot below TWAP → TKX is cheap → buy TKX (B in).
  const sellA = spot > twap;
  const tokenIn = sellA ? TOKEN_A : TOKEN_B;

  const [paused, maxTrade, dailyCap, volume, lastTradeAt, minInterval, reserves] = await Promise.all([
    pub.readContract({ address: TRADER, abi: traderAbi, functionName: "paused" }),
    pub.readContract({ address: TRADER, abi: traderAbi, functionName: "maxTradeAmount" }),
    pub.readContract({ address: TRADER, abi: traderAbi, functionName: "dailyVolumeCap" }),
    pub.readContract({ address: TRADER, abi: traderAbi, functionName: "volumeToday" }),
    pub.readContract({ address: TRADER, abi: traderAbi, functionName: "lastTradeAt" }),
    pub.readContract({ address: TRADER, abi: traderAbi, functionName: "minIntervalSeconds" }),
    pub.readContract({ address: AMM, abi: ammAbi, functionName: "getReserves" }),
  ]);
  if (paused) return log({ ...base, action: "blocked", reason: "trader paused" });
  const now = BigInt(Math.floor(Date.now() / 1000));
  if (lastTradeAt !== 0n && now < lastTradeAt + minInterval)
    return log({ ...base, action: "blocked", reason: "cooldown" });

  let size = TRADE_SIZE;
  if (size > maxTrade) size = maxTrade;
  if (volume + size > dailyCap) size = dailyCap - volume;
  if (size <= 0n) return log({ ...base, action: "blocked", reason: "daily volume exhausted" });

  const [reserveA, reserveB] = reserves;
  const expected = quoteOut(size, sellA ? reserveA : reserveB, sellA ? reserveB : reserveA);
  const minOut = expected - (expected * SLIPPAGE_BPS) / 10_000n;

  const hash = await wallet.writeContract({
    address: TRADER, abi: traderAbi, functionName: "executeSwap", args: [tokenIn, size, minOut],
  });
  const receipt = await pub.waitForTransactionReceipt({ hash });
  log({
    ...base, action: sellA ? "sell-tkx" : "buy-tkx", size: size.toString(),
    expectedOut: expected.toString(), minOut: minOut.toString(),
    tx: hash, status: receipt.status,
  });
}

log({ agent: account.address, amm: AMM, trader: TRADER, strategy: "mean-reversion vs rolling TWAP", deviationBps: DEVIATION_BPS.toString() });
for (;;) {
  try { await tick(); } catch (e) { log({ action: "error", error: e instanceof Error ? e.message : String(e) }); }
  if (MAX_TICKS > 0 && ticks >= MAX_TICKS) break;
  await new Promise((r) => setTimeout(r, POLL_MS));
}
