#!/usr/bin/env python3
"""Construct an unsigned CREATE2 plan for the shared hook; never connects to a chain."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path

from eth_abi import encode
from eth_utils import is_address, keccak

# beforeInitialize | beforeAddLiquidity | beforeSwap | beforeSwapReturnDelta; the hook's
# constructor reverts for any other address flags.
HOOK_PERMISSION_BITS = 0x2888
ZERO_ADDRESS = "0x" + "00" * 20
IMMUTABLES = {"poolManager", "mathEngine"}


def plan(
    artifact: dict,
    manager: str,
    factory: str,
    *,
    permission_bits: int = 0x2888,
    maximum_attempts: int = 1_000_000,
    math_engine_artifact: dict | None = None,
) -> dict:
    if (
        not is_address(manager)
        or not is_address(factory)
        or ZERO_ADDRESS in (manager.lower(), factory.lower())
    ):
        raise ValueError("valid manager and CREATE2 factory addresses required")
    if permission_bits != HOOK_PERMISSION_BITS:
        raise ValueError("permission bits must equal the hook's fixed 0x2888 flags")
    constructors = [x for x in artifact["abi"] if x["type"] == "constructor"]
    if len(constructors) != 1 or [x["type"] for x in constructors[0]["inputs"]] != ["address"]:
        raise ValueError("shared hook constructor must bind only PoolManager")
    bytecode = artifact["bytecode"]
    runtime = artifact["deployedBytecode"]
    if bytecode.get("linkReferences") or runtime.get("linkReferences"):
        raise ValueError("linked artifact needs an explicit library deployment plan")
    creation = bytes.fromhex(bytecode["object"].removeprefix("0x")) + encode(["address"], [manager])
    init_hash = keccak(creation)
    if not 0 < permission_bits < 2**14 or not 0 < maximum_attempts <= 10_000_000:
        raise ValueError("invalid permission bits or bounded salt search")
    factory_bytes = bytes.fromhex(factory.removeprefix("0x"))
    for number in range(maximum_attempts):
        salt = number.to_bytes(32, "big")
        predicted = keccak(b"\xff" + factory_bytes + salt + init_hash)[12:]
        if int.from_bytes(predicted, "big") & 0x3FFF == permission_bits:
            break
    else:
        raise ValueError("no matching salt inside bounded search")
    immutable_references = runtime.get("immutableReferences", {})
    names = {}

    def visit(node):
        if isinstance(node, dict):
            if (
                node.get("nodeType") == "VariableDeclaration"
                and node.get("mutability") == "immutable"
            ):
                names[str(node["id"])] = node["name"]
            for value in node.values():
                visit(value)
        elif isinstance(node, list):
            for value in node:
                visit(value)

    visit(artifact.get("ast", {}))
    engine = "0x" + keccak(bytes.fromhex("d694" + predicted.hex() + "01"))[12:].hex()
    values = {"poolManager": manager, "mathEngine": engine}
    if {names.get(key) for key in immutable_references} != IMMUTABLES:
        raise ValueError("unknown or missing compiled immutable identities")
    if math_engine_artifact is None:
        raise ValueError("math engine artifact required for complete deployment identity")
    installed_runtime = bytearray.fromhex(runtime["object"].removeprefix("0x"))
    for identity, references in immutable_references.items():
        for reference in references:
            start, length = reference["start"], reference["length"]
            if length != 32 or start < 0 or start + length > len(installed_runtime):
                raise ValueError("unexpected immutable reference layout")
            installed_runtime[start : start + length] = encode(
                ["address"], [values[names[identity]]]
            )
    engine_hash = None
    if math_engine_artifact is not None:
        engine_runtime = math_engine_artifact["deployedBytecode"]
        if engine_runtime.get("immutableReferences") or engine_runtime.get("linkReferences"):
            raise ValueError("math engine must have fixed stateless runtime")
        engine_hash = (
            "0x" + keccak(bytes.fromhex(engine_runtime["object"].removeprefix("0x"))).hex()
        )
    if len(installed_runtime) > 24_576 or len(creation) > 49_152:
        raise ValueError("hook runtime or initcode exceeds EVM deployment limit")
    engine_creation = math_engine_artifact["bytecode"]["object"].removeprefix("0x").lower()
    if not engine_creation or engine_creation not in creation.hex():
        raise ValueError("math engine creation code is not embedded in the hook creation code")
    if math_engine_artifact is not None:
        engine_size = len(
            bytes.fromhex(math_engine_artifact["deployedBytecode"]["object"].removeprefix("0x"))
        )
        if engine_size > 24_576:
            raise ValueError("math engine runtime exceeds EVM deployment limit")
    return {
        "schema_version": "shared-curve-unsigned-deployment-plan-v1",
        "mode": "construct_only",
        "transaction_broadcast": False,
        "pool_manager": manager.lower(),
        "factory": factory.lower(),
        "permission_bits": permission_bits,
        "salt": "0x" + salt.hex(),
        "predicted_hook": "0x" + predicted.hex(),
        "creation_code": "0x" + creation.hex(),
        "creation_code_keccak": "0x" + init_hash.hex(),
        "runtime_template_keccak": "0x"
        + keccak(bytes.fromhex(runtime["object"].removeprefix("0x"))).hex(),
        "predicted_immutable_runtime_keccak": "0x" + keccak(installed_runtime).hex(),
        "runtime_bytes": len(installed_runtime),
        "initcode_bytes": len(creation),
        "hook_artifact_sha256": hashlib.sha256(
            json.dumps(artifact, sort_keys=True, separators=(",", ":")).encode()
        ).hexdigest(),
        "math_engine_artifact_sha256": hashlib.sha256(
            json.dumps(math_engine_artifact, sort_keys=True, separators=(",", ":")).encode()
        ).hexdigest()
        if math_engine_artifact
        else None,
        "math_engine_creation_code_keccak": "0x"
        + keccak(bytes.fromhex(math_engine_artifact["bytecode"]["object"].removeprefix("0x"))).hex()
        if math_engine_artifact
        else None,
        "math_engine_runtime_bytes": engine_size if math_engine_artifact else None,
        "math_engine": engine if math_engine_artifact is not None else None,
        "math_engine_runtime_keccak": engine_hash,
        "engine_derivation": "CREATE nonce1 from predicted hook"
        if math_engine_artifact is not None
        else None,
        "deployed_runtime_receipt_verified": False,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifact", type=Path, required=True)
    parser.add_argument("--pool-manager", required=True)
    parser.add_argument("--math-engine-artifact", type=Path)
    parser.add_argument("--factory", required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.output.exists():
        raise ValueError("new output required")
    engine = (
        json.loads(args.math_engine_artifact.read_text()) if args.math_engine_artifact else None
    )
    result = plan(
        json.loads(args.artifact.read_text()),
        args.pool_manager,
        args.factory,
        math_engine_artifact=engine,
    )
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps({key: value for key, value in result.items() if key != "creation_code"}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
