#!/usr/bin/env python3
"""Compare the contracts deployed on Unichain Sepolia with this repository's own build.

Reads the runtime bytecode of the hook, the lens and the math engine from the chain and compares
each with its Foundry artifact, byte for byte. The bytes a constructor fills in (immutables, such
as the pool manager's address) are set to zero on both sides first, because they are not part of
the compiled code. Exits 0 only when all three are equal.

Run from the repository root after `FOUNDRY_PROFILE=shared_curve forge build` (in `contracts/`):

    python3 demo/curve-workbench/check-deployed.py

Standard library only. `--rpc` and `--out` override the node and the artifact folder.
"""

import argparse
import json
import sys
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CONTRACTS = {
    "hook": "HookstreamCurveHook",
    "lens": "HookstreamCurveLens",
    "mathEngine": "HookstreamCurveMathEngine",
}


def code_at(rpc: str, address: str) -> bytearray:
    body = {"jsonrpc": "2.0", "id": 1, "method": "eth_getCode", "params": [address, "latest"]}
    request = urllib.request.Request(
        rpc, data=json.dumps(body).encode(), headers={"content-type": "application/json"}
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return bytearray.fromhex(json.load(response)["result"][2:])


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--rpc", default="https://sepolia.unichain.org")
    parser.add_argument("--deployment", default=str(ROOT / "contracts/deployments/curve-demo-1301.json"))
    parser.add_argument("--out", default=None, help="Foundry artifact folder")
    args = parser.parse_args()

    folders = [Path(args.out)] if args.out else [ROOT / "contracts/out-shared-curve", ROOT / "contracts/out"]
    out = next((f for f in folders if (f / "HookstreamCurveHook.sol").is_dir()), None)
    if out is None:
        sys.exit("no build found: run `FOUNDRY_PROFILE=shared_curve forge build` in contracts/ first")
    deployment = json.loads(Path(args.deployment).read_text())

    equal = True
    for key, name in CONTRACTS.items():
        built = json.loads((out / f"{name}.sol" / f"{name}.json").read_text())["deployedBytecode"]
        local = bytearray.fromhex(built["object"][2:])
        chain = code_at(args.rpc, deployment[key])
        slots = [r for refs in (built.get("immutableReferences") or {}).values() for r in refs]
        for code in (local, chain):
            for r in slots:
                end = min(r["start"] + r["length"], len(code))
                code[r["start"]:end] = bytes(max(0, end - r["start"]))
        same = local == chain
        equal = equal and same
        print(
            f"{name} {deployment[key]}: {len(chain):,} bytes on chain, {len(local):,} built, "
            f"{len(slots)} constructor-set slots masked: {'equal' if same else 'DIFFERENT'}"
        )
    print("deployed code matches this build" if equal else "deployed code does NOT match this build")
    return 0 if equal else 1


if __name__ == "__main__":
    sys.exit(main())
