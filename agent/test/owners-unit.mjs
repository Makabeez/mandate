// Owner filter (Olympix BugPoCer 5.2.1): the agent serves only listed owners, "*" serves anyone,
// unset serves nobody. Also checks that the agent approves exactly the deposit amount (5.1.3).
import assert from "node:assert/strict";
import { ownerAllowed, ownersLabel } from "../src/owners.js";
import { planCalls } from "../src/executor.js";
import { decodeFunctionData } from "viem";
import { ERC20_ABI } from "../src/chain.js";

const A = "0xF7827f4f7F60c85eb30f7567B2059aAA8bA40606";
const B = "0x000000000000000000000000000000000000bEEF";

// listed owners, case-insensitive
const listed = { owners: [A.toLowerCase()] };
assert.equal(ownerAllowed(listed, A), true);
assert.equal(ownerAllowed(listed, A.toLowerCase()), true);
assert.equal(ownerAllowed(listed, B), false);
assert.equal(ownerAllowed(listed, null), false, "unreadable owner is never allowed");

// public mode
const open = { owners: "*" };
assert.equal(ownerAllowed(open, B), true);
assert.match(ownersLabel(open), /public/);

// unset: nobody
const none = { owners: [] };
assert.equal(ownerAllowed(none, A), false);
assert.match(ownersLabel(none), /MANDATE_OWNERS/);

// config parsing
process.env.ARC_RPC_URL = "http://127.0.0.1:1";
process.env.FACTORY = "0x0000000000000000000000000000000000000001";
const { config } = await import("../src/config.js");
process.env.MANDATE_OWNERS = ` ${A} , ${B} `;
assert.deepEqual(config().owners, [A.toLowerCase(), B.toLowerCase()]);
process.env.MANDATE_OWNERS = "*";
assert.equal(config().owners, "*");
process.env.MANDATE_OWNERS = "";
assert.deepEqual(config().owners, []);
process.env.MANDATE_OWNERS = "0x1234";
assert.throws(() => config(), /not an address/);

// SWEEP_IN approves exactly the deposit, never the whole venue cap
const usdc = "0x3600000000000000000000000000000000000000";
const vault = "0xbeef0016cb2Fd5C352ea7CA08a9f54739DFa7298";
const snap = { mandate: "0xEa08f2195ae9f29079a4cb6aFB05238949576d57", venue: { address: vault, cap: 5_000_000n, allowance: 0n } };
const calls = planCalls({ usdc }, snap, { kind: "SWEEP_IN", amount: 1_250_000n });
assert.equal(calls.length, 2);
assert.equal(calls[0].label, "approve");
const { args } = decodeFunctionData({ abi: ERC20_ABI, data: calls[0].data });
assert.equal(args[0], vault);
assert.equal(args[1], 1_250_000n, "approve the deposit amount, not the cap");
// an allowance already covering the deposit needs no approve
assert.equal(planCalls({ usdc }, { ...snap, venue: { ...snap.venue, allowance: 2_000_000n } }, { kind: "SWEEP_IN", amount: 1_250_000n }).length, 1);

console.log("owners-unit: ok");
