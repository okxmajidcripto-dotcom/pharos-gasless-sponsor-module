# Boundary checks — Pharos Atlantic Testnet, 9 December 2026

Raw records: `boundary-evidence.json` (A/B/C) and `module-evidence.json`
(module policy). Fee attribution follows the protocol's own accounting: the
sender's balance delta plus the payer vault's `lockedBalanceOf` delta between
blocks N−1 and N of the receipt block, compared against
`gasUsed * effectiveGasPrice`. Every amount is testnet PHRS at an effective
gas price of 1 gwei.

Demo target for all cases: `PingTarget`
`0x736474a4dac89306d4d157b19f0c5f4ded0bb60b`. Sender for A and C: TES
`0x567b74a69224f3d1d6e10cbea6196531849978ee`.

## Which protocol sponsor paid for A and C

Both protocol sponsors were probed with a `willPay` simulation of the exact
boundary-A context before anything was sent:

- **Core challenge sponsor** `0x78e4F60a08118F57b63f063bAC296cC38a4adA66`:
  `willPay` returned `false` for our accounts. The organizer has not yet
  activated core sponsorship for this challenge pack (the readiness e-mail
  from Code Cao has not arrived), so the core sponsor does not pay for us
  yet. **This part is still pending organizer activation.**
- **FaucetSponsor** `0x0873E89858D3B08da1B7Bd63a8846a12FfdB1356` (the warmup
  sponsor): `willPay` returned `true`. Boundaries A and C ran through it.

## Boundary A — sponsored transaction, sponsor pays, sender pays nothing

| | |
| --- | --- |
| Transaction | `0x55c56a0fbecf3d72dc01c6989ae39d416a033d10a62b1b1906ef973dc1be9509` |
| Type / block | 0x53 / 34251328 |
| Call | `PingTarget.ping(1)`, gas limit 179,263 |
| Receipt | status `0x1`, gasUsed 110,846, payer = FaucetSponsor |
| Sender balance | unchanged (delta 0 wei) |
| Vault settlement | locked balance fell by exactly 110,846,000,000,000 wei = gasUsed × 1 gwei |
| Sponsor allowance | fell by the reservation, gasLimit × 1 gwei (0.009882052 → 0.009702789 PHRS) |
| Effect | `pingCount(TES)` 0 → 1 |

**Verdict: BERHASIL.**

## Boundary C — body reverts at application level, payer still pays

| | |
| --- | --- |
| Transaction | `0x8abedfd21075b5b030f28363a6ff79644fee4699647ba9e7b94fc2f9118c7d92` |
| Type / block | 0x53 / 34251339 |
| Call | `PingTarget.ping(0)` — reverts with `ZeroValue()` by design |
| Receipt | status `0x0`, gasUsed 42,527, payer = FaucetSponsor |
| Sender balance | unchanged (delta 0 wei) |
| Vault settlement | locked balance fell by exactly 42,527,000,000,000 wei = gasUsed × 1 gwei |
| Sponsor allowance | reservation still charged on acceptance (0.009702789 → 0.009601397 PHRS) |
| Effect | `pingCount(TES)` unchanged; the body's state changes reverted |

**Verdict: BERHASIL.** The payer's quota is consumed even though the
application-level call failed — the exact fee rule the brief asks to
demonstrate.

## Boundary B — control transaction, Account B pays its own gas

| | |
| --- | --- |
| Transaction | `0x0377b5e618e04572688f71e29c70cd26a6cfb8cd867b02b62224fe9e870265a8` |
| Type | plain EIP-1559, **no sponsor** |
| From | Account B `0x7f163709BC41aD44191e4A7F234Fb9D5AB3aE22e` |
| Call | `PingTarget.ping(7)` |
| Receipt | status `0x1`, gasUsed 55,639 |
| B's balance | fell by exactly 55,639,000,000,000 wei = gasUsed × 1 gwei, paid by B itself |
| Effect | `pingCount(B)` 0 → 1 |

**Verdict: BERHASIL.**

## The module's own policy, proven on chain

Ordinary transactions calling `PolicySponsor.willPay` with the exact
`PaymentContext` the node would build (`msg.sender == ctx.sender`), against
the deployed module `0x984632bc95038b5314ff4fd480134a5e0f4aecf3`:

