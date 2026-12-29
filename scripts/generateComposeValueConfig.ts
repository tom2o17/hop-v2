/**
 * generateComposeValueConfig.ts
 *
 * Generates the ComposeValueConfig (multiplier, maxValue) for HopV201.setComposeValueConfigBatch() on every
 * RemoteHop, so that a remote to remote send with compose value pays at the source what the Fraxtal hub spends
 * on that value on the second leg.
 *
 * The source hop charges the value at its own LZ executor's rate, in its own gas token. The hub pays it at the
 * Fraxtal executor's rate, in FRAX. The two differ per lane, because LZ sets the executor multiplier per
 * (source, destination) and refreshes each price ratio on its own schedule:
 *
 *   market_ratio   = hubValueFee(dst) * FRAXUSD / (srcValueFee(dst) * SRCUSD)      at market prices
 *   executor_ratio = hubExecutorMultiplier(dst) / srcExecutorMultiplier(dst)
 *   multiplier     = ceil( 10_000 * max(market_ratio, executor_ratio) * (1 + marginBps / 10_000) )
 *
 * executor_ratio is where the lane settles once both price feeds are up to date. Taking the higher of the two
 * keeps a lane covered when one of the feeds is stale at the moment the script runs.
 *
 * The value fee is what Executor.getFee() charges with the value minus what it charges without it, so gas is not
 * part of the ratio. The LZ treasury fee is included on both sides. The hop fee is not, and adds to the margin.
 *
 *   maxValue = min( capUsd / DSTUSD, source executor native cap, Fraxtal executor native cap )
 *
 * rounded down to two significant digits. A lane is skipped, and so refuses value, when either executor cannot
 * price it, when either native cap is zero, or when a market price is missing.
 *
 * Executor quotes are read on-chain and market prices from DefiLlama at runtime. Re-run when LZ pricing or the
 * FRAX price moves.
 *
 * Usage:
 *   npm run generate:compose-value-config -- [options]
 *     --margin-bps <n>   margin on top of the ratio (default 2000 = +20%)
 *     --cap-usd <n>      maxValue in USD (default 10)
 *     --chains <a,b,c>   only generate for these source chains (default: all)
 *     --out <dir>        output directory (default out/composeValueConfig)
 *
 *   RPC override per chain: RPC_ETHEREUM=..., RPC_HYPEREVM=..., etc.
 *
 * Output:
 *   <out>/summary.csv    full (source, dst) table with both ratios, multipliers and caps
 *   <out>/<chain>.json   eids[], ComposeValueConfig[] and calldata for setComposeValueConfigBatch()
 */

import * as fs from "fs/promises";
import path from "path";

const BPS = 10_000;

const FRAXTAL_HOP = "0x00000000e18aFc20Afe54d4B2C8688bB60c06B36";
const REMOTE_HOP = "0x0000006D38568b00B457580b734e0076C62de659";

/// Compose gas and message length HopV201 quotes with for one byte of data and a value
const DST_GAS = 400_000n;
const MSG_LENGTH = 393n;
/// Default executor options used by HopV201.quoteHop(): lzReceive with 300_000 gas
const LZ_RECEIVE_OPTION = "01001101000000000000000000000000000493e0";

interface Chain {
  name: string;
  eid: number;
  /** DefiLlama id of the native gas token */
  price: string;
  rpcs: string[];
}

const ETH = "coingecko:ethereum";

const FRAXTAL: Chain = {
  name: "Fraxtal",
  eid: 30_255,
  price: "coingecko:frax-share",
  rpcs: ["https://rpc.frax.com", "https://fraxtal.drpc.org"],
};

