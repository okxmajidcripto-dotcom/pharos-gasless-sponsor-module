# PolicySponsor — a reusable sponsorship policy module for Pharos gasless transactions
<a href="https://leaflow.net/"><picture><source media="(prefers-color-scheme: dark)" srcset="https://leaflow.net/badges/sponsored-en-light.svg" /><source media="(prefers-color-scheme: light)" srcset="https://leaflow.net/badges/sponsored-en-dark.svg" /><img alt="Sponsored by Leaflow" src="https://leaflow.net/badges/sponsored-en-dark.svg" height="40" /></picture></a>

**Build Gasless on Pharos — Developer Challenge, Track 1 (Custom willPay Policy Contract).**

PolicySponsor is a reusable sponsor contract for Pharos native sponsored
transactions (EIP-2718 type `0x53`). Deploy it once, configure the policy in
one call, and every sponsored transaction that names it as `payer` is
admitted or refused on chain by its `willPay`, under rules the operator
controls — instead of every dApp hand-rolling its own paymaster logic.

Live on Pharos Atlantic Testnet (chainId 688689):

| Contract | Address |
| --- | --- |
| PolicySponsor v2 (current) | `0x71714191abf17099532d7d28d9acd83794eb362d` |
| PolicySponsor v1 (superseded 14 Dec 2026, see below) | `0x984632bc95038b5314ff4fd480134a5e0f4aecf3` |
| PingTarget (demo target) | `0x736474a4dac89306d4d157b19f0c5f4ded0bb60b` |
| SponsorRegistry (protocol) | `0x6971878D08a820dCd2ac83a879752788aDE4F6C5` |

Full deployment record: [DEPLOYMENT.md](DEPLOYMENT.md). Boundary evidence
with transaction hashes: [BOUNDARY.md](BOUNDARY.md).

## How Pharos sponsorship works

A sponsored transaction is an EIP-2718 envelope of type `0x53`: the usual
EIP-1559 fields plus `payer` and `payerData`, signed by the `sender`. The
sender stays the transaction origin and supplies any `value`; the `payer`
funds the gas from its locked balance ("vault") in the protocol
`SponsorRegistry`.

If the payer is a contract, the node authorizes the payment by calling
`willPay(PaymentContext)` on it, with the transaction sender as the caller.
`PaymentContext` has 8 fields, derived from the transaction:

```solidity
struct Call { address to; uint256 value; bytes data; }
struct PaymentContext {
    uint256 chainId; address sender; uint64 nonce; uint64 gasLimit;
    uint256 maxFeePerGas; uint256 maxPriorityFeePerGas;
    Call[] calls; bytes payerData;
}
interface ISponsor { function willPay(PaymentContext calldata ctx) external returns (bool); }
```

Only the canonical ABI `true` authorizes payment. The fee rules that follow
from the protocol — all three demonstrated live in BOUNDARY.md:

- **Approved:** the sponsor's vault is settled `gasUsed * effectiveGasPrice`
  at block level; the sender pays nothing for gas.
- **Body reverts after approval:** the payer still pays for the gas used;
  the sender's nonce stays consumed; only the body's effects roll back.
- **Refused (willPay returns false or reverts):** on Atlantic the request
  can still be included with status 0 and the *sender* pays the gas — a
  refusal is not free for the requester, which is why a preflight
  (`checkPolicy`, below) matters.

Two protocol funding rules gate everything before `willPay` is consulted:
the payer vault must hold at least the **water level**
`M * G * P = 1000 * 20,000,000 * maxGasPrice` (20 PHRS at the minimum usable
max gas price of 1 gwei, the Atlantic base fee), and before a contract payer
may deposit, the registry probes it with ERC-165
(`supportsInterface(0x01ffc9a7)` = true, `0xffffffff` = false,
`0x1e0cf379` = true).

## The policy (safe by default)

A fresh PolicySponsor refuses **everything**: no target is allowlisted and
every cap and budget is zero. The owner then configures, in one
`configure(...)` call plus allowlist entries:

| Rule | Mechanism |
| --- | --- |
| Target allowlist | `allowedTarget[to]`; empty = deny all |
| Selector allowlist (optional per target) | `selectorRestricted[to]` + `allowedSelector[to][sel]` |
| Gas cap | `ctx.gasLimit <= maxGasPerTx` |
| Fee cap | `ctx.maxFeePerGas <= maxFeePerGasCap` |
| Per-sender budget | worst-case reservations `gasLimit * maxFeePerGas` accumulate in the sender's own slot (lifetime budget, owner-raisable); one sender cannot spend another's budget |
| No sponsored value | `value != 0` refused unless the owner sets `allowValue` |
| Circuit breaker | `paused` refuses everything until the owner unpauses |
| Identity binding | `msg.sender` must equal `ctx.sender`, as the node calls it |

Budget accounting reserves the worst case at acceptance time because a
payer gets no post-execution callback; the registry then settles only the
gas actually used, which is never more. An accepted request keeps its
reservation even if the body reverts — that is boundary C, and it is
intentional.

### How decisions are reported

- **Acceptance** emits `SponsorshipApproved(sender, target, selector,
  gasLimit, maxFeePerGas, reservedWei)` and updates the budget counters.
  Both survive a later body revert, as the protocol preserves accepted
  authorization effects.