| Case | Transaction | Result |
| --- | --- | --- |
| TES, valid `ping(1)` request | `0x7fb8c236158f72a48871b73000d909aefe1c82264ed11f42b101c406a56de172` | accepted; TES budget charged the 0.0002 PHRS worst case (200,000 gas × 1 gwei), `SponsorshipApproved` emitted |
| Account A, valid `ping(1)` request | `0x8d8ca61c5e0fbfda35d5b0a24dbdedec40de0164931b236ef56de4995cd96815` | accepted; only A's budget moved — per-sender isolation holds |
| TES, gas limit 300,001 (cap is 300,000) | `0xdafa0652beec6c8660bb41ec923385de6b12d8eb2394c6c22fc2896a65c250d0` | reverted; replay decodes `Denied(GasCapExceeded)` (reason 8) |
| TES, target not allowlisted | `0xb6593c45eae2360cd7ee3c211a14e92265623e31fae06bd44bc8b24e3ace2977` | reverted; replay decodes `Denied(TargetNotAllowed)` (reason 6) |
| TES, while paused by the owner | `0x3032b319db960da80a1893dd373e45e5cd4d04fc358ddb463859c50a77664ca9` | reverted; replay decodes `Denied(Paused)` (reason 1); owner unpaused afterwards |

## Real 0x53 through the module itself — BELUM (protocol water level)

One real sponsored transaction naming `PolicySponsor` as payer was signed and
broadcast (signed hash
`0x3c9c1ed98d3140ef41697310db05a88f8702d4ea013cffdb894ceaad337830e0`).
Admission refused it before `willPay` was consulted, with the node's exact
answer:

```json
{"code": -32600, "message": "errcode: 164, errmsg: TX_SPONSOR_BELOW_WATER_LEVEL"}
```

This is a protocol funding rule, not a policy refusal: a payer vault is only
usable when `lockedBalance >= M * G * P` with M = 1,000 transactions per
block, G = 20,000,000 gas and P the vault's max gas price. At the minimum
usable P (1 gwei — the base fee), the water level is **20 PHRS**. The
module's vault holds the 0.005 PHRS this deployment could spare; all
challenge accounts together hold ≈ 0.11 PHRS, so no funding available to
this team can cross the water level today.

What closes this gap, either of:

1. ≈ 19.995 PHRS more testnet PHRS locked into the module's vault (e.g. a
   larger faucet allocation), then re-run the same signed flow — the module,
   its policy and its ERC-165 surface are already live and proven above; or
2. the organizer activating the core challenge sponsor for this pack, after
   which A/C-style evidence through the core sponsor replaces the
   FaucetSponsor runs above.

**Verdict for "0x53 paid by our own module's vault": BELUM** — blocked only
by the 20 PHRS water level, with the refusal captured verbatim on chain
submission. Everything else in this file is final.

## Step 2 re-proof against ChallengeSponsor — 14 December 2026

Per the Step 2 guide, boundaries re-proven against `ChallengeSponsor`
`0xfa219F1493D5ee63cEbC266327E40F0A299D431B` calling
`ReferenceApp.run(uint256)` `0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983`
(selector `0xa444f5e9`, gasLimit 150,000, value 0, maxFee 1 gwei).
Raw records: `step2-evidence.json`. Preflight `willPay` simulations matched
every outcome before broadcast. Budgets before: A 0.02, B 0.01, C 0 PROS.

| Case | Transaction | Receipt | Budget / balance effect |
| --- | --- | --- | --- |
| B control `run(1)` | `0x06b4651099040a36a9356fc6f640bc54a9b54107e7b8ddc65d39d774462fe123` | type 0x53, status `0x1`, block 34575780, gasUsed 34,266 | B budget 0.01 → 0.00985 PROS (150,000 × 1 gwei reservation); B balance unchanged |
| C decline `run(1)` (zero budget) | `0xd3b724fb96bf7d614cce72e322ff844cea5cf30378cd30df089b1a02ffedf361` | type 0x53, status `0x0`, block 34575791, gasUsed 28,612, no logs | C budget stays 0; C paid its own gas (balance −0.000028612 PROS) |
| A approved `run(0)` reverts | `0xe4e03456f43c14677702ec9c49c85f70c765202dcd923efd5a37fa4de5e80275` | type 0x53, status `0x0`, block 34575802, gasUsed 34,233, QuotaReserved log | A budget 0.02 → 0.01985 PROS despite the revert; A balance unchanged |

