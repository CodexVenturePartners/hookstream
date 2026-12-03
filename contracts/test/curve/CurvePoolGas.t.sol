// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {CurvePoolTestBase} from "./helpers/CurvePoolTestBase.sol";

/// @notice Funded eight-piece measurements, distinct from the isolated D0 spike.
/// @dev Run both plain -vv and --gas-report; the latter isolates whole transactions.
contract CurvePoolGasTest is CurvePoolTestBase {
    function setUp() public override {
        super.setUp();
        S.RiskConfig memory r = _risk();
        r.maxBaseTrade = 25e18;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        _replace(100e18);
    }

    function _sides8()
        private
        pure
        returns (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks)
    {
        bids = new CurveTypes.Segment[](8);
        asks = new CurveTypes.Segment[](8);
        for (uint256 i; i < 8; ++i) {
            int128 left = -10e18 + int128(int256(i)) * 25e17;
            uint128 increment = uint128(i) * 5e14;
            bids[i] =
                CurveTypes.Segment(left, left + 25e17, 9975e14 + increment, 9980e14 + increment);
            asks[i] =
                CurveTypes.Segment(left, left + 25e17, 9985e14 + increment, 9990e14 + increment);
        }
    }

    function _replace(uint128 target) private {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = _sides8();
        S.Envelope memory e = _envelope(idA);
        vm.prank(MAKER_A);
        hook.publishModel(
            idA, bids, asks, _controls(5e17), target, CurveTypes.PositionMode.Recenter, e
        );
    }

    function testGasFundedFullReplaceEightPieces() public {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = _sides8();
        S.Envelope memory e = _envelope(idA);
        vm.prank(KEEPER_A);
        uint256 beforeGas = gasleft();
        hook.publishModel(idA, bids, asks, _controls(5e17), 0, CurveTypes.PositionMode.Keep, e);
        emit log_named_uint("plain_call_full_replace_8_gas", beforeGas - gasleft());
    }

    function testGasFundedFastKeepEightPieces() public {
        S.Envelope memory e = _envelope(idA);
        CurveTypes.Controls memory c = _controls(5e17);
        c.referenceX18 += 1e18;
        vm.prank(KEEPER_A);
        uint256 beforeGas = gasleft();
        hook.updateReference(idA, c, 0, CurveTypes.PositionMode.Keep, e);
        emit log_named_uint("plain_call_fast_keep_8_gas", beforeGas - gasleft());
    }

    function _trade8(bool sell, bool exactInput) private {
        _replace(sell ? 110e18 : 90e18);
        bool direction = sell == _sellDirection(idA);
        uint128 specified =
            sell == exactInput ? uint128(20e18) : sell ? uint128(51_974e6) : uint128(52_026e6);
        S.Quote memory q = hook.quote(idA, address(router), direction, exactInput, specified);
        uint256 beforeGas = gasleft();
        router.swap(
            keyA, direction, exactInput, specified, uint128(exactInput ? q.takerOut : q.takerIn)
        );
        emit log_named_uint("plain_call_real_manager_router_swap_8_gas", beforeGas - gasleft());
        assertEq(q.baseAmount, 20e18);
        assertEq(hook.getState(idA).effectiveZ, sell ? -10e18 : int128(10e18));
        _assertClaims();
    }

    function testGasFundedEightPieceSellExactInput() public {
        _trade8(true, true);
    }

    function testGasFundedEightPieceBuyExactInput() public {
        _trade8(false, true);
    }

    function testGasFundedEightPieceSellExactOutput() public {
        _trade8(true, false);
    }

    function testGasFundedEightPieceBuyExactOutput() public {
        _trade8(false, false);
    }
}
