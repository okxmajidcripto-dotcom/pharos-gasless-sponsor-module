#!/usr/bin/env python3
"""Shared Atlantic helpers for the PolicySponsor module tooling.

Raw JSON-RPC over a keep-alive session through the egress proxy. Wallet keys
(TES + the challenge pack A/B/C) are loaded in-process for signing only and
are never printed or written anywhere by this module.
"""

import json
import os
import sys
import time
import urllib.request
from pathlib import Path

import requests
from eth_account import Account
from eth_utils import keccak, to_checksum_address
import rlp

sys.path.insert(0, str(Path.home() / "workspace" / "pharos"))
from tx53 import sign_sponsored_tx  # noqa: E402  (verified 0x53 encoder from the warmup)

RPC = "https://atlantic.dplabs-internal.com"
CHAIN_ID = 688689
EXPLORER = "https://atlantic.pharosscan.xyz"
REGISTRY = "0x6971878D08a820dCd2ac83a879752788aDE4F6C5"
FAUCET = "0x0873E89858D3B08da1B7Bd63a8846a12FfdB1356"
CORE = "0x78e4F60a08118F57b63f063bAC296cC38a4adA66"

ADDRESSES = {
    "TES": "0x567b74a69224f3d1d6e10cbea6196531849978ee",
    "A": "0x12641aB620e6B59917dA6e9e3332CB687d8dDF56",
    "B": "0x7f163709BC41aD44191e4A7F234Fb9D5AB3aE22e",
    "C": "0xdAe868CB4e2188a2BA0e4edA414954ba95732Bb4",
}

_proxy = (
    os.environ.get("HTTPS_PROXY")
    or os.environ.get("https_proxy")
    or os.environ.get("HTTP_PROXY")
    or os.environ.get("http_proxy")
)
_session = requests.Session()
if _proxy:
    _session.proxies.update({"http": _proxy, "https": _proxy})


class RpcError(Exception):
    def __init__(self, payload):
        self.payload = payload
        super().__init__(json.dumps(payload, sort_keys=True))


def rpc(method, params):
    body = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params}
    last = None
    for attempt in range(3):
        try:
            with _session.post(RPC, json=body, timeout=40) as r:
                payload = r.json()
            break
        except Exception as exc:  # transient transport error: retry with backoff
            last = exc
            time.sleep(2 * (attempt + 1))
    else:
        raise RpcError({"transport_error": str(last)})
    if "error" in payload:
        raise RpcError(payload["error"])
    return payload.get("result")


def rpc_raw(method, params):
    try:
        return {"result": rpc(method, params)}
    except RpcError as exc:
        return {"error": exc.payload}


# ---------------------------------------------------------------- keys

def load_key(role):
    """Return the private key hex for TES/A/B/C. In-process only."""
    if role == "TES":
        obj = json.loads((Path.home() / "workspace/test-wallet/test-wallet.json").read_text())
        key = obj.get("private_key_hex") or obj.get("private_key")
    else:
        env = {}
        for line in (Path.home() / "workspace/pharos/cohort_14.env").read_text().splitlines():
            line = line.strip()
            if "=" in line and not line.startswith("#"):
                k, v = line.split("=", 1)
                env[k.strip()] = v.strip()
        key = env[f"PRIVATE_KEY_{role}"]
    if not key:
        raise RuntimeError(f"key for {role} not found")
    acct = Account.from_key(key)
    if acct.address.lower() != ADDRESSES[role].lower():
        raise RuntimeError(f"key/address mismatch for {role}")
    return key


# ---------------------------------------------------------------- abi helpers

def selector(signature):
    return keccak(text=signature)[:4]


def word(value):
    return int(value).to_bytes(32, "big")


def addr_word(address):
    return b"\x00" * 12 + bytes.fromhex(address[2:])


def pad32(data):
    return data + b"\x00" * ((32 - len(data) % 32) % 32)


def call_data(signature, args=b""):
    return "0x" + (selector(signature) + args).hex()


