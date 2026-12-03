// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {DemoCurvePresets as P} from "./DemoCurvePresets.sol";
import {DemoKit} from "./DemoKit.sol";

/// @notice Republishes both demo pools from the one wallet (maker A, keeper of maker B).
/// A published quote lives at most maxModelAge (300 s), so run this before showing the pools.
/// @dev PRESET_A / PRESET_B pick the shapes (0 reference, 1 tight, 2 inventory_skew,
/// 3 piecewise_impact, 4 defensive, 5 recovery). RECENTER=true resets z to zero;
/// the default keeps the position the pools have recovered to.
contract RefreshDemoQuotes is DemoKit {
    function run() external {
        Deployment memory d = _readDeployment();
        HookstreamCurveHook hook = HookstreamCurveHook(d.hook);
        uint8 presetA = uint8(vm.envOr("PRESET_A", uint256(P.REFERENCE)));
        uint8 presetB = uint8(vm.envOr("PRESET_B", uint256(P.TIGHT)));
        CurveTypes.PositionMode mode = vm.envOr("RECENTER", false)
            ? CurveTypes.PositionMode.Recenter
            : CurveTypes.PositionMode.Keep;

        bool recenter = mode == CurveTypes.PositionMode.Recenter;
        // Keep takes no target; Recenter at the live base stock puts z at zero.
        uint128 targetA = recenter ? _baseStock(hook, d.poolA) : 0;
        uint128 targetB = recenter ? _baseStock(hook, d.poolB) : 0;
        vm.startBroadcast();
        _publish(hook, d.poolA, presetA, mode, targetA);
        _publish(hook, d.poolB, presetB, mode, targetB);
        vm.stopBroadcast();
        console2.log("pool A preset", P.name(presetA));
        console2.log("pool B preset", P.name(presetB));
        console2.log("valid until", block.timestamp + hook.getState(d.poolA).risk.maxModelAge);
    }
}
