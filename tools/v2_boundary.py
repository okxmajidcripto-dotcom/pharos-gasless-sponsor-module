#!/usr/bin/env python3
"""Real 0x53 boundary proof through PolicySponsor v2 as payer (Atlantic testnet).

A: TES -> PingTarget.ping(1), payer PolicySponsor v2. Expect status 0x1,
   sender balance unchanged, vault settles gasUsed * effectiveGasPrice.
C: TES -> PingTarget.ping(0), payer PolicySponsor v2. Body reverts by design;
   expect status 0x0, sender balance unchanged, payer still pays, per-sender
   budget reservation still charged.

Refuses to run if v2-boundary-evidence.json already exists, so the proof can
never be broadcast twice by accident. No auto-rebroadcast on any error.
All amounts are testnet PROS; value is 0 in both transactions.
"""

import json
import sys
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

sys.path.insert(0, str(Path(__file__).resolve().parent))
import atlantic as a  # noqa: E402

BASE = Path(__file__).resolve().parent.parent
OUT = BASE / "v2-boundary-evidence.json"
V2 = "0x71714191AbF17099532D7d28D9acD83794EB362D"
PING = "0x736474a4dac89306d4d157b19f0c5f4ded0bb60b"
TES = a.ADDRESSES["TES"]
GWEI = 1_000_000_000


def now_wib():
    return datetime.now(ZoneInfo("Asia/Jakarta")).strftime("%Y-%m-%d %H:%M:%S WIB")


def words(sig, args=b"", to=V2):
    return a.parse_words(a.eth_call(to, a.call_data(sig, args)))


def ping_data(v):
    return "0x" + (a.selector("ping(uint256)") + a.word(v)).hex()


def ping_count():
    return a.parse_words(a.eth_call(PING, a.call_data("pingCount(address)", a.addr_word(TES))))[0]


def locked_at(block_number):
    res = a.rpc(
        "eth_call",
        [
            {"to": a.REGISTRY, "data": a.call_data("lockedBalanceOf(address)", a.addr_word(V2))},
            hex(block_number),
        ],
    )
    return a.parse_words(res)[0]


def state():
    return {
        "at_wib": now_wib(),
        "block": int(a.rpc("eth_blockNumber", []), 16),
        "chain_id": int(a.rpc("eth_chainId", []), 16),
        "vault_locked_wei": a.locked_of(V2),
        "vault_max_gas_price_wei": words("maxGasPriceOf(address)", a.addr_word(V2), a.REGISTRY)[0],
        "owner": "0x" + a.eth_call(V2, a.call_data("owner()"))[-40:],
        "paused": bool(words("paused()")[0]),
        "allow_value": bool(words("allowValue()")[0]),
        "max_gas_per_tx": words("maxGasPerTx()")[0],
        "max_fee_cap_wei": words("maxFeePerGasCap()")[0],
        "sender_budget_wei": words("senderBudgetWei()")[0],
        "target_allowed": bool(words("allowedTarget(address)", a.addr_word(PING))[0]),
        "selector_restricted": bool(words("selectorRestricted(address)", a.addr_word(PING))[0]),
        "ping_selector_allowed": bool(
            words(
                "allowedSelector(address,bytes4)",
                a.addr_word(PING) + a.selector("ping(uint256)") + b"\x00" * 28,
            )[0]
        ),
        "sender": TES,
        "sender_balance_wei": a.balance(TES),
        "sender_nonce": a.nonce_of(TES),
        "sender_spent_wei": words("senderSpentWei(address)", a.addr_word(TES))[0],
        "sender_tx_count": words("senderTxCount(address)", a.addr_word(TES))[0],
        "ping_count_tes": ping_count(),
    }


def check_policy(nonce, gas_limit, data):
    ctx = a.payment_context_calldata(TES, nonce, gas_limit, GWEI, 0, PING, 0, data)
    sel = a.selector(
        "checkPolicy((uint256,address,uint64,uint64,uint256,uint256,"
        "(address,uint256,bytes)[],bytes))"
    )
    calldata = "0x" + sel.hex() + ctx[10:]
    return a.parse_words(a.eth_call(V2, calldata, from_addr=TES, gas=2_000_000, gas_price=GWEI))


