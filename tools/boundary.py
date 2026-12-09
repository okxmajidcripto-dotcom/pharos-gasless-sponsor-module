#!/usr/bin/env python3
"""Boundary checks A/B/C for the Track 2 submission, on Pharos Atlantic.

A  sponsored success: a 0x53 from TES to PingTarget.ping(1), paid by a
   protocol sponsor (the core challenge sponsor if it accepts our accounts,
   otherwise the warmup FaucetSponsor). Sender balance must not move; the
   sponsor vault settles gasUsed * effectiveGasPrice.
C  sponsored body revert: a 0x53 from TES to PingTarget.ping(0). The body
   reverts at application level; the payer still pays, the sender pays 0.
B  control: a plain EIP-1559 transaction from Account B to PingTarget.ping(7)
   with no sponsor. B pays its own gas; the call succeeds.

Results -> boundary-evidence.json. All amounts are testnet PHRS.
"""

import json
import sys
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

sys.path.insert(0, str(Path(__file__).resolve().parent))
from atlantic import (  # noqa: E402
    ADDRESSES, CORE, FAUCET, REGISTRY, addr_word, allowance_of, balance,
    call_data, estimate_sponsored_gas_limit, eth_call, load_key, locked_of,
    nonce_of, parse_words, receipt_summary, rpc, selector, send_plain,
    send_sponsored, simulate_willpay, word,
)

BASE = Path(__file__).resolve().parent.parent
TES = ADDRESSES["TES"]
B = ADDRESSES["B"]
GWEI = 1_000_000_000


def ping_data(v):
    return "0x" + (selector("ping(uint256)") + word(v)).hex()


def ping_count(target, who):
    return parse_words(eth_call(target, call_data("pingCount(address)", addr_word(who))))[0]


def locked_at(payer, block_number):
    res = rpc("eth_call", [{"to": REGISTRY, "data": call_data("lockedBalanceOf(address)", addr_word(payer))}, hex(block_number)])
    return parse_words(res)[0]


def try_allowance(sponsor, who):
    try:
        return allowance_of(sponsor, who)
    except Exception:
        return None


def sponsored_case(dep, sponsor, data, label):
    target = dep["ping_target"]["address"]
    key = load_key("TES")
    nonce = nonce_of(TES)
    est = estimate_sponsored_gas_limit(sponsor, TES, nonce, target, 0, data, GWEI)
    gas_limit = min(est["gas_limit"], 300_000)
    sim = simulate_willpay(sponsor, TES, nonce, gas_limit, GWEI, target, 0, data)
    bal_before = balance(TES)
    locked_before = locked_of(sponsor)
    allow_before = try_allowance(sponsor, TES)
    count_before = ping_count(target, TES)
    tx_hash, broadcast, receipt = send_sponsored(key, nonce, gas_limit, GWEI, target, 0, data, sponsor)
    bal_after = balance(TES)
    locked_after = locked_of(sponsor)
    count_after = ping_count(target, TES)
    vault_delta_at_block = None
    if receipt and receipt.get("blockNumber"):
        bn = int(receipt["blockNumber"], 16)
        vault_delta_at_block = locked_at(sponsor, bn - 1) - locked_at(sponsor, bn)
    return {
        "label": label, "sponsor": sponsor, "gas_estimate": est, "gas_limit": gas_limit,
        "willpay_simulation": sim, "hash": tx_hash, "broadcast": broadcast,
        "receipt": receipt_summary(receipt),
        "sender_balance_before_wei": bal_before, "sender_balance_after_wei": bal_after,
        "vault_locked_before_wei": locked_before, "vault_locked_after_wei": locked_after,
        "vault_delta_at_block_wei": vault_delta_at_block,
        "allowance_before_wei": allow_before, "allowance_after_wei": try_allowance(sponsor, TES),
        "ping_count_before": count_before, "ping_count_after": count_after,
    }


