# Deployment — Pharos Atlantic Testnet

Deployed 9 December 2026 (see `deployment.json` for the raw record) from the
deployer account TES with `tools/deploy.py`. All fees at an effective gas
price of 1 gwei. Network: Pharos Atlantic Testnet, chainId 688689, RPC
`https://atlantic.dplabs-internal.com`, explorer
https://atlantic.pharosscan.xyz.

| Role | Address | Deploy tx |
| --- | --- | --- |
| Deployer / owner (TES) | `0x567b74a69224f3d1d6e10cbea6196531849978ee` | — |
| PingTarget (demo target) | `0x736474a4dac89306d4d157b19f0c5f4ded0bb60b` | `0x82fa4c98772f0fbf44999a890380ae6ae455ddc7d46e15c3ad38917e2fc827b5` |
| PolicySponsor (the module) | `0x984632bc95038b5314ff4fd480134a5e0f4aecf3` | `0x6720ad3792820ac4105b5d1c44430b4bed8823823e622741f9b9c5a560c21beb` |
| SponsorRegistry (protocol) | `0x6971878D08a820dCd2ac83a879752788aDE4F6C5` | — |

## Configuration transactions

| Step | Transaction |
| --- | --- |
| `configure(300000, 2 gwei, 0.005 PHRS, 0.02 PHRS, 86400)` | `0xa80f447f4859aea94df0ba5e419f7a858105d69f7595c91c58fb0e23e7344b47` |
| `setTargetAllowed(PingTarget, true)` | `0x94ae382b12af01a72b8fb94a12f311d84258f0c11ede0701b9afc6aa415172ab` |
| `setSelectorRestricted(PingTarget, true)` | `0xc03e50f32f9d2c9a4db86e51dea33250bcf9ba1d98a307f41614bf588d014263` |
| `setSelectorAllowed(PingTarget, ping(uint256), true)` | `0x0d60e52c268e9e1c664f055ea73f0e3e5099be842d6f97aedaf2ebb0146f0958` |
| `fundVault()` with 0.005 PHRS | `0x636a3248d768337328ffdfac7bb98b86e8704c5e1ce28ef93c58b1173b7b65ee` |
| `setVaultMaxGasPrice(1 gwei)` | `0xf86f0bbb00d6956ba7287da8c659f9ce81d5b664da9b3a04c07e3de910067cec` |

## Live policy

- Per-transaction gas cap: 300,000 gas.
- Max fee per gas cap: 2 gwei (Atlantic's base fee is 1 gwei).
- Per-sender budget: 0.005 PHRS of worst-case reservations per 24 h period.
- Global budget: 0.02 PHRS per 24 h period.
- Allowlist: only `PingTarget`, and on it only the selector `ping(uint256)`.
- Value transfers: not sponsored (`allowValue = false`). Circuit breaker: off.

## Vault state after deployment (verified on chain)

- `lockedBalanceOf(PolicySponsor)` = 0.005 PHRS — the registry accepted the
  deposit, which means the contract passed the registry's three ERC-165
  probes (`0x01ffc9a7` true, `0xffffffff` false, `0x1e0cf379` true).
- `maxGasPriceOf(PolicySponsor)` = 1 gwei.
- The protocol water level at 1 gwei is `1000 * 20,000,000 * 1 gwei` =
  **20 PHRS**, so this vault cannot yet fund a real 0x53 that names the
  module as payer. See BOUNDARY.md, "Real 0x53 through the module itself".

## v2 redeployment — 14 December 2026 (organizer review fixes)

The organizer reviewed v1 (`0x984632bc95038b5314ff4fd480134a5e0f4aecf3`) on 14 Dec 2026 and declined to lock
vault funds on it: `willPay` read `block.timestamp` (period budgets) and
wrote a global budget slot on every approval (serialising all sponsored
transactions), and declines reverted `Denied(reason)` instead of returning
`false`. v2 removes all three: deterministic `willPay`, per-sender slots
only, decline = `false`, lifetime per-sender budget (no period reset).
Raw record: `deployment-v2.json`; script: `tools/redeploy.py`.

| Role | Address | Deploy tx |
| --- | --- | --- |
| PolicySponsor v2 (current) | `0x71714191abf17099532d7d28d9acd83794eb362d` | `0x23f2560f018c98226b9d09f0ce546742b1421f988e43f7c5788aab3ddaf8ace1` |
| PingTarget (reused) | `0x736474a4dac89306d4d157b19f0c5f4ded0bb60b` | — |

| Step | Transaction |
| --- | --- |
| `configure(300000, 2 gwei, 0.005 PROS lifetime/sender)` | `0xbe4ef624452f157b0b5d29c297fe03db8862ce87cca24f6e00e25e5125fc5719` |
| `setTargetAllowed(PingTarget, true)` | `0x112a4c3fe0f1ca00e271a576df1ee85c4252cda2ed01e1773606d60db985801c` |
| `setSelectorRestricted(PingTarget, true)` | `0xd09a88c7197af6cb1a0016e0f4ef9cae440e84ef1a4ded4847c221f4123a5883` |
| `setSelectorAllowed(PingTarget, ping(uint256), true)` | `0x9708b36f0e94f9555bd9c753841ec8428f203cdb5116df0d94adb9b5fd710efa` |
| `setVaultMaxGasPrice(1 gwei)` | `0x3f8867decbff350c15eb6326015b9a9c7ec4a0219f397051fe19f32946ef17e3` |
| `fundVault()` with 0.005 PROS | `0xf58b9a2b2912b740287dedcd2dd6c2c52e97d47c0327f234130321fda25c5a64` |

Verified on chain after deployment: code 5,928 bytes, owner = TES,
`maxGasPerTx` 300,000, fee cap 2 gwei, sender budget 0.005 PROS,
PingTarget + `ping` selector allowlisted, `lockedBalanceOf` 0.005 PROS,
`maxGasPriceOf` 1 gwei (same cap as v1). `willPay` eth_call previews:
valid `ping(1)` request returns canonical `true`; non-allowlisted target
and over-gas-cap requests return canonical `false` (no revert).
Vault was below the 20 PROS water level at deployment. Update
15 December 2026: the organizer lock landed, `lockedBalanceOf` read
45.005 PROS at block 34648812, and real 0x53 transactions through v2 as
payer are proven in BOUNDARY.md / `v2-boundary-evidence.json`.
