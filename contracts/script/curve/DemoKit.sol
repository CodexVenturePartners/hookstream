// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {DemoCurvePresets} from "./DemoCurvePresets.sol";
import {DemoMakerProxy} from "./DemoMakerProxy.sol";

/// @notice Shared plumbing for the demo scripts: deployment file and full publications.
abstract contract DemoKit is Script {
    /// @dev Native PoolKey metadata only; the hook's curve sets the actual price.
    uint24 internal constant FEE_A = 0;
    int24 internal constant SPACING_A = 60;
    uint24 internal constant FEE_B = 3000;
    int24 internal constant SPACING_B = 120;

    struct Deployment {
        address poolManager;
        address hook;
        address mathEngine;
        address lens;
        address router;
        address base;
        address quote;
        address makerB;
        bytes32 poolA;
        bytes32 poolB;
    }

    function _file() internal view returns (string memory) {
        return string.concat(
            vm.projectRoot(), "/deployments/curve-demo-", vm.toString(block.chainid), ".json"
        );
    }

    function _readDeployment() internal view returns (Deployment memory d) {
        string memory json = vm.readFile(_file());
        d.poolManager = vm.parseJsonAddress(json, ".poolManager");
        d.hook = vm.parseJsonAddress(json, ".hook");
        d.mathEngine = vm.parseJsonAddress(json, ".mathEngine");
        d.lens = vm.parseJsonAddress(json, ".lens");
        d.router = vm.parseJsonAddress(json, ".router");
        if (vm.keyExistsJson(json, ".poolA")) {
            d.base = vm.parseJsonAddress(json, ".base");
            d.quote = vm.parseJsonAddress(json, ".quote");
            d.makerB = vm.parseJsonAddress(json, ".makerB");
            d.poolA = vm.parseJsonBytes32(json, ".poolA");
            d.poolB = vm.parseJsonBytes32(json, ".poolB");
        }
    }

    /// @dev Written only when the run broadcasts, so a dry run never leaves simulated
    /// addresses behind for the next script to read.
    function _writeDeployment(Deployment memory d) internal {
        if (!vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)
            && !vm.isContext(VmSafe.ForgeContext.ScriptResume)) {
            console2.log("dry run: deployment file not written");
            return;
        }
        string memory k = "deployment";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeAddress(k, "poolManager", d.poolManager);
        vm.serializeAddress(k, "hook", d.hook);
        vm.serializeAddress(k, "mathEngine", d.mathEngine);
        vm.serializeAddress(k, "lens", d.lens);
        string memory json = vm.serializeAddress(k, "router", d.router);
        if (d.poolA != bytes32(0)) {
            vm.serializeAddress(k, "base", d.base);
            vm.serializeAddress(k, "quote", d.quote);
            vm.serializeAddress(k, "makerB", d.makerB);
            vm.serializeBytes32(k, "poolA", d.poolA);
            json = vm.serializeBytes32(k, "poolB", d.poolB);
        }
        vm.writeJson(json, _file());
    }

    function _key(Deployment memory d, uint24 fee, int24 spacing)
        internal
        pure
        returns (PoolKey memory)
    {
        (address a, address b) = d.base < d.quote ? (d.base, d.quote) : (d.quote, d.base);
        return PoolKey(Currency.wrap(a), Currency.wrap(b), fee, spacing, IHooks(d.hook));
    }

    /// @notice Full publication of a preset from the broadcasting wallet.
    /// @dev Recenter puts z at `target - base stock`; Keep (target 0) leaves the recovered
    /// position.
    function _publish(
        HookstreamCurveHook hook,
        bytes32 id,
        uint8 presetId,
        CurveTypes.PositionMode mode,
        uint128 target
    ) internal {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks,
            CurveTypes.Controls memory controls) = DemoCurvePresets.preset(presetId);
        _publishModel(hook, id, bids, asks, controls, mode, target);
    }

    /// @notice Full publication of any shape. Sent straight to the hook when the broadcasting
    /// wallet is the pool's maker or keeper; otherwise through the pool's maker, which must
    /// then be a DemoMakerProxy this wallet owns (maker B once its keeper is another address).
    function _publishModel(
        HookstreamCurveHook hook,
        bytes32 id,
        CurveTypes.Segment[] memory bids,
        CurveTypes.Segment[] memory asks,
        CurveTypes.Controls memory controls,
        CurveTypes.PositionMode mode,
        uint128 target
    ) internal {
        S.State memory s = hook.getState(id);
        S.Envelope memory e;
        e.poolId = id;
        e.nonce = s.nonce + 1;
        e.expectedModelVersion = s.modelVersion;
        e.controlEpoch = s.controlEpoch;
        e.observedAt = uint40(block.timestamp);
        e.validUntil = uint40(block.timestamp + s.risk.maxModelAge);
        e.maxBase = type(uint128).max;
        e.maxQuote = type(uint128).max;
        (, address wallet,) = vm.readCallers();
        if (wallet == s.maker || wallet == s.keeper) {
            hook.publishModel(id, bids, asks, controls, target, mode, e);
        } else {
            DemoMakerProxy(s.maker).execute(
                address(hook),
                abi.encodeCall(hook.publishModel, (id, bids, asks, controls, target, mode, e))
            );
        }
    }

    function _baseStock(HookstreamCurveHook hook, bytes32 id) internal view returns (uint128) {
        S.State memory s = hook.getState(id);
        return s.baseIsCurrency0 ? s.stock0 : s.stock1;
    }
}
