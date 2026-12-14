#!/usr/bin/env python3
"""SUPERSEDED by tools/redeploy.py (v2, 14 Dec 2026) — kept as the v1 record.
Deploy PolicySponsor + PingTarget to Pharos Atlantic from the TES wallet,
configure the policy, fund the registry vault, and record DEPLOYMENT.md.

Pre-sign summary (per deployment, chain Atlantic 688689, from TES):
  deploy PingTarget | deploy PolicySponsor(registry) | configure policy |
  allowlist target + ping selector | fundVault 0.005 PHRS | setVaultMaxGasPrice 1 gwei
All fees at an effective 1 gwei; total expected well under 0.01 PHRS.
"""

import json
import sys
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

sys.path.insert(0, str(Path(__file__).resolve().parent))
from atlantic import (  # noqa: E402
    ADDRESSES, CORE, EXPLORER, FAUCET, REGISTRY, addr_word, balance, call_data,
    deploy_contract, eth_call, load_key, locked_of, nonce_of, parse_words,
    receipt_summary, selector, send_plain, word,
)

BASE = Path(__file__).resolve().parent.parent
TES = ADDRESSES["TES"]
GWEI = 1_000_000_000

MAX_GAS_PER_TX = 300_000
MAX_FEE_CAP = 2 * GWEI
SENDER_BUDGET = 5_000_000_000_000_000  # 0.005 PHRS worst-case reservations per sender per period
GLOBAL_BUDGET = 20_000_000_000_000_000  # 0.02 PHRS
PERIOD_SECONDS = 86_400
VAULT_FUND = 5_000_000_000_000_000  # 0.005 PHRS locked (water level is 20 PHRS: see BOUNDARY.md)
VAULT_MAX_GAS_PRICE = GWEI


def artifact(name, contract):
    obj = json.loads((BASE / "out" / f"{name}.sol" / f"{contract}.json").read_text())
    return "0x" + obj["bytecode"]["object"].removeprefix("0x")


def find_deploy_hashes(from_block):
    """Recover the two deployment tx hashes (TES nonce 2 and 3) by scanning blocks."""
    from atlantic import rpc

    found = {}
    latest = int(rpc("eth_blockNumber", []), 16)
    for n in range(from_block, latest + 1):
        block = rpc("eth_getBlockByNumber", [hex(n), True])
        if not block:
            continue
        for tx in block.get("transactions", []):
            if tx.get("from", "").lower() == TES.lower() and tx.get("to") is None:
                nonce = int(tx["nonce"], 16)
                if nonce in (2, 3):
                    found[nonce] = tx["hash"]
        if len(found) == 2:
            break
    return found


