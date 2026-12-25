"""EIP-1559 transaction signer — the ONLY place the executor key is used.

Key lives in an env var, never in config files or the repo. Signing is offline
(rlp + ecdsa via stdlib + pycryptodome); broadcasting goes through the RPC.
"""
from __future__ import annotations

import os

from Crypto.Hash import keccak


class SignerError(Exception):
    pass


def keccak256(data: bytes) -> bytes:
    h = keccak.new(digest_bits=256)
    h.update(data)
    return h.digest()


# --- minimal RLP ---
def rlp_encode(item) -> bytes:
    if isinstance(item, int):
        if item == 0:
            payload = b""
        else:
            payload = item.to_bytes((item.bit_length() + 7) // 8, "big")
        return rlp_encode(payload)
    if isinstance(item, (bytes, bytearray)):
        data = bytes(item)
        if len(data) == 1 and data[0] < 0x80:
            return data
        return _rlp_len(len(data), 0x80) + data
    if isinstance(item, (list, tuple)):
        encoded = b"".join(rlp_encode(x) for x in item)
        return _rlp_len(len(encoded), 0xC0) + encoded
    raise SignerError(f"cannot rlp-encode {type(item)}")


def _rlp_len(length: int, offset: int) -> bytes:
    if length < 56:
        return bytes([offset + length])
    len_bytes = length.to_bytes((length.bit_length() + 7) // 8, "big")
    return bytes([offset + 55 + len(len_bytes)]) + len_bytes


class Signer:
    """Signs EIP-1559 (type-2) transactions."""

    def __init__(self, private_key_hex: str, chain_id: int):
        key = private_key_hex.removeprefix("0x").strip()
        if len(key) != 64:
            raise SignerError("private key must be 32 bytes hex")
        try:
            self._key = bytes.fromhex(key)
        except ValueError as exc:
            raise SignerError("private key must be hexadecimal") from exc
        if len(self._key) != 32:
            raise SignerError("private key must decode to exactly 32 bytes")
        if not isinstance(chain_id, int) or isinstance(chain_id, bool) or chain_id <= 0:
            raise SignerError("chain_id must be a positive integer")
        self.chain_id = chain_id
        self.address = self._derive_address(self._key)

    @staticmethod
    def _derive_address(priv: bytes) -> str:
        # secp256k1 public key via pycryptodome's ECC (standard curve params)
        # pycryptodome has no secp256k1; use a pure-python fallback
        from . import secp256k1
        pub = secp256k1.privkey_to_pubkey(priv)
        uncompressed = b"\x04" + pub
        h = keccak256(uncompressed[1:])
        return "0x" + h[-20:].hex()

    def sign_hash(self, msg_hash: bytes) -> tuple[int, int, int]:
        if not isinstance(msg_hash, bytes) or len(msg_hash) != 32:
            raise SignerError("message hash must be exactly 32 bytes")
        from . import secp256k1
        return secp256k1.sign(self._key, msg_hash)

    def sign_tx(self, tx: dict) -> str:
        """Sign an EIP-1559 type-2 transaction and return its raw hex encoding.

        The unsigned signing payload is keccak256(0x02 || RLP(fields 0..8)).
        Signed fields are [chainId, nonce, priorityFee, maxFee, gasLimit,
        to, value, data, accessList, yParity, r, s].
        """
        from . import secp256k1

        required = ("nonce", "to", "priority_fee", "max_fee", "gas_limit")
        if any(name not in tx for name in required):
            raise SignerError("missing required transaction field")

        chain_id = tx.get("chain_id", self.chain_id)
        nonce = tx["nonce"]
        priority_fee = tx["priority_fee"]
        max_fee = tx["max_fee"]
        gas_limit = tx["gas_limit"]
        value = tx.get("value", 0)

        for name, number in (
            ("chain_id", chain_id), ("nonce", nonce),
            ("priority_fee", priority_fee), ("max_fee", max_fee),
            ("gas_limit", gas_limit), ("value", value),
        ):
            if not isinstance(number, int) or isinstance(number, bool) or number < 0:
                raise SignerError(f"{name} must be a non-negative integer")
        if chain_id == 0 or gas_limit == 0:
            raise SignerError("chain_id and gas_limit must be positive")
        if chain_id != self.chain_id:
            raise SignerError("transaction chain_id does not match signer chain_id")
        if priority_fee > max_fee:
            raise SignerError("priority_fee cannot exceed max_fee")

        try:
            to_hex = tx["to"].removeprefix("0x")
            data_hex = tx.get("data", "0x").removeprefix("0x")
            if len(to_hex) != 40 or len(data_hex) % 2:
                raise ValueError("invalid address or odd-length data")
            to = bytes.fromhex(to_hex)
            data = bytes.fromhex(data_hex)
        except (AttributeError, TypeError, ValueError) as exc:
            raise SignerError("to must be a 20-byte address and data must be even-length hex") from exc

        access_list = tx.get("access_list", [])
        if not isinstance(access_list, (list, tuple)) or len(access_list) != 0:
            raise SignerError("non-empty access lists are not supported by this signer")

        unsigned_fields = [
            chain_id,
            nonce,
            priority_fee,
            max_fee,
            gas_limit,
            to,
            value,
            data,
            access_list,
        ]
        signing_hash = keccak256(b"\x02" + rlp_encode(unsigned_fields))
        r, signature_s, y_parity = secp256k1.sign(self._key, signing_hash)
        if y_parity not in (0, 1):
            raise SignerError("invalid ECDSA recovery parity")

        signed_fields = unsigned_fields + [y_parity, r, signature_s]
        raw = b"\x02" + rlp_encode(signed_fields)
        return "0x" + raw.hex()
