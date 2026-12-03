// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {HookstreamParametricCurveMath as CurveMath} from "src/libraries/HookstreamParametricCurveMath.sol";
import {CurvePoolTestBase} from "./helpers/CurvePoolTestBase.sol";

/// @notice A flat ask charges ten quote atoms per gross base atom.
contract CurvePoolTerminalPricingTest is CurvePoolTestBase {
    enum Limit {
        Model,
        Inventory,
        BaseTrade,
        BaseVolume,
        QuoteTrade,
        QuoteVolume,
        QuoteStock
    }

    function testCurveEndPricesLastUnitExactly() public {
        _bothOrders(Limit.Model);
    }

    function testMakerInventoryPricesLastUnitExactly() public {
        _bothOrders(Limit.Inventory);
    }

    function testBaseTradeLimitPricesLastUnitExactly() public {
        _bothOrders(Limit.BaseTrade);
    }

    function testRemainingBaseBucketPricesLastUnitExactly() public {
        _bothOrders(Limit.BaseVolume);
    }

    function testQuoteTradeLimitBetweenUnitsPricesLastUnitExactly() public {
        _bothOrders(Limit.QuoteTrade);
    }

    function testRemainingQuoteBucketBetweenUnitsPricesLastUnitExactly() public {
        _bothOrders(Limit.QuoteVolume);
    }

    function testIncomingStockRoomBetweenUnitsPricesLastUnitExactly() public {
        _bothOrders(Limit.QuoteStock);
    }

    function _bothOrders(Limit limit) private {
        _exercise(limit);
        _setup(true);
        _exercise(limit);
    }

    function _exercise(Limit limit) private {
        S.State memory initial = hook.getState(idA);
        bool base0 = initial.baseIsCurrency0;
        S.RiskConfig memory r = _risk();
        if (limit == Limit.Inventory) {
            uint128 out = _baseStock(initial) - 4;
            vm.prank(MAKER_A);
            hook.withdrawPool(idA, base0 ? out : 0, base0 ? 0 : out);
        }
        if (limit == Limit.QuoteStock) {
            uint128 incoming = uint128(type(int128).max) - 41 - _quoteStock(initial);
            quoteToken.mint(MAKER_A, incoming);
            vm.prank(MAKER_A);
            hook.fundPool(idA, base0 ? 0 : incoming, base0 ? incoming : 0);
        }
        if (limit == Limit.BaseTrade) r.maxBaseTrade = 4;
        if (limit == Limit.BaseVolume) r.maxBaseVolume = 5;
        if (limit == Limit.QuoteTrade) r.maxQuoteTrade = 41;
        if (limit == Limit.QuoteVolume) r.maxQuoteVolume = 51;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        _flat(1e30, limit == Limit.Model ? int128(4) : int128(20), 10e18);
        if (limit == Limit.BaseVolume || limit == Limit.QuoteVolume) {
            _swap(idA, false, false, 1);
        }

        // Three atoms are interior. The taker specifies exactly 31 quote atoms.
        uint256 checkpoint = vm.snapshotState();
        assertEq(_swap(idA, false, true, 31).makerOut, 3);
        assertTrue(vm.revertToStateAndDelete(checkpoint));

        bytes32 untouched = _poolHash(idB);
        bytes32 beforeA = _poolHash(idA);
        vm.expectRevert(_fullUnitFailure(limit));
        hook.quote(idA, address(router), !base0, true, 50);
        vm.expectRevert(
            limit == Limit.Model
                ? CurveMath.ModelDomainExhausted.selector
                : CurveMath.ExecutableCapacityExceeded.selector
        );
        hook.quote(idA, address(router), !base0, true, 41);
        vm.expectRevert();
        router.swap(keyA, !base0, true, 41, 4);
        assertEq(_poolHash(idA), beforeA);
        uint256 quoteBefore = quoteToken.balanceOf(address(this));
        uint256 baseBefore = base.balanceOf(address(this));
        S.Quote memory finalBuy = _swap(idA, false, true, 40);
        assertEq(finalBuy.makerOut, 4);
        assertEq(quoteBefore - quoteToken.balanceOf(address(this)), 40);
        assertEq(base.balanceOf(address(this)) - baseBefore, 4);
        assertEq(_poolHash(idB), untouched);
        _assertClaims();
    }

    function _fullUnitFailure(Limit limit) private pure returns (bytes4) {
        if (limit == Limit.Model) return CurveMath.ModelDomainExhausted.selector;
        if (limit == Limit.Inventory) return HookstreamCurveHook.InsufficientBacking.selector;
        if (limit == Limit.BaseVolume) return HookstreamCurveHook.BaseVolumeCap.selector;
        if (limit == Limit.QuoteVolume) return HookstreamCurveHook.VolumeCap.selector;
        return HookstreamCurveHook.TradeCap.selector;
    }

    function testFundedInverseAgainstEnumeratedTwoPieceRationalCosts() public {
        uint8[4] memory baseLimits = [uint8(2), 4, 6, 10];
        uint8[5] memory quoteLimits = [uint8(1), 3, 6, 12, 20];
        CurveTypes.Segment[] memory bids = new CurveTypes.Segment[](0);
        CurveTypes.Segment[] memory asks = new CurveTypes.Segment[](2);
        asks[0] = CurveTypes.Segment(0, 4, 0.25e18, 1.25e18);
        asks[1] = CurveTypes.Segment(4, 9, 1.5e18, 4e18);
        CurveTypes.Controls memory c = _controls(0);
        c.referenceX18 = 1e30;
        S.RiskConfig memory r = _risk();
        for (uint256 i; i < baseLimits.length; ++i) {
            for (uint256 j; j < quoteLimits.length; ++j) {
                r.maxBaseTrade = baseLimits[i];
                r.maxQuoteTrade = quoteLimits[j];
                vm.prank(MAKER_A);
                hook.configureRisk(idA, r);
                S.Envelope memory e = _envelope(idA);
                vm.prank(MAKER_A);
                hook.publishModel(idA, bids, asks, c, 100e18, CurveTypes.PositionMode.Recenter, e);
                for (uint24 feeMode; feeMode < 2; ++feeMode) {
                    controller.push(keyA, feeMode == 0 ? 0 : uint24(1000 | (1000 << 12)));
                    _enumerate(baseLimits[i], quoteLimits[j], feeMode != 0);
                }
            }
        }
    }

    function _enumerate(uint256 bLimit, uint256 qLimit, bool chargeFee) private view {
        uint256 terminal;
        // Explicit enumeration is independent of the contract's quadratic inverse.
        for (uint256 q = 1; q <= 9 && q <= bLimit; ++q) {
            if (_rationalCost(q) <= qLimit) terminal = q;
        }
        for (uint256 input = 1; input <= 18; ++input) {
            uint256 gross;
            for (uint256 q = 1; q <= terminal; ++q) {
                if (_rationalCost(q) <= input) gross = q;
            }
            // All nonzero trades in this fixture have 1..9 base atoms, so any
            // nonzero fee rounds up to one base atom on the exact-input output leg.
            uint256 fee = chargeFee ? 1 : 0;
            bool executable = input <= _rationalCost(terminal) && gross > fee;
            try hook.quote(idA, address(router), false, true, input) returns (S.Quote memory result) {
                assertTrue(executable, "unexpected executable amount");
                assertEq(result.makerOut, gross);
                assertEq(result.takerOut, gross - fee);
                assertEq(result.takerIn, input);
                assertEq(result.protocolFee, fee);
            } catch {
                assertFalse(executable, "missing executable amount");
            }
        }
    }

    function _rationalCost(uint256 q) private pure returns (uint256) {
        // Integral of 1/4 + z/4, rounded up. After the knot add the separately
        // rounded integral of 3/2 + (z-4)/2 from z=4 onward.
        if (q <= 4) return (q * q + 2 * q + 7) / 8;
        uint256 y = q - 4;
        return 3 + (y * y + 6 * y + 3) / 4;
    }

    function testExactTerminalCostOnRoundingPlateauFillsAvailableBase() public {
        S.RiskConfig memory r = _risk();
        r.maxBaseTrade = 4;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        // Four funded atoms and ten unconstrained atoms both cost one quote atom.
        _flat(1e29, 20, 1e18);
        S.Quote memory q = _swap(idA, false, true, 1);
        assertEq(q.takerIn, 1);
        assertEq(q.takerOut, 4);
        _assertClaims();
    }

    function testExactOutputRetainsLeastBaseAtTerminalCapacity() public {
        S.RiskConfig memory r = _risk();
        r.maxBaseTrade = 4;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        _flat(1e30, 20, 10e18);
        // Bid pays 9 quote atoms per base. Requesting 35 takes the fourth base atom.
        S.Quote memory q = _swap(idA, true, false, 35);
        assertEq(q.takerIn, 4);
        assertEq(q.takerOut, 35);
    }

    function testTerminalCostUsesCallerDiscountAndGrossPreFeeBase() public {
        S.RiskConfig memory r = _risk();
        r.minSpreadPpm = 100_000;
        r.maxBaseTrade = 10;
        vm.startPrank(MAKER_A);
        hook.configureRisk(idA, r);
        hook.setCallerDiscount(idA, address(router), 20_000);
        vm.stopPrank();
        _flat(1e30, 20, 10e18);
        controller.push(keyA, uint24(1000 | (1000 << 12)));
        bool direction = !_sellDirection(idA);
        vm.expectRevert();
        hook.quote(idA, address(router), direction, true, 99);
        assertEq(hook.quote(idA, address(1), direction, true, 100).makerOut, 10);
        S.Quote memory q = _swap(idA, false, true, 98);
        assertEq(q.makerOut, 10);
        assertEq(q.takerOut, 9);
        assertEq(q.protocolFee, 1);
        _assertClaims();
    }

    function _flat(uint128 referencePrice, int128 right, uint128 askFactor) private {
        CurveTypes.Segment[] memory asks = new CurveTypes.Segment[](1);
        CurveTypes.Segment[] memory bids = new CurveTypes.Segment[](1);
        asks[0] = CurveTypes.Segment(0, right, askFactor, askFactor);
        uint128 bidFactor = askFactor * 9 / 10;
        bids[0] = CurveTypes.Segment(-20, right, bidFactor, bidFactor);
        CurveTypes.Controls memory c = _controls(0);
        c.referenceX18 = referencePrice;
        S.Envelope memory e = _envelope(idA);
        uint128 target = _baseStock(hook.getState(idA));
        vm.prank(MAKER_A);
        hook.publishModel(idA, bids, asks, c, target, CurveTypes.PositionMode.Recenter, e);
    }
}
