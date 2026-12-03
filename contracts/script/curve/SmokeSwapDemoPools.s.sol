// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {PropAMMDemoRouter} from "src/demo/PropAMMDemoRouter.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {DemoKit} from "./DemoKit.sol";

/// @notice One fill on each maker through the demo router: buy 1 dWETH from maker A
/// (exact output) and sell 1 dWETH to maker B (exact input), each at the hook's own quote.
contract SmokeSwapDemoPools is DemoKit {
    error QuoteMismatch();

    function run() external {
        Deployment memory d = _readDeployment();
        HookstreamCurveHook hook = HookstreamCurveHook(d.hook);
        PropAMMDemoRouter router = PropAMMDemoRouter(d.router);
        bool base0 = hook.getState(d.poolA).baseIsCurrency0;

        // Buying base pays quote: zeroForOne when quote is currency0.
        S.Quote memory buy = hook.quote(d.poolA, d.router, !base0, false, 1e18);
        S.Quote memory sell = hook.quote(d.poolB, d.router, base0, true, 1e18);
        vm.startBroadcast();
        router.swap(_key(d, FEE_A, SPACING_A), !base0, false, 1e18, uint128(buy.takerIn));
        router.swap(_key(d, FEE_B, SPACING_B), base0, true, 1e18, uint128(sell.takerOut));
        vm.stopBroadcast();
        if (hook.effectiveZ(d.poolA) != buy.positionAfter) revert QuoteMismatch();
        console2.log("maker A: bought 1 dWETH for dUSDC raw", buy.takerIn);
        console2.log("maker B: sold 1 dWETH for dUSDC raw", sell.takerOut);
    }
}
