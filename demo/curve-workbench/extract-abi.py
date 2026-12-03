#!/usr/bin/env python3
"""Write src/abi.json: the ABI fragments and selectors the workbench uses.

Run from the repository root after `FOUNDRY_PROFILE=shared_curve forge build` has produced
contracts/out-shared-curve. Standard library only; event topics come from `cast keccak`.
"""

import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / "contracts/out-shared-curve"
WANT = {
    "HookstreamCurveHook": [
        "getState", "getModel", "quote", "publishModel", "updateReference", "effectiveZ", "poolKey",
        "createPool", "configureRisk", "fundPool", "resumePool",
    ],
    "HookstreamCurveLens": ["read", "quote"],
    "DemoSplitRouter": ["swapSplit"],
    "DemoTryItRouter": ["tryIt", "preview"],
    "MockERC20Decimals": ["balanceOf", "decimals", "symbol", "mint", "approve", "allowance"],
}
EVENTS = [
    "PoolCreated(bytes32,address,address,address,uint24,int24,bool)",
    "HookSwap(bytes32,address,int256,int256,uint24)",
    "CurveFill(bytes32,uint64,uint64,uint256,int128,address,uint256,address)",
]


def strip(value):
    if isinstance(value, dict):
        return {k: strip(v) for k, v in value.items() if k != "internalType"}
    if isinstance(value, list):
        return [strip(v) for v in value]
    return value


def main() -> None:
    result = {
        "_note": "Generated from Foundry artifacts by demo/curve-workbench/extract-abi.py; do not edit.",
        "functions": {},
        "events": {},
    }
    for contract, names in WANT.items():
        artifact = json.loads((OUT / f"{contract}.sol" / f"{contract}.json").read_text())
        ids = artifact["methodIdentifiers"]
        for name in names:
            (fragment,) = [x for x in artifact["abi"] if x.get("type") == "function" and x["name"] == name]
            (signature,) = [k for k in ids if k.startswith(name + "(")]
            result["functions"][f"{contract}.{name}"] = {
                "selector": "0x" + ids[signature],
                "inputs": fragment["inputs"],
                "outputs": fragment["outputs"],
            }
    hook = json.loads((OUT / "HookstreamCurveHook.sol/HookstreamCurveHook.json").read_text())
    for signature in EVENTS:
        name = signature.split("(")[0]
        (event,) = [x for x in hook["abi"] if x.get("type") == "event" and x["name"] == name]
        if signature != f"{name}({','.join(i['type'] for i in event['inputs'])})":
            raise SystemExit(f"{name}: the hook's event no longer matches {signature}")
        topic = subprocess.check_output(["cast", "keccak", signature], text=True).strip()
        result["events"][name] = {"topic": topic, "inputs": event["inputs"]}
    target = Path(__file__).resolve().parent / "src/abi.json"
    target.write_text(json.dumps(strip(result), indent=1) + "\n")
    print(f"wrote {target.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
