#!/usr/bin/env python3
"""On-chain policy evidence for the deployed PolicySponsor module.

Sends ordinary transactions that call `willPay` exactly the way the node does
(msg.sender == ctx.sender) and records accept/refuse outcomes, then attempts
one real 0x53 naming the module as payer — expected to be refused at
admission with errcode 164 (TX_SPONSOR_BELOW_WATER_LEVEL), because the
protocol water level at the minimum usable max gas price (1 gwei) is
1000 * 20,000,000 * 1 gwei = 20 PHRS and this deployment's vault holds the
0.005 PHRS the challenge accounts can spare. Results -> module-evidence.json.
"""

import json
import sys
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

sys.path.insert(0, str(Path(__file__).resolve().parent))
from atlantic import (  # noqa: E402
    ADDRESSES, REGISTRY, RpcError, addr_word, balance, call_data, eth_call,
    load_key, locked_of, nonce_of, parse_words, payment_context_calldata,
    receipt_summary, rpc, rpc_raw, selector, send_plain, send_sponsored, word,
)
from tx53 import sign_sponsored_tx  # noqa: E402

BASE = Path(__file__).resolve().parent.parent
TES = ADDRESSES["TES"]
A = ADDRESSES["A"]
GWEI = 1_000_000_000
GAS_LIMIT = 200_000


def ping_data(v):
    return "0x" + (selector("ping(uint256)") + word(v)).hex()


def spent(sponsor, who):
    return parse_words(eth_call(sponsor, call_data("senderSpentWei(address)", addr_word(who))))[0]


def willpay_tx(key, sponsor, sender, nonce, gas_limit, max_fee, to, value, data):
    """Ordinary tx calling sponsor.willPay(ctx) with msg.sender == ctx.sender."""
    cd = payment_context_calldata(sender, nonce, gas_limit, max_fee, 0, to, value, data)
    return send_plain(key, sponsor, cd, gas_limit=400_000)


def replay_reason(sponsor, sender, nonce, gas_limit, max_fee, to, value, data):
    """eth_call replay of the same context: returns the raw revert payload."""
    cd = payment_context_calldata(sender, nonce, gas_limit, max_fee, 0, to, value, data)
    try:
        eth_call(sponsor, cd, from_addr=sender, gas=2_000_000, gas_price=max_fee,
                 override={sender: {"balance": hex(10**18)}})
        return None
    except RpcError as exc:
        return exc.payload


