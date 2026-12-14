#!/usr/bin/env python3
"""Redeploy PolicySponsor v2 to Pharos Atlantic after the organizer's
14 Dec 2026 review (deterministic willPay, no global slot write, decline=false).

Reuses the existing PingTarget demo contract. Same numeric policy as v1
(maxGas 300k, fee cap 2 gwei, per-sender budget 0.005 PROS — now lifetime,
no period), same vault setup (fund 0.005 PROS, max gas price cap 1 gwei).
Every broadcast is preceded by an eth_call / eth_estimateGas simulation.
Refuses to run twice: deployment-v2.json must not exist.
"""

import json
import sys
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

sys.path.insert(0, str(Path(__file__).resolve().parent))
from atlantic import (  # noqa: E402
    ADDRESSES, REGISTRY, addr_word, balance, call_data, deploy_contract,
    eth_call, load_key, locked_of, nonce_of, parse_words, receipt_summary,
    rpc, selector, send_plain, simulate_willpay, word,
)

BASE = Path(__file__).resolve().parent.parent
TES = ADDRESSES["TES"]
GWEI = 1_000_000_000
PING_TARGET = "0x736474a4dac89306d4d157b19f0c5f4ded0bb60b"
V1 = "0x984632bc95038b5314ff4fd480134a5e0f4aecf3"

MAX_GAS_PER_TX = 300_000
MAX_FEE_CAP = 2 * GWEI
SENDER_BUDGET = 5_000_000_000_000_000  # 0.005 PROS lifetime per sender (v2: no period)
VAULT_FUND = 5_000_000_000_000_000  # 0.005 PROS, same as v1
VAULT_MAX_GAS_PRICE = GWEI  # 1 gwei, same as v1 (verified on-chain before this run)


def artifact(name, contract):
    obj = json.loads((BASE / "out" / f"{name}.sol" / f"{contract}.json").read_text())
    return "0x" + obj["bytecode"]["object"].removeprefix("0x")


