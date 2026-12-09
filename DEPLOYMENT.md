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