def main():
    dep = json.loads((BASE / "deployment.json").read_text())
    sponsor = dep["policy_sponsor"]["address"]
    target = dep["ping_target"]["address"]
    tes_key = load_key("TES")
    a_key = load_key("A")
    ev = {"at_wib": datetime.now(ZoneInfo("Asia/Jakarta")).strftime("%Y-%m-%d %H:%M:%S WIB"),
          "sponsor": sponsor, "target": target, "cases": {}}
    print(f"module demo: sponsor {sponsor} target {target}", flush=True)

    # --- case 1: TES accept (ping(1) on the allowlisted target)
    before = spent(sponsor, TES)
    h, r = willpay_tx(tes_key, sponsor, TES, 0, GAS_LIMIT, GWEI, target, 0, ping_data(1))
    after = spent(sponsor, TES)
    ev["cases"]["accept_tes"] = {
        "tx": h, "receipt": receipt_summary(r),
        "spent_before_wei": before, "spent_after_wei": after,
        "verdict": "BERHASIL" if (r and r.get("status") == "0x1" and after - before == GAS_LIMIT * GWEI) else "GAGAL",
    }
    print(f"accept_tes {h} status {r and r.get('status')} spent {before}->{after}", flush=True)

    # --- case 2: A accept (per-sender budget isolation)
    before_a = spent(sponsor, A)
    before_tes = spent(sponsor, TES)
    h, r = willpay_tx(a_key, sponsor, A, 0, GAS_LIMIT, GWEI, target, 0, ping_data(1))
    ev["cases"]["accept_a"] = {
        "tx": h, "receipt": receipt_summary(r),
        "a_spent_before_wei": before_a, "a_spent_after_wei": spent(sponsor, A),
        "tes_spent_unchanged": spent(sponsor, TES) == before_tes,
        "verdict": "BERHASIL" if (r and r.get("status") == "0x1") else "GAGAL",
    }
    print(f"accept_a {h} status {r and r.get('status')}", flush=True)

    # --- case 3: over the per-tx gas cap (300,001 > 300,000 cap) -> Denied(GasCapExceeded)
    h, r = willpay_tx(tes_key, sponsor, TES, 0, 300_001, GWEI, target, 0, ping_data(1))
    ev["cases"]["deny_over_gas_cap"] = {
        "tx": h, "receipt": receipt_summary(r),
        "replay_revert": replay_reason(sponsor, TES, 0, 300_001, GWEI, target, 0, ping_data(1)),
        "verdict": "BERHASIL" if (r and r.get("status") == "0x0") else "GAGAL",
    }
    print(f"deny_over_gas_cap {h} status {r and r.get('status')}", flush=True)

    # --- case 4: target not on the allowlist (the registry itself) -> Denied(TargetNotAllowed)
    h, r = willpay_tx(tes_key, sponsor, TES, 0, GAS_LIMIT, GWEI, REGISTRY, 0, ping_data(1))
    ev["cases"]["deny_target_not_allowlisted"] = {
        "tx": h, "receipt": receipt_summary(r),
        "replay_revert": replay_reason(sponsor, TES, 0, GAS_LIMIT, GWEI, REGISTRY, 0, ping_data(1)),
        "verdict": "BERHASIL" if (r and r.get("status") == "0x0") else "GAGAL",
    }
    print(f"deny_target {h} status {r and r.get('status')}", flush=True)

    # --- case 5: circuit breaker: pause -> Denied(Paused) -> unpause
    h1, r1 = send_plain(tes_key, sponsor, call_data("setPaused(bool)", word(1)))
    h2, r2 = willpay_tx(tes_key, sponsor, TES, 0, GAS_LIMIT, GWEI, target, 0, ping_data(1))
    replay = replay_reason(sponsor, TES, 0, GAS_LIMIT, GWEI, target, 0, ping_data(1))
    h3, r3 = send_plain(tes_key, sponsor, call_data("setPaused(bool)", word(0)))
    ev["cases"]["deny_paused"] = {
        "pause_tx": h1, "denied_tx": h2, "receipt": receipt_summary(r2),
        "replay_revert": replay, "unpause_tx": h3,
        "verdict": "BERHASIL" if (r2 and r2.get("status") == "0x0" and r3 and r3.get("status") == "0x1") else "GAGAL",
    }
    print(f"deny_paused denied {h2} status {r2 and r2.get('status')}", flush=True)

    # --- case 6: a real 0x53 naming the module as payer.
    # The vault holds 0.005 PHRS; the water level at P = 1 gwei is 20 PHRS, so
    # admission must refuse before willPay is ever consulted.
    nonce = nonce_of(TES)
    tx = {
        "chainId": 688689, "nonce": nonce, "maxPriorityFeePerGas": 0,
        "maxFeePerGas": GWEI, "gasLimit": GAS_LIMIT, "to": target, "value": 0,
        "data": bytes.fromhex(ping_data(1)[2:]), "accessList": [],
        "payer": sponsor, "payerData": b"",
    }
    signed = sign_sponsored_tx(tx, tes_key)
    broadcast = rpc_raw("eth_sendRawTransaction", [signed["raw_hex"]])
    ev["cases"]["real_0x53_via_module"] = {
        "hash": signed["hash"], "broadcast": broadcast,
        "vault_locked_wei": locked_of(sponsor),
        "water_level_wei": 1000 * 20_000_000 * GWEI,
        "verdict": "BELUM — refused at admission (below water level); see BOUNDARY.md",
    }
    print(f"real_0x53_via_module broadcast: {json.dumps(broadcast)[:200]}", flush=True)

    ev["tes_final"] = {"balance_wei": balance(TES), "nonce": nonce_of(TES)}
    (BASE / "module-evidence.json").write_text(json.dumps(ev, indent=2, sort_keys=True) + "\n")
    print("MODULE DEMO DONE", flush=True)


if __name__ == "__main__":
    main()
