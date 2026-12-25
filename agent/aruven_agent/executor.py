"""Stage 5 — executor: the ONLY module that touches the executor private key.

It can only call AruvenVault.executeSwap — the vault's contract limits bound
what even a fully compromised executor can do (5% per trade, 2% daily loss,
1h cooldown, token whitelist, slippage floor).

Dry-run mode simulates fills without broadcasting.
"""
from __future__ import annotations

from typing import Optional

from .config import AgentConfig
from .screen import ChainClient
from .types import Execution, Proposal

# AruvenVault.executeSwap(address,address,uint256,uint256,address,bytes,bytes32)
EXECUTE_SWAP_SIG = "executeSwap(address,address,uint256,uint256,address,bytes,bytes32)"


def _selector(sig: str) -> str:
    from Crypto.Hash import keccak
    h = keccak.new(digest_bits=256)
    h.update(sig.encode())
    return h.hexdigest()[:8]


class Executor:
    def __init__(self, cfg: AgentConfig, chain: ChainClient, dry_run: bool = True):
        self.cfg = cfg
        self.chain = chain
        self.dry_run = dry_run
        self._nonce: Optional[int] = None

    def _addr(self, name: str) -> str:
        for t in self.cfg.strategy_tokens:
            if t.name == name:
                return t.address
        raise ValueError(f"unknown token: {name}")

    def _pad_addr(self, address: str) -> str:
        if not isinstance(address, str) or not address.startswith("0x") or len(address) != 42:
            raise ValueError(f"invalid EVM address: {address!r}")
        try:
            int(address[2:], 16)
        except ValueError as exc:
            raise ValueError(f"invalid EVM address: {address!r}") from exc
        return "00" * 12 + address[2:].lower()

    @staticmethod
    def _word(value: int) -> str:
        if not isinstance(value, int) or isinstance(value, bool) or not 0 <= value < 2**256:
            raise ValueError("ABI uint256 value out of range")
        return f"{value:064x}"

    def _build_calldata(self, prop: Proposal, reason_hash: str) -> str:
        router = self._router()
        token_in = self._addr(prop.token_in)
        token_out = self._addr(prop.token_out)

        router_sig = "swap(address,address,uint256,uint256,address)"
        router_data = (
            "0x" + _selector(router_sig)
            + self._pad_addr(token_in)
            + self._pad_addr(token_out)
            + self._word(prop.amount_in)
            + self._word(prop.expected_out)
            + self._pad_addr(self.cfg.vault_address)
        )

        reason = reason_hash.removeprefix("0x") if isinstance(reason_hash, str) else ""
        if len(reason) != 64:
            raise ValueError("reason_hash must be exactly 32 bytes")
        try:
            bytes.fromhex(reason)
        except ValueError as exc:
            raise ValueError("reason_hash must be hexadecimal") from exc

        # ABI head has seven 32-byte slots; bytes offset points to the tail.
        head = (
            self._pad_addr(token_in)
            + self._pad_addr(token_out)
            + self._word(prop.amount_in)
            + self._word(self._min_out(prop))
            + self._pad_addr(router)
            + self._word(7 * 32)
            + reason.lower()
        )
        return "0x" + _selector(EXECUTE_SWAP_SIG) + head + self._dynamic_bytes(router_data)

    def _dynamic_bytes(self, data_hex: str) -> str:
        if not isinstance(data_hex, str) or not data_hex.startswith("0x"):
            raise ValueError("dynamic ABI data must be 0x-prefixed hex")
        payload = data_hex[2:]
        if len(payload) % 2:
            raise ValueError("dynamic ABI data must have an even number of hex digits")
        try:
            bytes.fromhex(payload)
        except ValueError as exc:
            raise ValueError("dynamic ABI data must be hexadecimal") from exc
        length = len(payload) // 2
        padded = payload.ljust(((length + 31) // 32) * 64, "0")
        return self._word(length) + padded

    def _min_out(self, prop: Proposal) -> int:
        if not 0 <= prop.slippage_bps < 10_000:
            raise ValueError("slippage_bps must be between 0 and 9999")
        if prop.expected_out <= 0:
            raise ValueError("expected_out must be positive")
        return prop.expected_out * (10_000 - prop.slippage_bps) // 10_000

    def _router(self) -> str:
        # Router address comes from config env or strategy section (Phase 3 wiring)
        import os
        r = os.environ.get("ARUVEN_ROUTER")
        if not r:
            raise RuntimeError("ARUVEN_ROUTER not set (Phase 3 wiring pending)")
        return r

    def execute(self, prop: Proposal, reason_hash: str) -> Execution:
        if self.dry_run:
            return Execution(
                tx_hash="0x" + "0" * 63 + "d",
                amount_out=prop.expected_out,
                gas_used=0,
                success=True,
            )
        calldata = self._build_calldata(prop, reason_hash)
        # NOTE: real signing (RLP + EIP-1559) is wired in Phase 3 with the
        # backend's tx signer; the sandboxed agent never ships raw keys.
        raise NotImplementedError("live signing lands with the backend signer (Phase 3)")
