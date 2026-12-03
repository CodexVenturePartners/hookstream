// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {CurveTypes} from "../../src/libraries/CurveTypes.sol";
import {CurveControls} from "../../src/libraries/CurveControls.sol";
import {CurveSpikeHarness, CurveSpike8} from "./helpers/CurveSpikeHarness.sol";

contract CurvePositionUpdateTest is Test {
    function controls(uint64 rate) internal pure returns (CurveTypes.Controls memory) {
        return CurveTypes.Controls(2600e18, 0, 0, 0, rate);
    }

    function sides(int128 left, int128 right)
        internal
        pure
        returns (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask)
    {
        bid = new CurveTypes.Segment[](1);
        ask = new CurveTypes.Segment[](1);
        bid[0] = CurveTypes.Segment(left, right, 9975e14, 10_015e14);
        ask[0] = CurveTypes.Segment(left, right, 9985e14, 10_025e14);
    }

    function seed(int128 z, uint64 rate, uint40 expiry) internal returns (CurveSpike8 hook) {
        vm.warp(100);
        hook = new CurveSpike8();
        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = sides(-10e18, 10e18);
        uint128 target = uint128(uint256(int256(100e18) + z));
        hook.publishModel(
            bid, ask, controls(rate), target, expiry, CurveTypes.PositionMode.Recenter
        );
    }

    function fullKeep(CurveSpike8 hook, CurveTypes.Controls memory c, uint40 expiry) internal {
        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = sides(-10e18, 10e18);
        hook.publishModel(bid, ask, c, 0, expiry, CurveTypes.PositionMode.Keep);
    }

    function inventoryHash(CurveSpike8 hook) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                hook.baseStock(),
                hook.quoteStock(),
                hook.baseDebt(),
                hook.quoteDebt(),
                hook.fillSequence()
            )
        );
    }

    function testRoutineHeartbeatPreservesRecoveredPosition() public {
        CurveSpike8 hook = seed(0, 5e17, 1000);
        hook.swap(true, true, 5e18, false);
        vm.warp(104);
        assertEq(int256(hook.effectiveZ()), 3e18);
        hook.updateReference(controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
        assertEq(int256(hook.effectiveZ()), 3e18);
        (, uint256 quote,) = hook.quote(true, true, 1e18, false);
        assertEq(quote, 2_603_120_000);
    }

    function testEverySecondHeartbeatKeeps15To11To5Recovery() public {
        CurveSpike8 hook = seed(0, 5e17, 1000);
        hook.swap(true, true, 5e18, false);
        for (uint40 elapsed = 1; elapsed <= 30; ++elapsed) {
            vm.warp(100 + elapsed);
            hook.updateReference(controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
            int256 expected = elapsed >= 10 ? int256(0) : int256(5e18 - uint256(elapsed) * 5e17);
            assertEq(int256(hook.effectiveZ()), expected);
            if (elapsed == 4 || elapsed == 10) {
                (, uint256 quote,) = hook.quote(true, true, 1e18, false);
                assertEq(quote, elapsed == 4 ? 2_603_120_000 : 2_601_560_000);
            }
        }
    }

    function testFullKeepPreservesRecoveryAndInventoryWhileReplacingControls() public {
        CurveSpike8 hook = seed(0, 5e17, 1000);
        hook.swap(true, true, 5e18, false);
        bytes32 inventory = inventoryHash(hook);
        uint64 nonce = hook.nonce();
        uint64 version = hook.modelVersion();
        vm.warp(104);
        CurveTypes.Controls memory c = controls(5e17);
        c.referenceX18 = 2700e18;
        c.tiltPpm = 100;
        c.extraSpreadBid = 200;
        c.extraSpreadAsk = 300;
        fullKeep(hook, c, 1000);
        assertEq(int256(hook.effectiveZ()), 3e18);
        assertEq(inventoryHash(hook), inventory);
        assertEq(hook.nonce(), nonce + 1);
        assertEq(hook.modelVersion(), version + 1);
        assertEq(hook.controlsWord(), CurveControls.pack(c, 999_999, 1_048_575, type(uint64).max));
    }

    function testFastKeepPreservesShapeStockDebtAndVersion() public {
        CurveSpike8 hook = seed(0, 5e17, 1000);
        hook.swap(true, true, 5e18, false);
        bytes32 inventory = inventoryHash(hook);
        bytes32 shape = hook.shapeHash();
        uint64 version = hook.modelVersion();
        uint64 nonce = hook.nonce();
        vm.warp(104);
        CurveTypes.Controls memory c = controls(1e18);
        c.referenceX18 += 1;
        c.tiltPpm = -100;
        c.extraSpreadAsk = 500;
        hook.updateReference(c, 0, 1000, CurveTypes.PositionMode.Keep);
        assertEq(inventoryHash(hook), inventory);
        assertEq(hook.shapeHash(), shape);
        assertEq(hook.modelVersion(), version);
        assertEq(hook.nonce(), nonce + 1);
        assertEq(int256(hook.effectiveZ()), 3e18);
        vm.warp(105);
        assertEq(int256(hook.effectiveZ()), 2e18);
    }

    function testKeepAppliesOldRateBeforeDisablingRecovery() public {
        CurveSpike8 hook = seed(5e18, 5e17, 1000);
        vm.warp(104);
        hook.updateReference(controls(0), 0, 1000, CurveTypes.PositionMode.Keep);
        assertEq(int256(hook.effectiveZ()), 3e18);
        vm.warp(500);
        assertEq(int256(hook.effectiveZ()), 3e18);
    }

    function testKeepEnablingRecoveryDoesNotApplyNewRateRetroactively() public {
        CurveSpike8 hook = seed(5e18, 0, 1000);
        vm.warp(104);
        hook.updateReference(controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
        assertEq(int256(hook.effectiveZ()), 5e18);
        vm.warp(105);
        assertEq(int256(hook.effectiveZ()), 45e17);
    }

    function testKeepNegativePositionSaturatesWithoutCrossingZero() public {
        CurveSpike8 hook = seed(-5e18, 5e17, 1000);
        for (uint40 elapsed; elapsed <= 12; ++elapsed) {
            vm.warp(100 + elapsed);
            fullKeep(hook, controls(5e17), 1000);
            int256 expected = elapsed >= 10 ? int256(0) : -int256(5e18 - uint256(elapsed) * 5e17);
            assertEq(int256(hook.effectiveZ()), expected);
        }
    }

    function testSameTimestampKeepDoesNotRecoverTwice() public {
        CurveSpike8 hook = seed(5e18, 5e17, 1000);
        vm.warp(104);
        hook.updateReference(controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
        fullKeep(hook, controls(5e17), 1000);
        hook.updateReference(controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
        assertEq(int256(hook.effectiveZ()), 3e18);
    }

    function testFullKeepRejectsNewDomainAndRollsBackCheckpoint() public {
        CurveSpike8 hook = seed(5e18, 5e17, 1000);
        vm.warp(104);
        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = sides(4e18, 6e18);
        bytes32 shape = hook.shapeHash();
        uint64 nonce = hook.nonce();
        vm.expectRevert(CurveSpikeHarness.TargetOutsideDomain.selector);
        hook.publishModel(bid, ask, controls(0), 0, 1000, CurveTypes.PositionMode.Keep);
        (int128 z, uint40 touched,,,) = hook.anchor();
        assertEq(int256(z), 5e18);
        assertEq(touched, 100);
        assertEq(hook.shapeHash(), shape);
        assertEq(hook.nonce(), nonce);
    }

    function testFullKeepRequiresNewRecoveryPathToZero() public {
        CurveSpike8 hook = seed(5e18, 5e17, 1000);
        vm.warp(104);
        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = sides(2e18, 4e18);
        vm.expectRevert(CurveSpikeHarness.TargetOutsideDomain.selector);
        hook.publishModel(bid, ask, controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
    }

    function testFullKeepSupportsOneSidedShapeReplacement() public {
        CurveSpike8 hook = seed(5e18, 5e17, 1000);
        bytes32 oldShape = hook.shapeHash();
        vm.warp(104);
        (, CurveTypes.Segment[] memory ask) = sides(-10e18, 10e18);
        CurveTypes.Segment[] memory noBid = new CurveTypes.Segment[](0);
        hook.publishModel(noBid, ask, controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
        assertEq(int256(hook.effectiveZ()), 3e18);
        assertNotEq(hook.shapeHash(), oldShape);
        (, uint256 quote,) = hook.quote(true, true, 1e18, false);
        assertEq(quote, 2_603_120_000);
    }

    function testFastKeepChecksNewRecoveryPathOnStoredShape() public {
        vm.warp(100);
        CurveSpike8 hook = new CurveSpike8();
        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = sides(4e18, 6e18);
        hook.publishModel(bid, ask, controls(0), 105e18, 1000, CurveTypes.PositionMode.Recenter);
        vm.expectRevert(CurveSpikeHarness.TargetOutsideDomain.selector);
        hook.updateReference(controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
        assertEq(hook.nonce(), 1);
    }

    function testNonzeroKeepTargetRejectedOnBothPaths() public {
        CurveSpike8 hook = seed(5e18, 5e17, 1000);
        vm.warp(104);
        vm.expectRevert(CurveSpikeHarness.InvalidPositionIntent.selector);
        hook.updateReference(controls(5e17), 100e18, 1000, CurveTypes.PositionMode.Keep);
        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = sides(-10e18, 10e18);
        vm.expectRevert(CurveSpikeHarness.InvalidPositionIntent.selector);
        hook.publishModel(bid, ask, controls(5e17), 100e18, 1000, CurveTypes.PositionMode.Keep);
        assertEq(hook.nonce(), 1);
    }

    function testInitialKeepAndUninitializedFastUpdatesReject() public {
        vm.warp(100);
        CurveSpike8 hook = new CurveSpike8();
        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = sides(-10e18, 10e18);
        vm.expectRevert(CurveSpikeHarness.InvalidPositionIntent.selector);
        hook.publishModel(bid, ask, controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
        for (uint256 mode; mode < 2; ++mode) {
            vm.expectRevert(CurveSpikeHarness.Inactive.selector);
            hook.updateReference(controls(5e17), 0, 1000, CurveTypes.PositionMode(mode));
        }
        assertEq(hook.modelVersion(), 0);
    }

    function testZeroIsValidRecenterTargetAndNotKeepSentinel() public {
        vm.warp(100);
        CurveSpike8 hook = new CurveSpike8();
        (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) = sides(-110e18, 10e18);
        hook.publishModel(bid, ask, controls(0), 0, 1000, CurveTypes.PositionMode.Recenter);
        assertEq(int256(hook.effectiveZ()), -100e18);
        hook.updateReference(controls(0), 100e18, 1000, CurveTypes.PositionMode.Recenter);
        assertEq(int256(hook.effectiveZ()), 0);
        hook.updateReference(controls(0), 0, 1000, CurveTypes.PositionMode.Recenter);
        assertEq(int256(hook.effectiveZ()), -100e18);
    }

    function testRecenterRetainsD0LiveInventorySemantics() public {
        CurveSpike8 hook = seed(0, 5e17, 1000);
        hook.swap(true, true, 5e18, false);
        vm.warp(104);
        hook.updateReference(controls(5e17), 100e18, 1000, CurveTypes.PositionMode.Recenter);
        assertEq(int256(hook.effectiveZ()), 5e18);
        (, uint256 quote,) = hook.quote(true, true, 1e18, false);
        assertEq(quote, 2_604_160_000);
    }

    function testBothUpdatesResumeOrdinaryExpiryWithoutInactiveRecovery() public {
        for (uint256 full; full < 2; ++full) {
            CurveSpike8 hook = seed(5e18, 5e17, 104);
            vm.warp(500);
            vm.expectRevert(CurveSpikeHarness.Inactive.selector);
            hook.quote(true, true, 1e18, false);
            if (full == 0) {
                hook.updateReference(controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
            } else {
                fullKeep(hook, controls(5e17), 1000);
            }
            assertEq(int256(hook.effectiveZ()), 3e18);
            (, uint40 touched,,,) = hook.anchor();
            assertEq(touched, 500);
            vm.warp(501);
            assertEq(int256(hook.effectiveZ()), 25e17);
        }
    }

    function testExpiryRenewalExtendsActiveWindowRatherThanSilentBaseline() public {
        CurveSpike8 hook = seed(5e18, 5e17, 104);
        vm.warp(103);
        hook.updateReference(controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
        vm.warp(110);
        assertEq(int256(hook.effectiveZ()), 0);
    }

    function testStoppedFastUpdatesRejectAndOnlyOwnerFullCanReactivate() public {
        for (uint256 cancel; cancel < 2; ++cancel) {
            CurveSpike8 hook = seed(5e18, 5e17, 1000);
            vm.warp(104);
            if (cancel == 0) hook.pause();
            else hook.cancel();
            vm.warp(500);
            vm.expectRevert(CurveSpikeHarness.Inactive.selector);
            hook.updateReference(controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
            (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask) =
                sides(-10e18, 10e18);
            vm.prank(address(123));
            vm.expectRevert(CurveSpikeHarness.OwnerOnly.selector);
            hook.publishModel(bid, ask, controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
            fullKeep(hook, controls(5e17), 1000);
            assertEq(int256(hook.effectiveZ()), 3e18);
            vm.warp(501);
            assertEq(int256(hook.effectiveZ()), 25e17);
        }
    }

    function testKeepThenOppositeFillUsesRecoveredCoordinateAndGrossDebt() public {
        CurveSpike8 hook = seed(0, 5e17, 1000);
        hook.swap(true, true, 5e18, false);
        vm.warp(104);
        hook.updateReference(controls(5e17), 0, 1000, CurveTypes.PositionMode.Keep);
        hook.swap(false, true, 2e18, false);
        assertEq(int256(hook.effectiveZ()), 1e18);
        assertEq(hook.baseStock(), 97e18);
        assertEq(hook.baseDebt(), 7e18);
    }

    function testUnknownModeRejectsAtAbiBoundary() public {
        CurveSpike8 hook = seed(5e18, 5e17, 1000);
        (bool ok,) = address(hook)
            .call(
                abi.encodeWithSelector(
                    CurveSpikeHarness.updateReference.selector,
                    controls(5e17),
                    uint128(0),
                    uint40(1000),
                    uint8(2)
                )
            );
        assertFalse(ok);
        assertEq(hook.nonce(), 1);
    }

    function testFuzzKeepCadenceMatchesSameValiditySchedule(
        int128 rawZ,
        uint64 rawRate,
        uint8 rawStep
    ) public {
        int128 z = int128(bound(int256(rawZ), -9e18, 9e18));
        uint64 rate = uint64(bound(uint256(rawRate), 0, 1e18));
        uint40 step = uint40(bound(uint256(rawStep), 1, 20));
        CurveSpike8 hook = seed(z, rate, 1000);
        for (uint40 elapsed = step; elapsed <= 100; elapsed += step) {
            vm.warp(100 + elapsed);
            hook.updateReference(controls(rate), 0, 1000, CurveTypes.PositionMode.Keep);
            uint256 magnitude = z < 0 ? uint256(-int256(z)) : uint256(int256(z));
            uint256 recovered = uint256(rate) * elapsed;
            int256 remaining = int256(recovered >= magnitude ? 0 : magnitude - recovered);
            assertEq(int256(hook.effectiveZ()), z < 0 ? -remaining : remaining);
        }
    }
}
