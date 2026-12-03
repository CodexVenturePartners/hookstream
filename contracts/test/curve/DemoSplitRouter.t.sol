// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {PropAMMDemoRouter} from "src/demo/PropAMMDemoRouter.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {DemoSplitRouter} from "script/curve/DemoSplitRouter.sol";
import {CurvePoolTestBase} from "./helpers/CurvePoolTestBase.sol";

/// @dev Demo router only: one call, one unlock, a swap into each maker's pool, against the
/// real pinned PoolManager and the real hook.
contract DemoSplitRouterTest is CurvePoolTestBase {
    DemoSplitRouter internal demo;

    function setUp() public override {
        super.setUp();
        demo = new DemoSplitRouter(IPoolManager(address(manager)));
        base.approve(address(demo), type(uint256).max);
        quoteToken.approve(address(demo), type(uint256).max);
    }

    /// Both makers, all four modes: the taker pays and receives exactly the two hook quotes
    /// added together, each pool records one fill, and the hook emits one fill per maker.
    function testOneCallFillsBothMakersAtTheirHookQuotesInAllFourModes() public {
        for (uint256 i; i < 4; ++i) {
            bool sell = i & 1 == 0;
            bool exact = i & 2 == 0;
            bool direction = sell == _sellDirection(idA);
            uint128[2] memory amounts =
                sell == exact ? [uint128(3e18), uint128(2e18)] : [uint128(5_200e6), uint128(2_600e6)];
            S.Quote[2] memory q;
            q[0] = hook.quote(idA, address(demo), direction, exact, amounts[0]);
            q[1] = hook.quote(idB, address(demo), direction, exact, amounts[1]);
            uint64[2] memory fills = [hook.getState(idA).fillSequence, hook.getState(idB).fillSequence];
            DemoSplitRouter.Part[] memory parts = new DemoSplitRouter.Part[](2);
            parts[0] = DemoSplitRouter.Part(keyA, amounts[0], _limit(q[0], exact));
            parts[1] = DemoSplitRouter.Part(keyB, amounts[1], _limit(q[1], exact));

            (uint256 b0, uint256 q0) = (base.balanceOf(address(this)), quoteToken.balanceOf(address(this)));
            vm.recordLogs();
            demo.swapSplit(parts, direction, exact);
            assertEq(_hookSwaps(vm.getRecordedLogs()), 2, "one hook fill per maker");
            (uint256 b1, uint256 q1) = (base.balanceOf(address(this)), quoteToken.balanceOf(address(this)));

            uint256 takerIn = uint256(q[0].takerIn) + q[1].takerIn;
            uint256 takerOut = uint256(q[0].takerOut) + q[1].takerOut;
            if (sell) {
                assertEq(b0 - b1, takerIn);
                assertEq(q1 - q0, takerOut);
            } else {
                assertEq(q0 - q1, takerIn);
                assertEq(b1 - b0, takerOut);
            }
            assertEq(hook.getState(idA).fillSequence, fills[0] + 1);
            assertEq(hook.getState(idB).fillSequence, fills[1] + 1);
        }
        _assertClaims();
    }

    function testOnePartSettlesLikeTheSingleSwap() public {
        bool buy = !_sellDirection(idA);
        S.Quote memory q = hook.quote(idA, address(demo), buy, false, 1e18);
        DemoSplitRouter.Part[] memory parts = new DemoSplitRouter.Part[](1);
        parts[0] = DemoSplitRouter.Part(keyA, 1e18, uint128(q.takerIn));
        uint256 q0 = quoteToken.balanceOf(address(this));
        demo.swapSplit(parts, buy, false);
        assertEq(q0 - quoteToken.balanceOf(address(this)), q.takerIn);
        assertEq(hook.effectiveZ(idA), q.positionAfter);
        _assertClaims();
    }

    /// One part a single unit past its quote reverts the order and leaves both pools as they were.
    function testAnyPartMissingItsLimitRevertsTheWholeOrder() public {
        bool sell = _sellDirection(idA);
        S.Quote memory qa = hook.quote(idA, address(demo), sell, true, 3e18);
        S.Quote memory qb = hook.quote(idB, address(demo), sell, true, 2e18);
        (bytes32 hashA, bytes32 hashB) = (_poolHash(idA), _poolHash(idB));
        DemoSplitRouter.Part[] memory parts = new DemoSplitRouter.Part[](2);
        parts[0] = DemoSplitRouter.Part(keyA, 3e18, uint128(qa.takerOut));
        parts[1] = DemoSplitRouter.Part(keyB, 2e18, uint128(qb.takerOut + 1));
        vm.expectRevert();
        demo.swapSplit(parts, sell, true);

        qa = hook.quote(idA, address(demo), !sell, false, 3e18);
        qb = hook.quote(idB, address(demo), !sell, false, 2e18);
        parts[0] = DemoSplitRouter.Part(keyA, 3e18, uint128(qa.takerIn - 1));
        parts[1] = DemoSplitRouter.Part(keyB, 2e18, uint128(qb.takerIn));
        vm.expectRevert();
        demo.swapSplit(parts, !sell, false);

        assertEq(_poolHash(idA), hashA);
        assertEq(_poolHash(idB), hashB);
    }

    function testEmptyZeroAndMixedPairOrdersRevert() public {
        DemoSplitRouter.Part[] memory parts = new DemoSplitRouter.Part[](0);
        vm.expectRevert(DemoSplitRouter.NoParts.selector);
        demo.swapSplit(parts, true, true);

        parts = new DemoSplitRouter.Part[](2);
        parts[0] = DemoSplitRouter.Part(keyA, 1e18, 0);
        parts[1] = DemoSplitRouter.Part(keyB, 0, 0);
        vm.expectRevert(PropAMMDemoRouter.ZeroAmount.selector);
        demo.swapSplit(parts, true, true);

        PoolKey memory other = keyB;
        other.currency1 = Currency.wrap(address(0x3000));
        parts[1] = DemoSplitRouter.Part(other, 1e18, 0);
        vm.expectRevert(DemoSplitRouter.DifferentPair.selector);
        demo.swapSplit(parts, true, true);
    }

    function testInheritedSingleSwapStillSettlesAtHookQuote() public {
        bool sell = _sellDirection(idB);
        S.Quote memory q = hook.quote(idB, address(demo), sell, true, 1e18);
        uint256 q0 = quoteToken.balanceOf(address(this));
        demo.swap(keyB, sell, true, 1e18, uint128(q.takerOut));
        assertEq(quoteToken.balanceOf(address(this)) - q0, q.takerOut);
        _assertClaims();
    }

    function _limit(S.Quote memory q, bool exact) private pure returns (uint128) {
        return uint128(exact ? q.takerOut : q.takerIn);
    }

    function _hookSwaps(Vm.Log[] memory logs) private view returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == HookstreamCurveHook.HookSwap.selector) {
                ++n;
            }
        }
    }
}
