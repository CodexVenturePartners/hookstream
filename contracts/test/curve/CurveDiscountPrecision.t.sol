// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {
    HookstreamParametricCurveMath as CurveMath
} from "src/libraries/HookstreamParametricCurveMath.sol";

/// @notice Independent human-price goldens for a discount denominator beyond uint256.
contract CurveDiscountPrecisionTest is Test {
    function _side(bool ask) private pure returns (CurveTypes.Segment[] memory s) {
        s = new CurveTypes.Segment[](1);
        s[0] = CurveTypes.Segment(
            -10e18,
            10e18,
            ask ? uint128(9985e14) : uint128(9975e14),
            ask ? uint128(10_025e14) : uint128(10_015e14)
        );
    }

    function _pricing(bool buy) private pure returns (CurveMath.Pricing memory p) {
        p = CurveMath.pricing(CurveTypes.Controls(2600e18, 0, 0, 0, 0), 18, 6, buy);
        p.numerator *= buy ? 999_900 : 1_000_100;
        p.denominator *= 1e6;
    }

    function testDiscountedBaseSpecifiedAskExactGoldenBeyondCombinedDenominator() public pure {
        assertEq(CurveMath.quoteBase(_side(true), 0, 1e18, true, _pricing(true)), 2_601_299_844);
        assertEq(CurveMath.quoteBase(_side(true), 0, 5e18, true, _pricing(true)), 13_011_698_700);
    }

    function testDiscountedBaseSpecifiedBidExactGoldenBeyondCombinedDenominator() public pure {
        assertEq(
            CurveMath.quoteBase(_side(false), 5e18, 5e18, false, _pricing(false)), 13_001_300_000
        );
    }

    function testDiscountedQuoteSpecifiedModesUseExactBoundedInverse() public pure {
        (uint256 ask, bool askFallback) =
            CurveMath.inverseQuote(_side(true), 0, 13_011_698_700, true, _pricing(true), false);
        (uint256 bid, bool bidFallback) =
            CurveMath.inverseQuote(
                _side(false), 5e18, 13_001_300_000, false, _pricing(false), false
            );
        assertEq(ask, 5e18);
        assertEq(bid, 5e18);
        assertTrue(askFallback);
        assertTrue(bidFallback);
    }
}