def run_case(label, value, expect_status, gas_limit_override=None):
    nonce = a.nonce_of(TES)
    data = ping_data(value)
    est = a.estimate_sponsored_gas_limit(V2, TES, nonce, PING, 0, data, GWEI)
    gas_limit = gas_limit_override or min(est["gas_limit"], 300_000)
    sim = a.simulate_willpay(V2, TES, nonce, gas_limit, GWEI, PING, 0, data)
    policy = check_policy(nonce, gas_limit, data)
    try:
        body = a.rpc("eth_call", [{"from": TES, "to": PING, "data": data}, "latest"])
    except a.RpcError as exc:
        body = {"error": exc.payload}
    pre = state()
    print(
        f"{label}: nonce={nonce} gas_limit={gas_limit} sim={sim} "
        f"checkPolicy={policy} body={body}",
        flush=True,
    )
    if not sim.get("accepted") or policy[0] != 1 or policy[1] != 0:
        raise RuntimeError(f"{label} simulation not clean, abort before broadcast: {sim} {policy}")
    if pre["vault_locked_wei"] < 20_000_000_000_000_000_000:
        raise RuntimeError(f"{label} vault below 20 PROS water level, abort")

    tx_hash, broadcast, receipt = a.send_sponsored(
        a.load_key("TES"), nonce, gas_limit, GWEI, PING, 0, data, V2
    )
    print(f"{label}: hash={tx_hash} broadcast={broadcast}", flush=True)
    if "result" not in broadcast or not receipt:
        raise RuntimeError(f"{label} broadcast/receipt failed, no rebroadcast: {broadcast}")

    post = state()
    bn = int(receipt["blockNumber"], 16)
    summary = a.receipt_summary(receipt)
    expected_charge = summary["gasUsed"] * summary["effectiveGasPrice"]
    case = {
        "label": label,
        "call": f"PingTarget.ping({value})",
        "payer": V2,
        "nonce": nonce,
        "gas_estimate": est,
        "gas_limit": gas_limit,
        "max_fee_per_gas_wei": GWEI,
        "value_wei": 0,
        "willpay_simulation": sim,
        "check_policy_words": policy,
        "body_eth_call": body,
        "pre": pre,
        "hash": tx_hash,
        "broadcast": broadcast,
        "receipt": summary,
        "receipt_logs": [
            {"address": log.get("address"), "topics": log.get("topics"), "data": log.get("data")}
            for log in receipt.get("logs", [])
        ],
        "post": post,
        "sender_balance_delta_wei": post["sender_balance_wei"] - pre["sender_balance_wei"],
        "sender_spent_delta_wei": post["sender_spent_wei"] - pre["sender_spent_wei"],
        "sender_tx_count_delta": post["sender_tx_count"] - pre["sender_tx_count"],
        "ping_count_delta": post["ping_count_tes"] - pre["ping_count_tes"],
        "vault_delta_latest_wei": pre["vault_locked_wei"] - post["vault_locked_wei"],
        "vault_delta_at_block_wei": locked_at(bn - 1) - locked_at(bn),
        "expected_payer_charge_wei": expected_charge,
    }
    ok = (
        summary["status"] == expect_status
        and summary["type"] == "0x53"
        and (summary["payer"] or "").lower() == V2.lower()
        and case["sender_balance_delta_wei"] == 0
        and case["sender_spent_delta_wei"] == gas_limit * GWEI
        and case["sender_tx_count_delta"] == 1
        and case["vault_delta_at_block_wei"] == expected_charge
    )
    if label.startswith("A"):
        ok = ok and case["ping_count_delta"] == 1
    else:
        ok = ok and case["ping_count_delta"] == 0
    case["verdict"] = "BERHASIL" if ok else "GAGAL"
    print(
        f"{label}: receipt={summary} sender_delta={case['sender_balance_delta_wei']} "
        f"spent_delta={case['sender_spent_delta_wei']} "
        f"vault_delta_block={case['vault_delta_at_block_wei']} "
        f"expected={expected_charge} verdict={case['verdict']}",
        flush=True,
    )
    return case


def main():
    if OUT.exists():
        # Resume path: the first A attempt (15 Dec 2026) ran out of gas at the
        # estimator's 90,387 limit (gasUsed == gasLimit, status 0x0) while C
        # succeeded. Retry A only, once, at 200,000 gas (inside the 300,000
        # policy cap); never re-run C or a successful A.
        evidence = json.loads(OUT.read_text())
        if evidence.get("boundary_a_v2_retry", {}).get("verdict") == "BERHASIL":
            raise RuntimeError("A retry already succeeded; refusing to broadcast again")
        if evidence.get("boundary_c_v2", {}).get("verdict") != "BERHASIL":
            raise RuntimeError("C not recorded BERHASIL; manual review before any resume")
        evidence["boundary_a_v2_retry"] = run_case("A_retry", 1, "0x1", gas_limit_override=200_000)
        evidence["post"] = state()
        evidence["verdict"] = (
            "BERHASIL"
            if evidence["boundary_a_v2_retry"]["verdict"] == "BERHASIL"
            and evidence["boundary_c_v2"]["verdict"] == "BERHASIL"
            else "GAGAL"
        )
        OUT.write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n")
        print(f"V2 BOUNDARY RESUME {evidence['verdict']} evidence={OUT}", flush=True)
        return
    evidence = {
        "at_wib": now_wib(),
        "chain": "Pharos Atlantic testnet",
        "chain_id": a.CHAIN_ID,
        "policy_sponsor_v2": V2,
        "registry": a.REGISTRY,
        "ping_target": PING,
        "sender": TES,
        "pre": state(),
    }
    print(json.dumps(evidence["pre"], indent=1), flush=True)
    evidence["boundary_a_v2"] = run_case("A", 1, "0x1")
    # Persist after A so an interruption can never cause a silent re-run of A.
    OUT.write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n")
    evidence["boundary_c_v2"] = run_case("C", 0, "0x0")
    evidence["post"] = state()
    evidence["verdict"] = (
        "BERHASIL"
        if evidence["boundary_a_v2"]["verdict"] == "BERHASIL"
        and evidence["boundary_c_v2"]["verdict"] == "BERHASIL"
        else "GAGAL"
    )
    OUT.write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n")
    print(f"V2 BOUNDARY {evidence['verdict']} evidence={OUT}", flush=True)


if __name__ == "__main__":
    main()