/// EVM chains with a RemoteHopV201. Tempo is left out: its hop has no compose value support and LZ delivers no
/// native value there.
const CHAINS: Chain[] = [
  {
    name: "Ethereum",
    eid: 30_101,
    price: ETH,
    rpcs: ["https://ethereum-rpc.publicnode.com", "https://1rpc.io/eth"],
  },
  {
    name: "Arbitrum",
    eid: 30_110,
    price: ETH,
    rpcs: ["https://arb1.arbitrum.io/rpc", "https://arbitrum-one-rpc.publicnode.com"],
  },
  {
    name: "Avalanche",
    eid: 30_106,
    price: "coingecko:avalanche-2",
    rpcs: ["https://api.avax.network/ext/bc/C/rpc", "https://avalanche-c-chain-rpc.publicnode.com"],
  },
  { name: "Base", eid: 30_184, price: ETH, rpcs: ["https://mainnet.base.org", "https://base-rpc.publicnode.com"] },
  {
    name: "BSC",
    eid: 30_102,
    price: "coingecko:binancecoin",
    rpcs: ["https://bsc-dataseed.bnbchain.org", "https://bsc-rpc.publicnode.com"],
  },
  {
    name: "Celo",
    eid: 30_125,
    price: "coingecko:celo",
    rpcs: ["https://forno.celo.org", "https://celo-rpc.publicnode.com"],
  },
  {
    name: "HyperEVM",
    eid: 30_367,
    price: "coingecko:hyperliquid",
    rpcs: ["https://rpc.hyperliquid.xyz/evm", "https://rpc.hypurrscan.io", "https://hyperliquid.drpc.org"],
  },
  {
    name: "Ink",
    eid: 30_339,
    price: ETH,
    rpcs: ["https://rpc-gel.inkonchain.com", "https://rpc-qnd.inkonchain.com"],
  },
  { name: "Katana", eid: 30_375, price: ETH, rpcs: ["https://rpc.katana.network", "https://katana.drpc.org"] },
  { name: "Linea", eid: 30_183, price: ETH, rpcs: ["https://rpc.linea.build", "https://linea-rpc.publicnode.com"] },
  {
    name: "Monad",
    eid: 30_390,
    price: "coingecko:monad",
    rpcs: ["https://rpc.monad.xyz", "https://monad-rpc.publicnode.com"],
  },
  {
    name: "Optimism",
    eid: 30_111,
    price: ETH,
    rpcs: ["https://mainnet.optimism.io", "https://optimism-rpc.publicnode.com"],
  },
  {
    name: "Plume",
    eid: 30_370,
    price: "coingecko:plume",
    rpcs: ["https://rpc.plume.org", "https://phoenix-rpc.plumenetwork.xyz"],
  },
  {
    name: "Polygon",
    eid: 30_109,
    price: "coingecko:polygon-ecosystem-token",
    rpcs: ["https://polygon-rpc.com", "https://polygon-bor-rpc.publicnode.com"],
  },
  { name: "Robinhood", eid: 30_416, price: ETH, rpcs: ["https://rpc.mainnet.chain.robinhood.com"] },
  {
    name: "Sei",
    eid: 30_280,
    price: "coingecko:sei-network",
    rpcs: ["https://evm-rpc.sei-apis.com", "https://sei.drpc.org", "https://sei-evm-rpc.publicnode.com"],
  },
  {
    name: "Somnia",
    eid: 30_380,
    price: "coingecko:somnia",
    rpcs: ["https://api.infra.mainnet.somnia.network"],
  },
  {
    name: "Sonic",
    eid: 30_332,
    price: "coingecko:sonic-3",
    rpcs: ["https://rpc.soniclabs.com", "https://sonic-rpc.publicnode.com"],
  },
  { name: "Stable", eid: 30_396, price: "coingecko:tether", rpcs: ["https://rpc.stable.xyz"] },
  {
    name: "Unichain",
    eid: 30_320,
    price: ETH,
    rpcs: ["https://mainnet.unichain.org", "https://unichain-rpc.publicnode.com"],
  },
  {
    name: "Worldchain",
    eid: 30_319,
    price: ETH,
    rpcs: [
      "https://worldchain-mainnet.gateway.tenderly.co",
      "https://worldchain-mainnet.g.alchemy.com/public",
      "https://worldchain.drpc.org",
    ],
  },
  {
    name: "XLayer",
    eid: 30_274,
    price: "coingecko:okb",
    rpcs: ["https://rpc.xlayer.tech", "https://xlayerrpc.okx.com", "https://xlayer.drpc.org"],
  },
  { name: "ZkSync", eid: 30_165, price: ETH, rpcs: ["https://mainnet.era.zksync.io", "https://1rpc.io/zksync2-era"] },
];