def main():
    out_file = BASE / "deployment-v2.json"
    key = load_key("TES")
    if out_file.exists():
        # Resume an interrupted run: never deploy a second v2, only finish
        # the steps not yet recorded.
        out = json.loads(out_file.read_text())
        print(f"RESUME v2 {out['policy_sponsor']['address']}", flush=True)
    else:
        out = {"at_wib": datetime.now(ZoneInfo("Asia/Jakarta")).strftime("%Y-%m-%d %H:%M:%S WIB"),
               "supersedes_v1": V1, "ping_target": PING_TARGET}
        out["tes_before"] = {"balance_wei": balance(TES), "nonce": nonce_of(TES)}
        print(f"TES before: {out['tes_before']}", flush=True)

    if "policy_sponsor" in out:
        sponsor_addr = out["policy_sponsor"]["address"]
    else:
        # SIMULATE deploy (eth_estimateGas executes the init code) before broadcast
        init = artifact("PolicySponsor", "PolicySponsor") + addr_word(REGISTRY).hex()
        est = int(rpc("eth_estimateGas", [{"from": TES, "data": init}, "latest"]), 16)
        print(f"simulate deploy: estimateGas={est} chain=688689 from={TES} "
              f"asset=PROS(testnet) fee~{est} wei @1gwei", flush=True)
        out["deploy_estimate_gas"] = est
        sponsor_addr, sponsor_tx, sponsor_rcpt = deploy_contract(key, init)
        out["policy_sponsor"] = {"address": sponsor_addr, "deploy_tx": sponsor_tx,
                                 "receipt": receipt_summary(sponsor_rcpt)}
        print(f"PolicySponsor v2: {sponsor_addr} tx {sponsor_tx} "
              f"status {sponsor_rcpt and sponsor_rcpt.get('status')}", flush=True)
        if not sponsor_rcpt or sponsor_rcpt.get("status") != "0x1":
            raise RuntimeError("PolicySponsor v2 deploy failed")
        # record immediately so a later failure cannot cause a double deploy
        out_file.write_text(json.dumps(out, indent=2, sort_keys=True) + "\n")

    def owner_call(label, data, value=0):
        field = f"{label}_tx"
        if field in out:
            print(f"{label}: already done {out[field]}", flush=True)
            return out[field]
        # simulate first: eth_call from the owner (with value) must not revert
        rpc("eth_call", [{"from": TES, "to": sponsor_addr, "data": data,
                          "value": hex(value)}, "latest"])
        h, r = send_plain(key, sponsor_addr, data, value=value)
        if not r or r.get("status") != "0x1":
            raise RuntimeError(f"{label} failed: tx {h} receipt {receipt_summary(r)}")
        print(f"{label}: {h}", flush=True)
        out[field] = h
        out_file.write_text(json.dumps(out, indent=2, sort_keys=True) + "\n")
        return h

    out["configure_tx"] = owner_call(
        "configure",
        call_data("configure(uint64,uint256,uint256)",
                  word(MAX_GAS_PER_TX) + word(MAX_FEE_CAP) + word(SENDER_BUDGET)))
    out["allow_target_tx"] = owner_call(
        "allow_target",
        call_data("setTargetAllowed(address,bool)", addr_word(PING_TARGET) + word(1)))
    out["restrict_selectors_tx"] = owner_call(
        "restrict_selectors",
        call_data("setSelectorRestricted(address,bool)", addr_word(PING_TARGET) + word(1)))
    ping_sel = selector("ping(uint256)")
    out["allow_ping_selector_tx"] = owner_call(
        "allow_ping_selector",
        call_data("setSelectorAllowed(address,bytes4,bool)",
                  addr_word(PING_TARGET) + ping_sel + b"\x00" * 28 + word(1)))
    out["set_vault_price_tx"] = owner_call(
        "set_vault_price",
        call_data("setVaultMaxGasPrice(uint256)", word(VAULT_MAX_GAS_PRICE)))
    out["fund_vault_tx"] = owner_call("fund_vault", call_data("fundVault()"), value=VAULT_FUND)

    # AUDIT: read everything back on-chain
    code = rpc("eth_getCode", [sponsor_addr, "latest"])
    ping_data = "0x" + (ping_sel + word(1)).hex()
    approve = simulate_willpay(sponsor_addr, TES, nonce_of(TES), 150_000, GWEI,
                               PING_TARGET, 0, ping_data)
    decline_target = simulate_willpay(sponsor_addr, TES, nonce_of(TES), 150_000, GWEI,
                                      "0x000000000000000000000000000000000000dEaD", 0, ping_data)
    decline_gas = simulate_willpay(sponsor_addr, TES, nonce_of(TES), MAX_GAS_PER_TX + 1, GWEI,
                                   PING_TARGET, 0, ping_data)
    out["verify"] = {
        "code_bytes": (len(code) - 2) // 2,
        "owner_is_tes": eth_call(sponsor_addr, call_data("owner()"))[-40:].lower() == TES[2:].lower(),
        "max_gas_per_tx": parse_words(eth_call(sponsor_addr, call_data("maxGasPerTx()")))[0],
        "max_fee_per_gas_cap_wei": parse_words(eth_call(sponsor_addr, call_data("maxFeePerGasCap()")))[0],
        "sender_budget_wei": parse_words(eth_call(sponsor_addr, call_data("senderBudgetWei()")))[0],
        "target_allowed": bool(parse_words(
            eth_call(sponsor_addr, call_data("allowedTarget(address)", addr_word(PING_TARGET))))[0]),
        "ping_selector_allowed": bool(parse_words(eth_call(
            sponsor_addr,
            call_data("allowedSelector(address,bytes4)",
                      addr_word(PING_TARGET) + ping_sel + b"\x00" * 28)))[0]),
        "vault_locked_wei": locked_of(sponsor_addr),
        "vault_max_gas_price_wei": parse_words(
            eth_call(REGISTRY, call_data("maxGasPriceOf(address)", addr_word(sponsor_addr))))[0],
        "willpay_approve_eth_call": approve,
        "willpay_decline_target_eth_call": decline_target,
        "willpay_decline_gas_cap_eth_call": decline_gas,
    }
    out["tes_after"] = {"balance_wei": balance(TES), "nonce": nonce_of(TES)}
    out["config"] = {
        "max_gas_per_tx": MAX_GAS_PER_TX,
        "max_fee_per_gas_cap_wei": MAX_FEE_CAP,
        "sender_budget_wei_lifetime": SENDER_BUDGET,
        "vault_fund_wei": VAULT_FUND,
        "vault_max_gas_price_wei": VAULT_MAX_GAS_PRICE,
        "water_level_wei_at_1_gwei": 1000 * 20_000_000 * GWEI,
    }
    out_file.write_text(json.dumps(out, indent=2, sort_keys=True) + "\n")
    print(json.dumps(out["verify"], indent=2), flush=True)
    print("REDEPLOY V2 DONE", flush=True)


if __name__ == "__main__":
    main()
