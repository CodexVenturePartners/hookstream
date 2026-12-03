// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {
    HookstreamParametricCurveMath as CurveMath
} from "src/libraries/HookstreamParametricCurveMath.sol";
import {MockERC20Decimals} from "test/mocks/MockERC20Decimals.sol";
import {CurvePoolTestBase} from "./helpers/CurvePoolTestBase.sol";

/// @notice Independent unit/orientation vectors; no asset address is special.
contract CurvePoolNumericTest is CurvePoolTestBase {
    function testGenericDecimalMatrixSettlesAllFourModes() public {
        _matrix(6, 18);
        _matrix(8, 6);
        _matrix(18, 8);
        _matrix(6, 6);
        _matrix(18, 18);
    }

    function _matrix(uint8 bd, uint8 qd) private {
        MockERC20Decimals b = new MockERC20Decimals("Generic base", "GB", bd);
        MockERC20Decimals q = new MockERC20Decimals("Generic quote", "GQ", qd);
        uint128 bu = uint128(10 ** bd);
        uint128 qu = uint128(10 ** qd);
        PoolKey memory key = _key(address(b), address(q), 25_000, 7);
        bool base0 = Currency.unwrap(key.currency0) == address(b);
        uint256 ratio = base0
            ? Math.mulDiv(2600 * uint256(qu), uint256(1) << 192, bu)
            : Math.mulDiv(bu, uint256(1) << 192, 2600 * uint256(qu));
        vm.prank(MAKER_A);
        bytes32 id = hook.createPool(key, base0, uint160(Math.sqrt(ratio)));
        S.RiskConfig memory r = _risk();
        r.maxBaseTrade = 20 * bu;
        r.maxQuoteTrade = 60_000 * qu;
        r.maxBaseDepth = 1000 * bu;
        r.maxQuoteDepth = 2_600_000 * qu;
        r.maxBaseVolume = 200 * bu;
        r.maxQuoteVolume = 520_000 * qu;
        r.maxRecoveryRate = uint64(5 * bu);
        r.maxTargetBaseRaw = 1000 * bu;
        vm.prank(MAKER_A);
        hook.configureRisk(id, r);
        b.mint(MAKER_A, 100 * bu);
        q.mint(MAKER_A, 260_000 * qu);
        vm.startPrank(MAKER_A);
        b.approve(address(hook), type(uint256).max);
        q.approve(address(hook), type(uint256).max);
        hook.fundPool(id, base0 ? 100 * bu : 260_000 * qu, base0 ? 260_000 * qu : 100 * bu);
        hook.resumePool(id);
        vm.stopPrank();
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = _workedSides();
        bids[0].leftRaw = -int128(10 * bu);
        bids[0].rightRaw = int128(10 * bu);
        asks[0].leftRaw = -int128(10 * bu);
        asks[0].rightRaw = int128(10 * bu);
        S.Envelope memory e = _envelope(id);
        vm.prank(MAKER_A);
        hook.publishModel(
            id, bids, asks, _controls(0), 100 * bu, CurveTypes.PositionMode.Recenter, e
        );
        b.mint(address(this), 100 * bu);
        q.mint(address(this), 260_000 * qu);
        b.approve(address(router), type(uint256).max);
        q.approve(address(router), type(uint256).max);
        for (uint256 mode; mode < 4; ++mode) {
            uint256 snap = vm.snapshotState();
            bool sell = mode % 2 == 0;
            bool exact = mode < 2;
            uint128 specified = sell == exact ? 5 * bu : sell ? 12_987 * qu : 13_013 * qu;
            S.Quote memory quoted = _swap(id, sell, exact, specified);
            assertEq(quoted.baseAmount, 5 * bu);
            assertEq(quoted.quoteAmount, (sell ? 12_987 : 13_013) * qu);
            assertEq(hook.aggregateLiability(address(b)), b.balanceOf(address(manager)));
            assertEq(hook.aggregateLiability(address(q)), q.balanceOf(address(manager)));
            assertTrue(vm.revertToStateAndDelete(snap));
        }
    }

    function testCheapEighteenDecimalPieceBeyondStatedWidthRejectsAtomically() public {
        CurveTypes.Segment[] memory bids = new CurveTypes.Segment[](1);
        CurveTypes.Segment[] memory asks = new CurveTypes.Segment[](1);
        int128 tooWide = int128(int256(uint256(1) << 72));
        bids[0] = CurveTypes.Segment(0, tooWide, 999e15, 999e15);
        asks[0] = CurveTypes.Segment(0, tooWide, 1001e15, 1001e15);
        S.Envelope memory e = _envelope(idA);
        bytes32 beforeA = _poolHash(idA);
        bytes32 beforeB = _poolHash(idB);
        vm.expectRevert(CurveMath.NumericEnvelope.selector);
        vm.prank(KEEPER_A);
        hook.publishModel(
            idA, bids, asks, _controls(0), 100e18, CurveTypes.PositionMode.Recenter, e
        );
        assertEq(_poolHash(idA), beforeA);
        assertEq(_poolHash(idB), beforeB);
    }

    function testNinthPieceRejectsWithoutReplacingLiveModel() public {
        CurveTypes.Segment[] memory bids = new CurveTypes.Segment[](9);
        CurveTypes.Segment[] memory asks = new CurveTypes.Segment[](9);
        for (uint256 i; i < 9; ++i) {
            int128 left = int128(int256(i) - 4) * 1e18;
            bids[i] = CurveTypes.Segment(left, left + 1e18, 999e15, 999e15);
            asks[i] = CurveTypes.Segment(left, left + 1e18, 1001e15, 1001e15);
        }
        S.Envelope memory e = _envelope(idA);
        bytes32 beforeA = _poolHash(idA);
        vm.expectRevert(CurveMath.InvalidModel.selector);
        vm.prank(KEEPER_A);
        hook.publishModel(
            idA, bids, asks, _controls(0), 100e18, CurveTypes.PositionMode.Recenter, e
        );
        assertEq(_poolHash(idA), beforeA);
    }

    function testOneSidedReplacementAndRollbackAfterEndpointValidation() public {
        CurveTypes.Segment[] memory noBids = new CurveTypes.Segment[](0);
        CurveTypes.Segment[] memory asks = new CurveTypes.Segment[](1);
        asks[0] = CurveTypes.Segment(-10e18, 10e18, 1001e15, 1001e15);
        bytes32 otherPool = _poolHash(idB);
        S.Envelope memory e = _envelope(idA);
        vm.prank(KEEPER_A);
        hook.publishModel(idA, noBids, asks, _controls(0), 0, CurveTypes.PositionMode.Keep, e);
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory active) = hook.getModel(idA);
        assertEq(bids.length, 0);
        assertEq(abi.encode(active), abi.encode(asks));

        bytes32 live = _poolHash(idA);
        asks[0] = CurveTypes.Segment(2e18, 4e18, 1001e15, 1001e15);
        e = _envelope(idA);
        vm.expectRevert(CurveMath.ModelDomainExhausted.selector);
        vm.prank(KEEPER_A);
        hook.publishModel(idA, noBids, asks, _controls(0), 0, CurveTypes.PositionMode.Keep, e);
        assertEq(_poolHash(idA), live);
        _swap(idA, false, false, 1e18);
        assertEq(_poolHash(idB), otherPool);
    }

    function testFundingCannotCrossSignedSettlementStockCeiling() public {
        uint128 cap = uint128(type(int128).max);
        base.mint(MAKER_A, cap);
        bytes32 beforeA = _poolHash(idA);
        vm.expectRevert();
        vm.prank(MAKER_A);
        hook.fundPool(idA, cap, 0);
        assertEq(_poolHash(idA), beforeA);
        _assertClaims();
    }
}