// ---------------------------------------------------------------------------
// Minimal ABI helpers (no dependencies)
// ---------------------------------------------------------------------------

const SEL_EXECUTOR = "0x630dc7cb"; // EXECUTOR()
const SEL_TREASURY = "0x2d2c5565"; // TREASURY()
const SEL_DEFAULT_MULTIPLIER = "0x00bf2e80"; // defaultMultiplierBps()
const SEL_DST_CONFIG = "0x9e944965"; // dstConfig(uint32)
const SEL_GET_FEE = "0x709eb664"; // getFee(uint32,address,uint256,bytes)
const SEL_TREASURY_FEE = "0xd4244221"; // getFee(address,uint32,uint256,bool)
const SEL_SET_BATCH = "0xd662f534"; // setComposeValueConfigBatch(uint32[],(uint64,uint128)[])

const word = (v: bigint | number): string => BigInt(v).toString(16).padStart(64, "0");
const uint128 = (v: bigint): string => v.toString(16).padStart(32, "0");
const addrWord = (a: string): string => a.toLowerCase().replace(/^0x/, "").padStart(64, "0");
const wordAt = (ret: string, i: number): bigint => BigInt("0x" + ret.slice(2 + i * 64, 66 + i * 64));

/// Executor.getFee() with the options HopV201._quoteHop() builds for `value`
function encodeGetFee(dstEid: number, sender: string, value: bigint): string {
  const compose = value === 0n ? "010013030000" + uint128(DST_GAS) : "010023030000" + uint128(DST_GAS) + uint128(value);
  const options = LZ_RECEIVE_OPTION + compose;
  const padded = options.padEnd(Math.ceil(options.length / 64) * 64, "0");
  return (
    SEL_GET_FEE + word(dstEid) + addrWord(sender) + word(MSG_LENGTH) + word(0x80) + word(options.length / 2) + padded
  );
}

interface Config {
  multiplier: bigint;
  maxValue: bigint;
}

function encodeSetBatch(eids: number[], configs: Config[]): string {
  let data = word(0x40) + word(0x60 + eids.length * 0x20) + word(eids.length);
  for (const e of eids) data += word(e);
  data += word(configs.length);
  for (const c of configs) data += word(c.multiplier) + word(c.maxValue);
  return SEL_SET_BATCH + data;
}

/** eth_call with RPC fallback: hex string = success, null = the call reverted or returned nothing */
async function call(chain: Chain, to: string, data: string): Promise<string | null> {
  const env = process.env[`RPC_${chain.name.toUpperCase()}`];
  const rpcs = env ? [env, ...chain.rpcs] : chain.rpcs;
  for (let attempt = 0; attempt < 3; attempt++) {
    for (const rpc of rpcs) {
      try {
        const res = await fetch(rpc, {
          method: "POST",
          headers: { "Content-Type": "application/json", "User-Agent": "curl/8.7.1" },
          body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_call", params: [{ to, data }, "latest"] }),
          signal: AbortSignal.timeout(15_000),
        });
        const json = await res.json();
        if (typeof json.result === "string") return json.result === "0x" ? null : json.result;
        if (json.error?.code === 3 || /revert/i.test(json.error?.message ?? "")) return null;
      } catch {
        /* try the next rpc */
      }
    }
    await new Promise((r) => setTimeout(r, 1_000 * (attempt + 1)));
  }
  throw new Error(`${chain.name}: no RPC answered`);
}