def main():
    dep = json.loads((BASE / "deployment.json").read_text())
    target = dep["ping_target"]["address"]
    ev = {"at_wib": datetime.now(ZoneInfo("Asia/Jakarta")).strftime("%Y-%m-%d %H:%M:%S WIB")}

    # ---- choose the protocol sponsor for A/C: core first, faucet as fallback
    nonce = nonce_of(TES)
    probe_core = simulate_willpay(CORE, TES, nonce, 200_000, GWEI, target, 0, ping_data(1))
    probe_faucet = simulate_willpay(FAUCET, TES, nonce, 200_000, GWEI, target, 0, ping_data(1))
    ev["sponsor_probes"] = {"core": probe_core, "faucet": probe_faucet}
    sponsor = CORE if probe_core.get("accepted") else FAUCET
    ev["sponsor_chosen"] = sponsor
    print(f"probes: core={probe_core.get('accepted')} faucet={probe_faucet.get('accepted')} -> sponsor {sponsor}", flush=True)

    # ---- Boundary A: sponsored success
    a = sponsored_case(dep, sponsor, ping_data(1), "A")
    a_ok = (
        a["receipt"] and a["receipt"]["status"] == "0x1"
        and a["sender_balance_after_wei"] == a["sender_balance_before_wei"]
        and a["ping_count_after"] == a["ping_count_before"] + 1
        and a["receipt"]["payer"] and a["receipt"]["payer"].lower() == sponsor.lower()
    )
    a["verdict"] = "BERHASIL" if a_ok else "GAGAL"
    ev["boundary_a"] = a
    print(f"A: {a['hash']} status {a['receipt'] and a['receipt']['status']} sender delta {a['sender_balance_after_wei'] - a['sender_balance_before_wei']} verdict {a['verdict']}", flush=True)

    # ---- Boundary C: sponsored, body reverts, payer still pays
    c = sponsored_case(dep, sponsor, ping_data(0), "C")
    expected_charge = (c["receipt"]["gasUsed"] or 0) * (c["receipt"]["effectiveGasPrice"] or 0) if c["receipt"] else None
    c["expected_payer_charge_wei"] = expected_charge
    c_ok = (
        c["receipt"] and c["receipt"]["status"] == "0x0"
        and c["sender_balance_after_wei"] == c["sender_balance_before_wei"]
        and c["ping_count_after"] == c["ping_count_before"]
        and c["vault_delta_at_block_wei"] is not None and expected_charge is not None
        and c["vault_delta_at_block_wei"] >= expected_charge
    )
    c["verdict"] = "BERHASIL" if c_ok else "GAGAL"
    ev["boundary_c"] = c
    print(f"C: {c['hash']} status {c['receipt'] and c['receipt']['status']} sender delta {c['sender_balance_after_wei'] - c['sender_balance_before_wei']} vault delta {c['vault_delta_at_block_wei']} expected {expected_charge} verdict {c['verdict']}", flush=True)

    # ---- Boundary B: control transaction, Account B pays its own gas
    b_key = load_key("B")
    b_before = balance(B)
    count_before = ping_count(target, B)
    h, r = send_plain(b_key, target, ping_data(7))
    b_after = balance(B)
    rs = receipt_summary(r)
    expected = (rs["gasUsed"] or 0) * (rs["effectiveGasPrice"] or 0) if rs else None
    b_ok = (
        rs and rs["status"] == "0x1" and expected is not None
        and b_before - b_after == expected
        and ping_count(target, B) == count_before + 1
    )
    ev["boundary_b"] = {
        "tx": h, "receipt": rs,
        "b_balance_before_wei": b_before, "b_balance_after_wei": b_after,
        "expected_gas_cost_wei": expected,
        "ping_count_before": count_before, "ping_count_after": ping_count(target, B),
        "verdict": "BERHASIL" if b_ok else "GAGAL",
    }
    print(f"B: {h} status {rs and rs['status']} paid {b_before - b_after} expected {expected} verdict {ev['boundary_b']['verdict']}", flush=True)

    (BASE / "boundary-evidence.json").write_text(json.dumps(ev, indent=2, sort_keys=True) + "\n")
    print("BOUNDARY DONE", flush=True)


if __name__ == "__main__":
    main()