def eth_call(to, data, from_addr=None, gas=None, gas_price=None, override=None):
    call = {"to": to, "data": data}
    if from_addr:
        call["from"] = from_addr
    if gas is not None:
        call["gas"] = hex(gas)
    if gas_price is not None:
        call["gasPrice"] = hex(gas_price)
    params = [call, "latest"]
    if override is not None:
        params.append(override)
    return rpc("eth_call", params)


def parse_words(result):
    raw = bytes.fromhex(result[2:])
    return [int.from_bytes(raw[i : i + 32], "big") for i in range(0, len(raw), 32)]


def balance(address):
    return int(rpc("eth_getBalance", [address, "latest"]), 16)


def nonce_of(address):
    return int(rpc("eth_getTransactionCount", [address, "latest"]), 16)


def locked_of(payer):
    return parse_words(eth_call(REGISTRY, call_data("lockedBalanceOf(address)", addr_word(payer))))[0]


def allowance_of(sponsor, account):
    res = eth_call(sponsor, call_data("allowanceOf(address)", addr_word(account)))
    w = parse_words(res)
    return w[0] if w else None


# ---------------------------------------------------------------- plain txs

def wait_receipt(tx_hash, timeout=120):
    deadline = time.time() + timeout
    while time.time() < deadline:
        receipt = rpc("eth_getTransactionReceipt", [tx_hash])
        if receipt:
            return receipt
        time.sleep(3)
    return None


def receipt_summary(receipt):
    if not receipt:
        return None
    return {
        "transactionHash": receipt.get("transactionHash"),
        "blockNumber": int(receipt["blockNumber"], 16) if receipt.get("blockNumber") else None,
        "status": receipt.get("status"),
        "gasUsed": int(receipt["gasUsed"], 16) if receipt.get("gasUsed") else None,
        "effectiveGasPrice": int(receipt["effectiveGasPrice"], 16)
        if receipt.get("effectiveGasPrice")
        else None,
        "from": receipt.get("from"),
        "to": receipt.get("to"),
        "type": receipt.get("type"),
        "payer": receipt.get("payer"),
        "logs_count": len(receipt.get("logs", [])),
    }


def send_plain(key, to, data="0x", value=0, gas_limit=None, max_fee=2_000_000_000, tip=0):
    """Send an EIP-1559 tx signed by `key`. Returns (hash, receipt)."""
    acct = Account.from_key(key)
    nonce = nonce_of(acct.address)
    if gas_limit is None:
        est = int(
            rpc(
                "eth_estimateGas",
                [{"from": acct.address, "to": to, "data": data, "value": hex(value)}, "latest"],
            ),
            16,
        )
        gas_limit = int(est * 1.3) + 5_000
    tx = {
        "chainId": CHAIN_ID,
        "nonce": nonce,
        "maxPriorityFeePerGas": tip,
        "maxFeePerGas": max_fee,
        "gas": gas_limit,
        "to": to_checksum_address(to),
        "value": value,
        "data": bytes.fromhex(data[2:]) if data != "0x" else b"",
        "accessList": [],
        "type": 2,
    }
    signed = Account.sign_transaction(tx, key)
    raw = "0x" + signed.raw_transaction.hex()
    tx_hash = rpc("eth_sendRawTransaction", [raw])
    receipt = wait_receipt(tx_hash)
    return tx_hash, receipt


def deploy_contract(key, bytecode_hex):
    """Deploy init bytecode. Returns (address, hash, receipt)."""
    acct = Account.from_key(key)
    nonce = nonce_of(acct.address)
    est = int(
        rpc("eth_estimateGas", [{"from": acct.address, "data": bytecode_hex}, "latest"]),
        16,
    )
    tx = {
        "chainId": CHAIN_ID,
        "nonce": nonce,
        "maxPriorityFeePerGas": 0,
        "maxFeePerGas": 2_000_000_000,
        "gas": int(est * 1.3) + 10_000,
        "value": 0,
        "data": bytes.fromhex(bytecode_hex[2:]),
        "accessList": [],
        "type": 2,
    }
    signed = Account.sign_transaction(tx, key)
    raw = "0x" + signed.raw_transaction.hex()
    tx_hash = rpc("eth_sendRawTransaction", [raw])
    receipt = wait_receipt(tx_hash)
    address = "0x" + keccak(rlp.encode([bytes.fromhex(acct.address[2:]), nonce]))[-20:].hex()
    if receipt and receipt.get("contractAddress"):
        address = receipt["contractAddress"]
    return address, tx_hash, receipt


