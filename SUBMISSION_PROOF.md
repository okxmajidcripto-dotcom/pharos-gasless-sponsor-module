# Submission proof — PolicySponsor (cohort_14, Track 1)

Deliverable: reusable `willPay` sponsorship policy contract for Pharos
native sponsored transactions (type 0x53), Atlantic testnet chainId
688689.

- Sponsor (v2): `0x71714191AbF17099532D7d28D9acD83794EB362D`
  deploy tx `0x23f2560f018c98226b9d09f0ce546742b1421f988e43f7c5788aab3ddaf8ace1`
- Demo target PingTarget: `0x736474a4dac89306d4d157b19f0c5f4ded0bb60b`
- Policy: target/selector allowlist, gas cap 300,000, fee cap 2 gwei,
  per-sender lifetime budget 0.005 PROS, allowValue false, paused
  circuit breaker, checkPolicy preflight with deny reasons.
- willPay: deterministic, per-sender slots only, decline returns false.
- Tests: forge test 20/20.

## Boundary 1 — own vault pays, sender pays nothing
Vault lock read 45.005 PROS at block 34648812 (water level 20 PROS at
1 gwei cap). ping(1) tx
0x8189a20f1b70ef3ce5da53ff39daf1b70c23128a4b5d0c92fe8bd53df564246c,
type 0x53, status 0x1, block 34648913, gasUsed 70,127, payer =
PolicySponsor v2, sender balance delta 0.

## Boundary 2 — reverting body still burns quota and payer gas
ping(0) tx
0x78422ad7059798c3e6a89c49f9a1e6611fd464472a458985461cfef019ed5c0b,
type 0x53, status 0x0, block 34648863, gasUsed 53,108, payer settled
the gas, sender budget reservation still charged.

Step 2 supporting boundaries on ChallengeSponsor: C zero-budget decline
0xd3b724fb96bf7d614cce72e322ff844cea5cf30378cd30df089b1a02ffedf361;
A approved run(0) revert
0xe4e03456f43c14677702ec9c49c85f70c765202dcd923efd5a37fa4de5e80275.

## Account B control (not a boundary)
run(1) tx 0x06b4651099040a36a9356fc6f640bc54a9b54107e7b8ddc65d39d774462fe123,
type 0x53, status 0x1, block 34575780, gasUsed 34,266, budget B
0.01 -> 0.00985 PROS, B balance unchanged.

## Evidence files
BOUNDARY.md, DEPLOYMENT.md, deployment-v2.json,
v2-boundary-evidence.json, boundary-evidence.json,
module-evidence.json, step2-evidence.json. No private keys.
