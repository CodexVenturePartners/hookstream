// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {CurvePoolTestBase} from "./helpers/CurvePoolTestBase.sol";

contract CurvePoolTurnoverTest is CurvePoolTestBase {
    function testIndependentRawBaseBudgetBindsWhileOtherPoolRemainsAvailable() public {
        S.RiskConfig memory r = _risk();
        r.maxBaseVolume = 1e18;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        _publish(idA, MAKER_A, 100e18);
        _swap(idA, false, false, 1e18);
        assertEq(hook.getState(idA).baseVolumeUsed, 1e18);
        bool buyDirection = !_sellDirection(idA);
        vm.expectRevert();
        router.swap(keyA, buyDirection, false, 1, type(uint128).max);
        assertEq(hook.getState(idB).baseVolumeUsed, 0);
        _swap(idB, false, false, 1e18);
        assertEq(hook.getState(idB).baseVolumeUsed, 1e18);
    }

    function testIndependentRawQuoteBudgetBindsEvenWithLargeBaseBudget() public {
        S.RiskConfig memory r = _risk();
        r.maxQuoteVolume = 1000e6;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        _publish(idA, MAKER_A, 100e18);
        bytes32 before = _poolHash(idA);
        bool sellDirection = _sellDirection(idA);
        vm.expectRevert();
        router.swap(keyA, sellDirection, true, 1e18, 0);
        assertEq(_poolHash(idA), before);
        assertEq(hook.getState(idB).quoteVolumeUsed, 0);
    }

    function testReverseFillsConsumeGrossDebtRatherThanRefundingIt() public {
        _swap(idA, false, false, 6e17);
        _swap(idA, true, true, 3e17);
        S.State memory s = hook.getState(idA);
        assertEq(s.baseVolumeUsed, 9e17);
        assertEq(s.effectiveZ, 3e17);
        assertEq(_baseStock(s), 997e17);
        assertEq(hook.getState(idB).baseVolumeUsed, 0);
    }

    function testPublishingCancellingResumingAndConfiguringDoNotResetRiskDebt() public {
        _swap(idA, false, false, 1e18);
        S.State memory s = hook.getState(idA);
        uint128 baseDebt = s.baseVolumeUsed;
        uint128 quoteDebt = s.quoteVolumeUsed;
        _publish(idA, MAKER_A, _baseStock(s));
        S.Envelope memory e = _envelope(idA);
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(0), 0, CurveTypes.PositionMode.Keep, e);
        vm.prank(KEEPER_A);
        hook.cancelModel(idA);
        vm.prank(MAKER_A);
        hook.resumePool(idA);
        vm.prank(MAKER_A);
        hook.configureRisk(idA, _risk());
        _publish(idA, MAKER_A, _baseStock(s));
        assertEq(hook.getState(idA).baseVolumeUsed, baseDebt);
        assertEq(hook.getState(idA).quoteVolumeUsed, quoteDebt);
    }

    function testFundingAndWithdrawalNeverRefundGrossRiskDebt() public {
        _swap(idA, false, false, 1e18);
        S.State memory before = hook.getState(idA);
        base.mint(MAKER_A, 1e18);
        vm.prank(MAKER_A);
        hook.fundPool(
            idA,
            before.baseIsCurrency0 ? uint128(1e18) : 0,
            before.baseIsCurrency0 ? 0 : uint128(1e18)
        );
        vm.prank(MAKER_A);
        hook.withdrawPool(
            idA,
            before.baseIsCurrency0 ? uint128(1e18) : 0,
            before.baseIsCurrency0 ? 0 : uint128(1e18)
        );
        assertEq(hook.getState(idA).baseVolumeUsed, before.baseVolumeUsed);
        assertEq(hook.getState(idA).quoteVolumeUsed, before.quoteVolumeUsed);
    }

    function testCapacityIsBurstPlusRefillNotCalendarWindow() public {
        S.RiskConfig memory r = _risk();
        r.maxBaseVolume = 10e18;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        _publish(idA, MAKER_A, 100e18);
        _swap(idA, false, false, 10e18);
        vm.warp(block.timestamp + 60);
        _publish(idA, MAKER_A, 90e18);
        _swap(idA, false, false, 10e18);
        assertEq(_baseStock(hook.getState(idA)), 80e18);
        assertEq(hook.getState(idA).baseVolumeUsed, 10e18);
    }

    function testShrinkingRiskCapacityKeepsOutstandingDebt() public {
        _swap(idA, false, false, 1e18);
        S.RiskConfig memory r = _risk();
        r.maxBaseVolume = 1e17;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        assertEq(hook.getState(idA).baseVolumeUsed, 1e18);
        vm.warp(block.timestamp + 60);
        assertEq(hook.getState(idA).baseVolumeUsed, 9e17);
        _publish(idA, MAKER_A, _baseStock(hook.getState(idA)));
        bool buyDirection = !_sellDirection(idA);
        vm.expectRevert();
        router.swap(keyA, buyDirection, false, 1e15, type(uint128).max);
    }

    function testChangedRiskFloorRequiresIntrinsicFullModelValidation() public {
        S.RiskConfig memory r = _risk();
        r.minSpreadPpm = 2000;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        S.Envelope memory e = _envelope(idA);
        CurveTypes.Controls memory c = _controls(0);
        c.extraSpreadBid = 100_000;
        c.extraSpreadAsk = 100_000;
        vm.expectRevert();
        vm.prank(KEEPER_A);
        hook.updateReference(idA, c, 0, CurveTypes.PositionMode.Keep, e);
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = _workedSides();
        vm.expectRevert();
        vm.prank(KEEPER_A);
        hook.publishModel(idA, bids, asks, c, 100e18, CurveTypes.PositionMode.Recenter, e);
        bids[0] = CurveTypes.Segment(-10e18, 10e18, 99e16, 99e16);
        asks[0] = CurveTypes.Segment(-10e18, 10e18, 101e16, 101e16);
        vm.prank(KEEPER_A);
        hook.publishModel(
            idA, bids, asks, _controls(0), 100e18, CurveTypes.PositionMode.Recenter, e
        );
        assertGt(hook.quote(idA, address(router), _sellDirection(idA), true, 1e18).takerOut, 0);
    }
}