# ---------------------------------------------------------------- sponsored (0x53)

def payment_context_calldata(sender, nonce, gas_limit, max_fee, tip, to, value, data):
    """ABI-encode ISponsor.willPay(PaymentContext) for an arbitrary sponsor contract."""
    sig = "willPay((uint256,address,uint64,uint64,uint256,uint256,(address,uint256,bytes)[],bytes))"
    sel = selector(sig)
    assert sel.hex() == "1e0cf379", sel.hex()
    data_bytes = bytes.fromhex(data[2:] if data.startswith("0x") else data)
    call_tuple = b"".join(
        [addr_word(to), word(value), word(96), word(len(data_bytes)), pad32(data_bytes)]
    )
    calls_tail = word(1) + word(32) + call_tuple
    payer_data = b""
    head = b"".join(
        [
            word(CHAIN_ID),
            addr_word(sender),
            word(nonce),
            word(gas_limit),
            word(max_fee),
            word(tip),
            word(256),
            word(256 + len(calls_tail)),
        ]
    )
    tup = head + calls_tail + word(len(payer_data)) + pad32(payer_data)
    return "0x" + (sel + word(32) + tup).hex()


def simulate_willpay(sponsor, sender, nonce, gas_limit, max_fee, to, value, data):
    calldata = payment_context_calldata(sender, nonce, gas_limit, max_fee, 0, to, value, data)
    override = {sender: {"balance": hex(10**18)}}
    try:
        result = eth_call(
            sponsor, calldata, from_addr=sender, gas=2_000_000, gas_price=max_fee, override=override
        )
        w = parse_words(result)
        return {"accepted": bool(w and w[0] == 1), "result": result}
    except RpcError as exc:
        return {"accepted": False, "error": exc.payload}


def calldata_gas(data):
    if isinstance(data, str):
        data = bytes.fromhex(data[2:] if data.startswith("0x") else data)
    return sum(4 if b == 0 else 16 for b in data)


def estimate_sponsored_gas_limit(sponsor, sender, nonce, to, value, data, max_fee):
    """Mirror the warmup's proven estimator: body estimate + authorization estimate."""
    try:
        body = int(rpc("eth_estimateGas", [{"from": sender, "to": to, "data": data, "value": hex(value)}, "latest"]), 16)
    except RpcError:
        body = 50_000
    ctx = payment_context_calldata(sender, nonce, 20_000_000, max_fee, 0, to, value, data)
    try:
        direct = int(
            rpc("eth_estimateGas", [{"from": sender, "to": sponsor, "data": ctx}, "latest"]),
            16,
        )
        authorization = max(0, direct - 21_000 - calldata_gas(bytes.fromhex(ctx[2:])))
    except RpcError:
        authorization = 100_000
    return {
        "gas_limit": ((body + authorization) * 12_500) // 10_000,
        "body_estimate": body,
        "authorization_estimate": authorization,
    }


def send_sponsored(key, nonce, gas_limit, max_fee, to, value, data, payer):
    tx = {
        "chainId": CHAIN_ID,
        "nonce": nonce,
        "maxPriorityFeePerGas": 0,
        "maxFeePerGas": max_fee,
        "gasLimit": gas_limit,
        "to": to_checksum_address(to),
        "value": value,
        "data": bytes.fromhex(data[2:]) if data != "0x" else b"",
        "accessList": [],
        "payer": payer,
        "payerData": b"",
    }
    signed = sign_sponsored_tx(tx, key)
    broadcast = rpc_raw("eth_sendRawTransaction", [signed["raw_hex"]])
    receipt = wait_receipt(signed["hash"]) if "result" in broadcast else None
    return signed["hash"], broadcast, receipt