**Verdict: BERHASIL.** Two on-chain boundaries (zero-budget decline; approved
call reverting still burns quota) plus B's clean sponsored control, all
against ChallengeSponsor under the Step 2 rules.

## PolicySponsor v2 — organizer-review fixes, 14 December 2026

v1 (`0x984632bc95038b5314ff4fd480134a5e0f4aecf3`) was superseded after the organizer's review: non-deterministic
`block.timestamp` period budgets, a global budget slot written on every
approval, and reverting declines. v2 (`0x71714191abf17099532d7d28d9acd83794eb362d`, deploy
`0x23f2560f018c98226b9d09f0ce546742b1421f988e43f7c5788aab3ddaf8ace1`)
removes all three; `forge test` 20/20 including `vm.accesses` proof that
an approval writes only the sender's own two slots and timestamp/block
independence. On-chain `willPay` eth_call previews: approve = canonical
`true`, decline (target / gas cap) = canonical `false`, no revert.
Vault: 0.005 PROS locked, cap 1 gwei; water level 20 PROS still pending
organizer lock. Details: DEPLOYMENT.md, `deployment-v2.json`.

## Real 0x53 through PolicySponsor v2's own vault — 15 December 2026

The organizer lock landed: at 02:24:57 WIB (block 34648812)
`lockedBalanceOf(v2)` read **45.005 PROS** in registry
`0x6971878D08a820dCd2ac83a879752788aDE4F6C5`, above the 20 PROS water level
at the vault's 1 gwei cap. Owner = TES, not paused, PingTarget + `ping`
selector allowlisted, per-sender lifetime budget 0.005 PROS untouched
(`senderSpentWei` 0, `senderTxCount` 0). Raw record:
`v2-boundary-evidence.json`; runner: `tools/v2_boundary.py`. Every
broadcast was preceded by a `willPay` eth_call simulation and a
`checkPolicy` preview, both accepting (`ok=true`, reason `None`).

| Case | Transaction | Receipt | Effect |
| --- | --- | --- | --- |
| A first attempt `ping(1)`, gasLimit 90,387 (estimator) | `0x753d3adf28ea7112ca16b6f60b9293c1838bcdb11df4b3356c49911dc5c23905` | type 0x53, status `0x0`, block 34648838, gasUsed 90,387 (= gasLimit), payer = v2 | Sender balance unchanged; budget reservation 0.000090387 PROS charged; vault settled exactly 90,387 × 1 gwei; `pingCount(TES)` unchanged. Estimator limit was too tight for the sponsored path. |
| C `ping(0)` body reverts, gasLimit 90,668 | `0x78422ad7059798c3e6a89c49f9a1e6611fd464472a458985461cfef019ed5c0b` | type 0x53, status `0x0`, block 34648863, gasUsed 53,108, payer = v2 | Sender balance unchanged; reservation 0.000090668 PROS charged despite the revert; vault settled exactly 53,108 × 1 gwei; `pingCount(TES)` unchanged. |
| A retry `ping(1)`, gasLimit 200,000 | `0x8189a20f1b70ef3ce5da53ff39daf1b70c23128a4b5d0c92fe8bd53df564246c` | type 0x53, status `0x1`, block 34648913, gasUsed 70,127, payer = v2 | Sender balance unchanged; reservation 0.0002 PROS charged; vault settled exactly 70,127 × 1 gwei; `pingCount(TES)` 1 → 2. |

Post-state at 02:27:13 WIB (block 34648928): vault 45.004786378 PROS,
sender balance unchanged at 0.035869953 PROS, `senderSpentWei`
0.000381055 PROS of the 0.005 PROS lifetime budget, `senderTxCount` 3.

**Verdict: BERHASIL.** A real 0x53 sponsored transaction paid by
PolicySponsor v2's own vault (success case), and the reverting-body case
where the payer still pays and the sender's quota is still consumed. The
earlier BELUM above is closed by the organizer's vault lock; it is kept
for the record.