- **Refusal** returns `false` — never a revert (Atlantic v0.19.0 sponsor
  rule). The view function `checkPolicy(ctx)` returns the same decision
  plus the deny reason (`Paused, SenderMismatch, WrongChain, NotSingleCall,
  ValueNotAllowed, TargetNotAllowed, SelectorNotAllowed, GasCapExceeded,
  FeeCapExceeded, SenderBudgetExceeded`) and the would-be reservation for
  off-chain preflight, so wallets and CLIs can warn a user *before* they
  pay for a refused request.
- `willPay` is deterministic (no `block.timestamp`/`block.number`/
  `blockhash`, no external calls, no loops) and writes only the sender's
  own budget/count slots — no global slot — so approvals for different
  senders never serialise each other. (v1 read `block.timestamp` for
  period budgets and wrote a global budget slot on every approval; the
  organizer flagged both on 14 Dec 2026 and v2 removed them. There is
  therefore no period reset: the per-sender budget is a lifetime budget.)

### Vault management

The module is its own payer, so the owner runs its SponsorRegistry vault
through it: `fundVault()` (payable; the deposit triggers the registry's
ERC-165 probes), `setVaultMaxGasPrice()`, `requestVaultWithdrawal()` (the
registry only supports full-balance withdrawals) and
`claimVaultWithdrawal()` (claimable 256 blocks later), plus
`withdrawFunds()` for claimed funds.

## Quickstart

Requirements: Foundry, Python 3 with `web3`/`eth-account` (only for the
helper scripts in `tools/`).

```sh
forge build
forge test            # 20 tests, all policy branches + vault lifecycle

# Deploy + configure + fund the vault on Atlantic (from the owner account):
python3 tools/redeploy.py      # v2 deployment; writes deployment-v2.json

# Reproduce the live evidence:
python3 tools/module_demo.py   # willPay decisions as ordinary transactions
python3 tools/boundary.py      # boundaries A (sponsored), B (control), C (revert)
```

To sponsor your own dApp's calls:

1. Deploy `PolicySponsor` once (constructor takes the SponsorRegistry
   address).
2. `configure(maxGasPerTx, maxFeePerGasCap, senderBudgetWei)` and
   `setTargetAllowed(yourContract, true)` — optionally restrict selectors.
3. `fundVault()` with at least the water level for your chosen max gas
   price (20 PHRS at 1 gwei) and `setVaultMaxGasPrice(...)`.
4. Your users send type-`0x53` transactions with `payer = PolicySponsor`
   and empty `payerData`. That is the "one deployment, one call" flow:
   step 2 is the only integration step, step 4 is a stock sponsored
   transaction.

## Tests

`forge test` — 20 tests, all passing: the happy path with event and budget
assertions, every deny reason (non-allowlisted target, selector restriction,
gas cap, fee cap, value, sender mismatch, per-sender budget, paused) —
each declining with a clean `false`, never a revert — per-sender budget
isolation, timestamp/block independence (no period reset), proof via
`vm.accesses` that an approval writes only the sender's own two slots, the
contract-level boundary-C case (reverting body still consumes budget), the
three ERC-165 probe answers, the full vault lifecycle against a mock
registry that runs the real probe sequence, owner-only guards, and the
"ships closed" default.

## Layout

```
src/PolicySponsor.sol            the module
src/interfaces/ISponsor.sol      PaymentContext + willPay (protocol interface)
src/interfaces/ISponsorRegistry.sol
src/demo/PingTarget.sol          demo target; ping(0) reverts on purpose (boundary C)
test/PolicySponsor.t.sol         the policy test suite
test/mocks/MockSponsorRegistry.sol
tools/atlantic.py                RPC helpers + 0x53 signing (proxy-aware)
tools/redeploy.py                v2 deploy, configure, fund, verify (deploy.py = v1 record)
tools/module_demo.py             on-chain willPay evidence for the module
tools/boundary.py                boundary A/B/C evidence runs
deployment-v2.json / deployment.json / module-evidence.json / boundary-evidence.json   raw records
DEPLOYMENT.md / BOUNDARY.md      human-readable records
```

## Status and what remains

Done: warmup, registration, the module, tests, deployment, configuration,
vault funding, on-chain policy evidence, and boundaries A/B/C through the
protocol FaucetSponsor (the core challenge sponsor does not cover our
accounts yet — organizer activation pending; see BOUNDARY.md).

Update 15 December 2026: the organizer lock landed (vault 45.005 PROS,
above the 20 PROS water level) and a real 0x53 paid by *this module's own
vault* is now proven on chain — success case
`0x8189a20f1b70ef3ce5da53ff39daf1b70c23128a4b5d0c92fe8bd53df564246c`
(status `0x1`, payer = PolicySponsor v2, sender paid 0) and reverting-body
case `0x78422ad7059798c3e6a89c49f9a1e6611fd464472a458985461cfef019ed5c0b`
(status `0x0`, payer still settled the gas). See BOUNDARY.md and
`v2-boundary-evidence.json`.

Final submission deadline: 19 December 2026, 23:59 UTC+8 (22:59 WIB).
Submission proof: [SUBMISSION_PROOF.md](SUBMISSION_PROOF.md).

MIT licence. Testnet only — PHRS amounts in this repository are Atlantic
testnet funds with no monetary value.