def main():
    key = load_key("TES")
    out = {"at_wib": datetime.now(ZoneInfo("Asia/Jakarta")).strftime("%Y-%m-%d %H:%M:%S WIB")}
    out["tes_before"] = {"balance_wei": balance(TES), "nonce": nonce_of(TES)}
    print(f"TES before: {out['tes_before']}", flush=True)

    resume_file = BASE / "deployment-addresses.json"
    if resume_file.exists():
        # A previous run deployed both contracts but crashed while signing the
        # configure call (client-side eth_account validation). Resume from the
        # addresses recovered from the deployer nonce trail.
        saved = json.loads(resume_file.read_text())
        target_addr = saved["ping_target"]
        sponsor_addr = saved["policy_sponsor"]
        hashes = find_deploy_hashes(saved["scan_from_block"])
        out["ping_target"] = {"address": target_addr, "deploy_tx": hashes.get(2), "receipt": None, "resumed": True}
        out["policy_sponsor"] = {"address": sponsor_addr, "deploy_tx": hashes.get(3), "receipt": None, "resumed": True}
        print(f"RESUME PingTarget: {target_addr} PolicySponsor: {sponsor_addr} hashes {hashes}", flush=True)
    else:
        # 1. demo target
        target_addr, target_tx, target_rcpt = deploy_contract(key, artifact("PingTarget", "PingTarget"))
        out["ping_target"] = {"address": target_addr, "deploy_tx": target_tx, "receipt": receipt_summary(target_rcpt)}
        print(f"PingTarget: {target_addr} tx {target_tx} status {target_rcpt and target_rcpt.get('status')}", flush=True)
        if not target_rcpt or target_rcpt.get("status") != "0x1":
            raise RuntimeError("PingTarget deploy failed")

        # 2. sponsor module
        sponsor_init = artifact("PolicySponsor", "PolicySponsor") + addr_word(REGISTRY).hex()
        sponsor_addr, sponsor_tx, sponsor_rcpt = deploy_contract(key, sponsor_init)
        out["policy_sponsor"] = {"address": sponsor_addr, "deploy_tx": sponsor_tx, "receipt": receipt_summary(sponsor_rcpt)}
        print(f"PolicySponsor: {sponsor_addr} tx {sponsor_tx} status {sponsor_rcpt and sponsor_rcpt.get('status')}", flush=True)
        if not sponsor_rcpt or sponsor_rcpt.get("status") != "0x1":
            raise RuntimeError("PolicySponsor deploy failed")

    def owner_call(data, value=0):
        h, r = send_plain(key, sponsor_addr, data, value=value)
        if not r or r.get("status") != "0x1":
            raise RuntimeError(f"owner call failed: {data[:10]} tx {h} receipt {receipt_summary(r)}")
        return h

    # 3. configure the numeric policy in one call
    cfg = call_data(
        "configure(uint64,uint256,uint256)",
        word(MAX_GAS_PER_TX) + word(MAX_FEE_CAP) + word(SENDER_BUDGET),
    )
    out["configure_tx"] = owner_call(cfg)
    print(f"configure: {out['configure_tx']}", flush=True)

    # 4. allowlist the demo target, restricted to ping(uint256)
    out["allow_target_tx"] = owner_call(call_data("setTargetAllowed(address,bool)", addr_word(target_addr) + word(1)))
    out["restrict_selectors_tx"] = owner_call(
        call_data("setSelectorRestricted(address,bool)", addr_word(target_addr) + word(1))
    )
    ping_sel = selector("ping(uint256)")
    out["allow_ping_selector_tx"] = owner_call(
        call_data(
            "setSelectorAllowed(address,bytes4,bool)",
            addr_word(target_addr) + ping_sel + b"\x00" * 28 + word(1),
        )
    )
    print("allowlist set", flush=True)

    # 5. fund the registry vault through the module (registry ERC-165-probes the contract)
    out["fund_vault_tx"] = owner_call(call_data("fundVault()"), value=VAULT_FUND)
    out["set_vault_price_tx"] = owner_call(call_data("setVaultMaxGasPrice(uint256)", word(VAULT_MAX_GAS_PRICE)))
    print("vault funded", flush=True)

    # 6. verify live state
    locked = locked_of(sponsor_addr)
    mgp = parse_words(eth_call(REGISTRY, call_data("maxGasPriceOf(address)", addr_word(sponsor_addr))))[0]
    allowed = parse_words(eth_call(sponsor_addr, call_data("allowedTarget(address)", addr_word(target_addr))))[0]
    out["verify"] = {"vault_locked_wei": locked, "vault_max_gas_price_wei": mgp, "target_allowed": bool(allowed)}
    out["tes_after"] = {"balance_wei": balance(TES), "nonce": nonce_of(TES)}
    out["config"] = {
        "max_gas_per_tx": MAX_GAS_PER_TX,
        "max_fee_per_gas_cap_wei": MAX_FEE_CAP,
        "sender_budget_wei": SENDER_BUDGET,
        "global_budget_wei": GLOBAL_BUDGET,
        "period_seconds": PERIOD_SECONDS,
        "vault_fund_wei": VAULT_FUND,
        "water_level_wei_at_1_gwei": 1000 * 20_000_000 * GWEI,
    }
    (BASE / "deployment.json").write_text(json.dumps(out, indent=2, sort_keys=True) + "\n")
    print(json.dumps(out["verify"], indent=2), flush=True)
    print("DEPLOYMENT DONE", flush=True)


if __name__ == "__main__":
    main()