async function marketPrices(): Promise<Map<string, number>> {
  const ids = [...new Set([FRAXTAL, ...CHAINS].map((c) => c.price))];
  const res = await fetch(`https://coins.llama.fi/prices/current/${ids.join(",")}`, {
    signal: AbortSignal.timeout(20_000),
  });
  const coins = (await res.json()).coins as Record<string, { price: number }>;
  return new Map(Object.entries(coins).map(([id, c]) => [id, c.price]));
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

interface Worker {
  hop: string;
  executor: string;
  defaultMultiplier: number;
  /** LZ treasury fee as a fraction of the worker fee */
  treasury: number;
}

async function readWorker(chain: Chain, hop: string): Promise<Worker> {
  const [ex, tr] = await Promise.all([call(chain, hop, SEL_EXECUTOR), call(chain, hop, SEL_TREASURY)]);
  if (!ex || !tr) throw new Error(`${chain.name}: hop ${hop} has no EXECUTOR()/TREASURY()`);
  const executor = "0x" + ex.slice(-40);
  const probe = 10n ** 18n;
  const [mult, fee] = await Promise.all([
    call(chain, executor, SEL_DEFAULT_MULTIPLIER),
    call(
      chain,
      "0x" + tr.slice(-40),
      SEL_TREASURY_FEE + addrWord(hop) + word(chain.eid === 30_101 ? 30_184 : 30_101) + word(probe) + word(0),
    ),
  ]);
  if (!mult || !fee) throw new Error(`${chain.name}: executor or treasury did not answer`);
  return {
    hop,
    executor,
    defaultMultiplier: Number(wordAt(mult, 0)),
    treasury: Number(wordAt(fee, 0)) / Number(probe),
  };
}

/** DstConfig(lzReceiveBaseGas, multiplierBps, floorMarginUSD, nativeCap, lzComposeBaseGas) */
async function readRoute(chain: Chain, w: Worker, dstEid: number): Promise<{ multiplier: number; cap: bigint }> {
  const r = await call(chain, w.executor, SEL_DST_CONFIG + word(dstEid));
  if (!r) return { multiplier: w.defaultMultiplier, cap: 0n };
  return { multiplier: Number(wordAt(r, 1)) || w.defaultMultiplier, cap: wordAt(r, 3) };
}

/** What the executor charges for delivering `value`, in the chain's native token, treasury fee included */
async function valueFee(chain: Chain, w: Worker, dstEid: number, value: bigint): Promise<number | null> {
  const [withValue, without] = await Promise.all([
    call(chain, w.executor, encodeGetFee(dstEid, w.hop, value)),
    call(chain, w.executor, encodeGetFee(dstEid, w.hop, 0n)),
  ]);
  if (!withValue || !without) return null;
  return (Number(wordAt(withValue, 0) - wordAt(without, 0)) / 1e18) * (1 + w.treasury);
}

/** `amount` in wei, rounded down to two significant digits */
function toCap(amount: number): bigint {
  const wei = BigInt(Math.floor(amount * 1e18));
  const unit = 10n ** BigInt(Math.max(wei.toString().length - 2, 0));
  return (wei / unit) * unit;
}

const min = (...v: bigint[]): bigint => v.reduce((a, b) => (a < b ? a : b));

function arg(name: string, dflt: string): string {
  const i = process.argv.indexOf(`--${name}`);
  if (i < 0) return dflt;
  const v = process.argv[i + 1];
  if (v === undefined || v.startsWith("--")) throw new Error(`--${name} requires a value`);
  return v;
}

async function main() {
  const marginBps = Number(arg("margin-bps", "2000"));
  const capUsd = Number(arg("cap-usd", "10"));
  if (!(marginBps >= 0) || !(capUsd > 0)) throw new Error("--margin-bps must be >= 0 and --cap-usd > 0");
  const outDir = arg("out", "out/composeValueConfig");
  const only = arg("chains", "").toLowerCase().split(",").filter(Boolean);
  const unknown = only.filter((n) => !CHAINS.some((c) => c.name.toLowerCase() === n));
  if (unknown.length) throw new Error(`unknown chains: ${unknown.join(", ")}`);
  const sources = CHAINS.filter((c) => only.length === 0 || only.includes(c.name.toLowerCase()));

  const prices = await marketPrices();
  const fraxUsd = prices.get(FRAXTAL.price);
  if (!fraxUsd) throw new Error("no market price for FRAX");

  // 1) Hub side: what one maxValue costs the hub on every destination
  const hub = await readWorker(FRAXTAL, FRAXTAL_HOP);
  const hubRoutes = new Map<number, { multiplier: number; cap: bigint; target: bigint; costUsdPerUnit: number }>();
  for (const d of CHAINS) {
    const dstUsd = prices.get(d.price);
    const { multiplier, cap } = await readRoute(FRAXTAL, hub, d.eid);
    const target = dstUsd ? min(toCap(capUsd / dstUsd), cap) : 0n;
    const fee = target > 0n ? await valueFee(FRAXTAL, hub, d.eid, target) : null;
    if (!fee) {
      console.warn(
        `SKIP every source -> ${d.name}: ${dstUsd ? "the hub cannot deliver value there" : "no market price"}`,
      );
      continue;
    }
    hubRoutes.set(d.eid, { multiplier, cap, target, costUsdPerUnit: (fee * fraxUsd) / (Number(target) / 1e18) });
  }

  // 2) Each source
  const summary = [
    "source,dstEid,dst,srcExecMultBps,hubExecMultBps,marketRatio,executorRatio,multiplierBps,maxValueNative,maxValueUSD," +
      "hubCostUSD,sourceChargeUSD",
  ];
  await fs.mkdir(outDir, { recursive: true });
  let failed = 0;
  const generate = async (src: Chain) => {
    try {
      const srcUsd = prices.get(src.price);
      if (!srcUsd) throw new Error("no market price for the native token");
      const w = await readWorker(src, REMOTE_HOP);
      const eids: number[] = [];
      const configs: Config[] = [];
      for (const d of CHAINS) {
        const h = hubRoutes.get(d.eid);
        if (d.eid === src.eid || !h) continue;
        const route = await readRoute(src, w, d.eid);
        const maxValue = min(h.target, route.cap);
        const fee = maxValue > 0n ? await valueFee(src, w, d.eid, maxValue) : null;
        if (!fee) {
          console.warn(`  SKIP ${src.name} -> ${d.name}: the source executor cannot price value there`);
          continue;
        }
        const units = Number(maxValue) / 1e18;
        const srcUsdPerUnit = (fee * srcUsd) / units;
        const marketRatio = h.costUsdPerUnit / srcUsdPerUnit;
        const executorRatio = h.multiplier / route.multiplier;
        const multiplier = Math.ceil(Math.max(marketRatio, executorRatio) * (BPS + marginBps));
        eids.push(d.eid);
        configs.push({ multiplier: BigInt(multiplier), maxValue });
        summary.push(
          [
            src.name,
            d.eid,
            d.name,
            route.multiplier,
            h.multiplier,
            marketRatio.toFixed(4),
            executorRatio.toFixed(4),
            multiplier,
            units,
            (units * prices.get(d.price)!).toFixed(2),
            (units * h.costUsdPerUnit).toFixed(2),
            ((units * srcUsdPerUnit * multiplier) / BPS).toFixed(2),
          ].join(","),
        );
      }
      const file = {
        chain: src.name,
        eid: src.eid,
        generatedAt: new Date().toISOString(),
        params: { marginBps, capUsd },
        nativeUsd: srcUsd,
        fraxUsd,
        eids,
        configs: configs.map((c) => ({ multiplier: c.multiplier.toString(), maxValue: c.maxValue.toString() })),
        setComposeValueConfigBatchCalldata: encodeSetBatch(eids, configs),
      };
      await fs.writeFile(path.join(outDir, `${src.name}.json`), JSON.stringify(file, null, 2));
      const x = configs.map((c) => Number(c.multiplier) / BPS);
      console.log(
        `${src.name.padEnd(11)} routes=${eids.length} multiplier ${Math.min(...x).toFixed(2)}x - ${Math.max(...x).toFixed(2)}x`,
      );
    } catch (e) {
      failed++;
      console.error(`ERROR ${src.name}: ${(e as Error).message} - no output written`);
    }
  };
  await Promise.all(sources.map(generate));
  await fs.writeFile(path.join(outDir, "summary.csv"), summary.join("\n") + "\n");
  console.log(`\nWrote ${outDir}/summary.csv and per-chain JSON.`);
  if (failed) process.exit(1);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
