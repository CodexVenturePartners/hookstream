// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {CurveTypes} from "../../src/libraries/CurveTypes.sol";
import {CurveControls} from "../../src/libraries/CurveControls.sol";
import {CurveRecovery} from "../../src/libraries/CurveRecovery.sol";
import {
    HookstreamParametricCurveMath as CurveMath
} from "../../src/libraries/HookstreamParametricCurveMath.sol";
import {CurveSpikeHarness, CurveSpike8, CurveSpike16} from "./helpers/CurveSpikeHarness.sol";

contract CurveMathSpikeTest is Test {
    uint256 constant WAD = 1e18;

    function controls(uint64 rate) internal pure returns (CurveTypes.Controls memory) {
        return CurveTypes.Controls(2600e18, 0, 0, 0, rate);
    }

    function fixture()
        internal
        pure
        returns (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask)
    {
        bid = new CurveTypes.Segment[](1);
        ask = new CurveTypes.Segment[](1);
        bid[0] = CurveTypes.Segment(-10e18, 10e18, 9975e14, 10_015e14);
        ask[0] = CurveTypes.Segment(-10e18, 10e18, 9985e14, 10_025e14);
    }

    function deployFixture(uint64 rate) internal returns (CurveSpike8 hook) {
        vm.warp(100);
        hook = new CurveSpike8();
        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = fixture();
        hook.publishModel(bid, ask, controls(rate), 100e18, 1000, CurveTypes.PositionMode.Recenter);
    }

    function testWorkedRoundtrip13013And13000() public {
        CurveSpike8 hook = deployFixture(0);
        (, uint256 cost,) = hook.swap(true, true, 5e18, false);
        (, uint256 payout,) = hook.swap(false, true, 5e18, false);
        assertEq(cost, 13_013e6);
        assertEq(payout, 13_000e6);
        assertEq(int256(hook.effectiveZ()), 0);
    }

    function testRecovery15To11To5WithoutBrainTransaction() public {
        CurveSpike8 hook = deployFixture(5e17);
        hook.swap(true, true, 5e18, false);
        assertEq(int256(hook.effectiveZ()), 5e18);
        vm.warp(104);
        assertEq(int256(hook.effectiveZ()), 3e18);
        (, uint256 cost,) = hook.quote(true, true, 1e18, false);
        assertEq(cost, 2_603_120_000); // +11 bp initial, +12 bp average over 1 WETH.
        vm.warp(110);
        assertEq(int256(hook.effectiveZ()), 0);
        (, cost,) = hook.quote(true, true, 1e18, false);
        assertEq(cost, 2_601_560_000); // +5 bp initial, +6 bp average.
    }

    function testRateZeroExactParityAfterElapsedTime() public {
        CurveSpike8 hook = deployFixture(0);
        hook.swap(true, true, 5e18, false);
        vm.warp(500);
        assertEq(int256(hook.effectiveZ()), 5e18);
        (, uint256 cost,) = hook.quote(true, true, 1e18, false);
        assertEq(cost, 2_604_160_000);
    }

    function testSameTimestampQuoteAndFillWithRecovery() public {
        CurveSpike8 hook = deployFixture(5e17);
        hook.swap(true, true, 5e18, false);
        vm.warp(104);
        (uint256 qb, uint256 qq,) = hook.quote(true, true, 2e18, false);
        (uint256 fb, uint256 fq,) = hook.swap(true, true, 2e18, false);
        assertEq(qb, fb);
        assertEq(qq, fq);
        assertEq(int256(hook.effectiveZ()), 5e18);
    }

    function testRecoveryDoesNotTouchInventoryBudgetsOrIdentities() public {
        CurveSpike8 hook = deployFixture(5e17);
        hook.swap(true, true, 5e18, false);
        bytes32 before_ = keccak256(
            abi.encode(
                hook.baseStock(),
                hook.quoteStock(),
                hook.baseDebt(),
                hook.quoteDebt(),
                hook.nonce(),
                hook.modelVersion(),
                hook.fillSequence(),
                hook.controlsWord(),
                hook.shapeHash()
            )
        );
        vm.warp(104);
        hook.checkpoint();
        bytes32 after_ = keccak256(
            abi.encode(
                hook.baseStock(),
                hook.quoteStock(),
                hook.baseDebt(),
                hook.quoteDebt(),
                hook.nonce(),
                hook.modelVersion(),
                hook.fillSequence(),
                hook.controlsWord(),
                hook.shapeHash()
            )
        );
        assertEq(before_, after_);
        assertEq(int256(hook.effectiveZ()), 3e18);
    }

    function testExpiredPausedAndCancelledFreezeAndReject() public {
        for (uint256 mode; mode < 3; ++mode) {
            CurveSpike8 hook = deployFixture(5e17);
            hook.swap(true, true, 5e18, false);
            vm.warp(104);
            if (mode == 0) {
                hook.updateReference(controls(5e17), 100e18, 108, CurveTypes.PositionMode.Recenter);
            } else if (mode == 1) {
                hook.pause();
            } else {
                hook.cancel();
            }
            vm.warp(108);
            int128 frozen = hook.effectiveZ();
            vm.warp(500);
            assertEq(int256(hook.effectiveZ()), int256(frozen));
            vm.expectRevert(CurveSpikeHarness.Inactive.selector);
            hook.quote(true, true, 1e18, false);
            vm.expectRevert(CurveSpikeHarness.Inactive.selector);
            hook.swap(true, true, 1e18, false);
        }
    }

    function testFastTargetUsesLiveInventoryAndPreservesShapeAndDebt() public {
        CurveSpike8 hook = deployFixture(5e17);
        hook.swap(true, true, 5e18, false);
        bytes32 shape = hook.shapeHash();
        uint128 debt = hook.baseDebt();
        uint64 version = hook.modelVersion();
        vm.warp(104);
        CurveTypes.Controls memory c = controls(1e17);
        c.extraSpreadBid = 100;
        c.extraSpreadAsk = 200;
        hook.updateReference(c, 97e18, 1000, CurveTypes.PositionMode.Recenter);
        assertEq(int256(hook.effectiveZ()), 2e18);
        assertEq(hook.baseStock(), 95e18);
        assertEq(hook.baseDebt(), debt);
        assertEq(hook.modelVersion(), version);
        assertEq(hook.shapeHash(), shape);
        assertEq(CurveControls.unpack(hook.controlsWord()).recoveryRate, 1e17);
    }

    function testExplicitControlWordAndOwnerBounds() public {
        CurveTypes.Controls memory c = CurveTypes.Controls(2600e18, -123, 456, 789, 5e17);
        uint256 word = CurveControls.pack(c, 456, 789, 5e17);
        assertEq(keccak256(abi.encode(CurveControls.unpack(word))), keccak256(abi.encode(c)));
        assertEq(word >> 192, 5e17);
        c.extraSpreadBid = 1_000_000;
        vm.expectRevert(CurveControls.InvalidControls.selector);
        this.pack(c, 1_000_000, 789, 5e17);
        c.extraSpreadBid = 456;
        vm.expectRevert(CurveControls.InvalidControls.selector);
        this.pack(c, 456, 789, 0);
    }

    function testExtraSpreadWidensBothSidesAndCannotMaskIntrinsicCrossing() public {
        CurveSpike8 hook = deployFixture(0);
        (, uint256 oldAsk,) = hook.quote(true, true, 1e18, false);
        (, uint256 oldBid,) = hook.quote(false, true, 1e18, false);
        CurveTypes.Controls memory c = controls(0);
        c.extraSpreadBid = 1000;
        c.extraSpreadAsk = 2000;
        hook.updateReference(c, hook.baseStock(), 1000, CurveTypes.PositionMode.Recenter);
        (, uint256 newAsk,) = hook.quote(true, true, 1e18, false);
        (, uint256 newBid,) = hook.quote(false, true, 1e18, false);
        assertGe(newAsk, oldAsk);
        assertLe(newBid, oldBid);
        c.extraSpreadBid = 0;
        c.extraSpreadAsk = 0;
        hook.updateReference(c, hook.baseStock(), 1000, CurveTypes.PositionMode.Recenter);
        (, newAsk,) = hook.quote(true, true, 1e18, false);
        (, newBid,) = hook.quote(false, true, 1e18, false);
        assertEq(newAsk, oldAsk);
        assertEq(newBid, oldBid);

        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = fixture();
        bid[0].leftFactorX18 = 2e18;
        bid[0].rightFactorX18 = 3e18;
        c.extraSpreadBid = 900_000;
        c.extraSpreadAsk = 900_000;
        uint128 currentBase = hook.baseStock();
        vm.expectRevert(CurveMath.InvalidModel.selector);
        hook.publishModel(bid, ask, c, currentBase, 1000, CurveTypes.PositionMode.Recenter);
    }

    function pack(CurveTypes.Controls memory c, uint32 maxBid, uint32 maxAsk, uint64 maxRate)
        external
        pure
        returns (uint256)
    {
        return CurveControls.pack(c, maxBid, maxAsk, maxRate);
    }

    function testRecoverySaturatesBothSignsAndMinInt128() public pure {
        CurveTypes.RecoveryAnchor memory a =
            CurveTypes.RecoveryAnchor(5e18, 100, 1000, false, false);
        assertEq(int256(CurveRecovery.effectiveZ(a, 5e17, 110)), 0);
        a.z = -5e18;
        assertEq(int256(CurveRecovery.effectiveZ(a, 5e17, 110)), 0);
        a.z = type(int128).min;
        int128 z = CurveRecovery.effectiveZ(a, type(uint64).max, 1000);
        assertTrue(z <= 0 && z >= a.z);
    }

    function testClosedFormMatchesBoundedSearchBothDiscriminants() public pure {
        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = fixture();
        for (uint256 i = 1; i <= 20; ++i) {
            uint256 specified = i * 1000e6;
            for (uint256 direction; direction < 2; ++direction) {
                bool buy = direction == 0;
                CurveTypes.Segment[] memory side = buy ? ask : bid;
                CurveMath.Pricing memory price = CurveMath.pricing(controls(0), 18, 6, buy);
                (uint256 a, bool usedFallback) =
                    CurveMath.inverseQuote(side, 0, specified, buy, price, false);
                (uint256 b,) = CurveMath.inverseQuote(side, 0, specified, buy, price, true);
                assertEq(a, b);
                assertFalse(usedFallback);
            }
        }
    }

    function testFlatAndJumpDirectionalKnot() public pure {
        CurveTypes.Segment[] memory s = new CurveTypes.Segment[](2);
        s[0] = CurveTypes.Segment(0, 1e18, 1e18, 1e18);
        s[1] = CurveTypes.Segment(1e18, 2e18, 2e18, 3e18);
        CurveTypes.Controls memory c = CurveTypes.Controls(1e18, 0, 0, 0, 0);
        CurveMath.Pricing memory price = CurveMath.pricing(c, 18, 6, true);
        assertEq(CurveMath.quoteBase(s, 0, 2e18, true, price), 3_500_000);
        assertEq(CurveMath.quoteBase(s, 1e18, 1e18, true, price), 2_500_000);
        assertEq(CurveMath.quoteBase(s, 1e18, 1e18, false, price), 1_000_000);
    }

    function testFreshPublicationDoesNotCreditExpiredElapsedTime() public {
        CurveSpike8 hook = deployFixture(5e17);
        hook.swap(true, true, 5e18, false);
        hook.updateReference(controls(5e17), 100e18, 104, CurveTypes.PositionMode.Recenter);
        vm.warp(500);
        assertEq(int256(hook.effectiveZ()), 3e18);
        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = fixture();
        hook.publishModel(bid, ask, controls(5e17), 97e18, 1000, CurveTypes.PositionMode.Recenter);
        assertEq(int256(hook.effectiveZ()), 2e18);
        vm.warp(501);
        assertEq(int256(hook.effectiveZ()), 15e17);
    }

    function testFuzzRecoveryNeverCrossesAndCheckpointCompositionAgrees(
        int128 z,
        uint64 rate,
        uint40 rawElapsed
    ) public pure {
        uint40 elapsed = uint40(bound(rawElapsed, 0, 1_000_000));
        CurveTypes.RecoveryAnchor memory a =
            CurveTypes.RecoveryAnchor(z, 100, 1_000_101, false, false);
        int128 recovered = CurveRecovery.effectiveZ(a, rate, 100 + elapsed);
        assertEq(int256(CurveRecovery.effectiveZ(a, 0, 100 + elapsed)), int256(z));
        if (z >= 0) assertTrue(recovered >= 0 && recovered <= z);
        else assertTrue(recovered <= 0 && recovered >= z);
        uint40 halfway = 100 + elapsed / 2;
        a.z = CurveRecovery.effectiveZ(a, rate, halfway);
        a.lastTouched = halfway;
        assertEq(int256(CurveRecovery.effectiveZ(a, rate, 100 + elapsed)), int256(recovered));
    }

    function testPrototypeNumericBoundaryUsesBoundedFallback() public pure {
        uint128 span = uint128(CurveMath.MAX_SPAN);
        uint128 factor = uint128(CurveMath.MAX_FACTOR);
        CurveTypes.Segment[] memory side = new CurveTypes.Segment[](1);
        side[0] = CurveTypes.Segment(0, int128(span), factor / 2 + 1, factor);
        CurveMath.validateSide(side, 8);
        CurveTypes.Controls memory c = CurveTypes.Controls(1e18, 0, 0, 0, 0);
        for (uint256 direction; direction < 2; ++direction) {
            bool buy = direction == 0;
            int128 z = buy ? int128(0) : int128(span);
            CurveMath.Pricing memory price = CurveMath.pricing(c, 18, 6, buy);
            uint256 full = CurveMath.quoteBase(side, z, span, buy, price);
            (uint256 q, bool usedFallback) =
                CurveMath.inverseQuote(side, z, full - 1, buy, price, false);
            (uint256 oracle,) = CurveMath.inverseQuote(side, z, full - 1, buy, price, true);
            assertEq(q, oracle);
            assertTrue(usedFallback);
        }
    }

    function testGasEightAndSixteenRecoveryOn() public {
        _measure(new CurveSpike8(), 8);
        _measure(new CurveSpike16(), 16);
    }

    function _measure(CurveSpikeHarness hook, uint256 count) internal {
        vm.warp(100);
        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = manyPieces(count);
        CurveTypes.Controls memory c = controls(5e17);
        vm.cool(address(hook));
        uint256 before_ = gasleft();
        hook.publishModel(bid, ask, c, 100e18, 1000, CurveTypes.PositionMode.Recenter);
        emit log_named_uint(
            string.concat(vm.toString(count), ".full_update_fresh"), before_ - gasleft()
        );
        vm.cool(address(hook));
        before_ = gasleft();
        hook.publishModel(bid, ask, c, 100e18, 1000, CurveTypes.PositionMode.Recenter);
        emit log_named_uint(
            string.concat(vm.toString(count), ".full_update_replace"), before_ - gasleft()
        );
        hook.swap(true, true, 1e18, false);
        vm.warp(101);
        c.referenceX18 += 1;
        c.tiltPpm = 1;
        c.extraSpreadBid = 100;
        c.extraSpreadAsk = 200;
        c.recoveryRate = 4e17;
        uint128 liveBase = hook.baseStock();
        vm.cool(address(hook));
        before_ = gasleft();
        hook.updateReference(c, liveBase, 1000, CurveTypes.PositionMode.Recenter);
        emit log_named_uint(string.concat(vm.toString(count), ".fast_update"), before_ - gasleft());
        uint256 worst;
        uint256 fallbackWorst;
        for (uint256 mode; mode < 4; ++mode) {
            bool buy = mode < 2;
            bool baseSpecified = mode % 2 == 0;
            uint128 target = buy
                ? hook.baseStock() - uint128(count / 2 * 1e18)
                : hook.baseStock() + uint128(count / 2 * 1e18);
            hook.updateReference(c, target, 1000, CurveTypes.PositionMode.Recenter);
            vm.warp(block.timestamp + 1);
            uint256 snapshot = vm.snapshotState();
            uint256 amount = count * 1e18 - c.recoveryRate;
            if (!baseSpecified) {
                (, amount,) = hook.quote(buy, true, amount, false);
                --amount;
            }
            vm.cool(address(hook));
            before_ = gasleft();
            hook.swap(buy, baseSpecified, amount, false);
            uint256 used = before_ - gasleft();
            if (used > worst) worst = used;
            assertTrue(vm.revertToState(snapshot));
            snapshot = vm.snapshotState();
            vm.cool(address(hook));
            before_ = gasleft();
            hook.swap(buy, baseSpecified, amount, true);
            used = before_ - gasleft();
            if (used > fallbackWorst) fallbackWorst = used;
            assertTrue(vm.revertToState(snapshot));
        }
        emit log_named_uint(string.concat(vm.toString(count), ".worst_swap_default"), worst);
        emit log_named_uint(
            string.concat(vm.toString(count), ".worst_swap_forced_fallback"), fallbackWorst
        );
        emit log_named_uint(
            string.concat(vm.toString(count), ".runtime_bytes"), address(hook).code.length
        );
    }

    function manyPieces(uint256 count)
        internal
        pure
        returns (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask)
    {
        bid = new CurveTypes.Segment[](count);
        ask = new CurveTypes.Segment[](count);
        int128 first = -int128(int256(count / 2 * 1e18));
        for (uint256 i; i < count; ++i) {
            int128 left = first + int128(int256(i * 1e18));
            uint128 base = uint128(1e18 + uint256(int256(left + 10e18)) * 2e14 / 1e18 - 2e15);
            bid[i] = CurveTypes.Segment(left, left + 1e18, base - 5e14, base - 3e14);
            ask[i] = CurveTypes.Segment(left, left + 1e18, base + 5e14, base + 7e14);
        }
    }
}
