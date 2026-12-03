// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {CurveTypes} from "./CurveTypes.sol";
import {CurveControls} from "./CurveControls.sol";

/// @notice Bounded piecewise-affine pricing with conservative per-piece rounding.
/// @dev The fixed numeric envelope is validated before storage. Caller discounts
///      remain exact rational factors, including wide factored denominators.
library HookstreamParametricCurveMath {
    error InvalidModel();
    error NumericEnvelope();
    error ModelDomainExhausted();
    error ExecutableCapacityExceeded();
    error InvalidAmount();

    uint256 internal constant MAX_FACTOR = type(uint96).max;
    uint256 internal constant MAX_SPAN = (uint256(1) << 72) - 1;

    struct Pricing {
        uint256 numerator;
        uint256 denominator;
    }

    struct Walk {
        int128 position;
        uint256 remaining;
        uint256 quantity;
        uint256 quoteAmount;
        bool usedFallback;
    }

    function pricing(
        CurveTypes.Controls memory controls,
        uint8 baseDecimals,
        uint8 quoteDecimals,
        bool buy
    ) internal pure returns (Pricing memory value) {
        if (baseDecimals < 6 || baseDecimals > 18 || quoteDecimals < 6 || quoteDecimals > 18) {
            revert NumericEnvelope();
        }
        value.numerator = uint256(CurveControls.normalizedReference(controls))
            * (buy
                    ? CurveTypes.PPM + controls.extraSpreadAsk
                    : CurveTypes.PPM - controls.extraSpreadBid);
        value.denominator = 1e36 * CurveTypes.PPM;
        if (quoteDecimals >= baseDecimals) value.numerator *= 10 ** (quoteDecimals - baseDecimals);
        else value.denominator *= 10 ** (baseDecimals - quoteDecimals);
    }

    function validateSide(CurveTypes.Segment[] memory side, uint256 pieceCap) internal pure {
        if (side.length > pieceCap) revert InvalidModel();
        for (uint256 i; i < side.length; ++i) {
            CurveTypes.Segment memory s = side[i];
            if (
                s.rightRaw <= s.leftRaw || s.leftFactorX18 == 0
                    || s.rightFactorX18 < s.leftFactorX18
            ) {
                revert InvalidModel();
            }
            if (uint256(int256(s.rightRaw) - s.leftRaw) > MAX_SPAN || s.rightFactorX18 > MAX_FACTOR)
            {
                revert NumericEnvelope();
            }
            if (
                i != 0
                    && (side[i - 1].rightRaw != s.leftRaw
                        || side[i - 1].rightFactorX18 > s.leftFactorX18)
            ) {
                revert InvalidModel();
            }
        }
    }

    function validateCrossing(
        CurveTypes.Segment[] memory bids,
        CurveTypes.Segment[] memory asks,
        CurveTypes.Controls memory controls,
        uint32 minSpreadPpm
    ) internal pure {
        if (minSpreadPpm >= CurveTypes.PPM) revert InvalidModel();
        for (uint256 i; i < bids.length; ++i) {
            for (uint256 j; j < asks.length; ++j) {
                int128 left = bids[i].leftRaw > asks[j].leftRaw ? bids[i].leftRaw : asks[j].leftRaw;
                int128 right =
                    bids[i].rightRaw < asks[j].rightRaw ? bids[i].rightRaw : asks[j].rightRaw;
                if (left > right) continue;
                if (left == right) {
                    bool bidAt = (bids[i].leftRaw < left || i == 0) && left <= bids[i].rightRaw;
                    bool askAt = asks[j].leftRaw <= left
                        && (left < asks[j].rightRaw || j + 1 == asks.length);
                    if (!bidAt || !askAt) continue;
                }
                _requireUncrossed(bids[i], asks[j], left, controls, minSpreadPpm);
                _requireUncrossed(bids[i], asks[j], right, controls, minSpreadPpm);
            }
        }
    }

    function _factorNumerator(CurveTypes.Segment memory s, int128 position)
        private
        pure
        returns (uint256 numerator, uint256 width)
    {
        width = uint256(int256(s.rightRaw) - s.leftRaw);
        numerator = uint256(s.leftFactorX18) * width + uint256(s.rightFactorX18 - s.leftFactorX18)
            * uint256(int256(position) - s.leftRaw);
    }

    function _requireUncrossed(
        CurveTypes.Segment memory bid,
        CurveTypes.Segment memory ask,
        int128 position,
        CurveTypes.Controls memory controls,
        uint32 minSpreadPpm
    ) private pure {
        (uint256 bn, uint256 bw) = _factorNumerator(bid, position);
        (uint256 an, uint256 aw) = _factorNumerator(ask, position);
        uint256 bs = (CurveTypes.PPM - controls.extraSpreadBid) * CurveTypes.PPM;
        uint256 az = (CurveTypes.PPM + controls.extraSpreadAsk) * (CurveTypes.PPM - minSpreadPpm);
        uint256 bq = Math.mulDiv(bn, bs, bw);
        uint256 aq = Math.mulDiv(an, az, aw);
        // Compare exact rationals, including sub-atom differences, without a
        // rounded factor or a 512-bit cross-product truncation.
        if (bq > aq || (bq == aq && mulmod(bn, bs, bw) * aw > mulmod(an, az, aw) * bw)) {
            revert InvalidModel();
        }
    }

    function capacity(CurveTypes.Segment[] memory side, int128 z, bool buy)
        internal
        pure
        returns (uint256)
    {
        if (side.length == 0 || z < side[0].leftRaw || z > side[side.length - 1].rightRaw) {
            revert ModelDomainExhausted();
        }
        return
            uint256(buy ? int256(side[side.length - 1].rightRaw) - z : int256(z) - side[0].leftRaw);
    }

    function quoteBase(
        CurveTypes.Segment[] memory side,
        int128 z,
        uint256 amount,
        bool buy,
        Pricing memory price
    ) internal pure returns (uint256) {
        if (amount == 0 || amount > CurveTypes.MAX_AMOUNT) revert InvalidAmount();
        if (amount > capacity(side, z, buy)) revert ModelDomainExhausted();
        Walk memory walk = Walk(z, amount, 0, 0, false);
        for (uint256 i; i < side.length && walk.remaining != 0; ++i) {
            CurveTypes.Segment memory s = side[buy ? i : side.length - 1 - i];
            if (!_contains(s, walk.position, buy)) continue;
            uint256 available = uint256(
                buy ? int256(s.rightRaw) - walk.position : int256(walk.position) - s.leftRaw
            );
            uint256 take = Math.min(walk.remaining, available);
            walk.quoteAmount += _pieceQuote(s, walk.position, take, buy, price);
            walk.position = int128(
                buy ? int256(walk.position) + int256(take) : int256(walk.position) - int256(take)
            );
            walk.remaining -= take;
        }
        if (walk.remaining != 0 || walk.quoteAmount > CurveTypes.MAX_AMOUNT) {
            revert ModelDomainExhausted();
        }
        return walk.quoteAmount;
    }

    function inverseQuote(
        CurveTypes.Segment[] memory side,
        int128 z,
        uint256 specified,
        bool buy,
        Pricing memory price,
        bool forceSearch
    ) internal pure returns (uint256 quantity, bool usedFallback) {
        if (specified == 0 || specified > CurveTypes.MAX_AMOUNT) {
            revert InvalidAmount();
        }
        uint256 cap = capacity(side, z, buy);
        if (cap == 0) revert ModelDomainExhausted();
        uint256 total = quoteBase(side, z, cap, buy, price);
        if (specified > total) revert ModelDomainExhausted();
        if (buy && specified == total) return (cap, false);
        Walk memory walk = Walk(z, specified, 0, 0, false);
        for (uint256 i; i < side.length && walk.remaining != 0; ++i) {
            CurveTypes.Segment memory s = side[buy ? i : side.length - 1 - i];
            if (!_contains(s, walk.position, buy)) continue;
            uint256 available = uint256(
                buy ? int256(s.rightRaw) - walk.position : int256(walk.position) - s.leftRaw
            );
            uint256 full = _pieceQuote(s, walk.position, available, buy, price);
            if ((buy && walk.remaining >= full) || (!buy && walk.remaining > full)) {
                walk.quantity += available;
                walk.remaining -= full;
                walk.position = buy ? s.rightRaw : s.leftRaw;
                continue;
            }
            (uint256 step, bool fallbackUsed) =
                _inversePiece(s, walk, available, buy, price, forceSearch);
            return (walk.quantity + step, fallbackUsed);
        }
        if (walk.remaining != 0) revert ModelDomainExhausted();
        return (walk.quantity, walk.usedFallback);
    }

    function _contains(CurveTypes.Segment memory s, int128 z, bool buy)
        private
        pure
        returns (bool)
    {
        return buy ? s.leftRaw <= z && z < s.rightRaw : s.leftRaw < z && z <= s.rightRaw;
    }

    function _pieceQuote(
        CurveTypes.Segment memory s,
        int128 z,
        uint256 q,
        bool buy,
        Pricing memory price
    ) private pure returns (uint256) {
        if (q == 0) return 0;
        (uint256 first, uint256 width) = _factorNumerator(s, z);
        uint256 change = uint256(s.rightFactorX18 - s.leftFactorX18) * q;
        uint256 last = buy ? first + change : first - change;
        uint256 areaNumerator = (first + last) * q;
        uint256 twiceWidth = 2 * width;
        Math.Rounding rounding = buy ? Math.Rounding.Ceil : Math.Rounding.Floor;
        if (price.denominator > type(uint256).max / twiceWidth) {
            // Same-direction nested rounding is exact: round(round(N/a)/b)
            // equals round(N/(a*b)), without constructing the wide denominator.
            uint256 scaled = Math.mulDiv(
                areaNumerator, price.numerator, price.denominator, rounding
            );
            return buy ? Math.ceilDiv(scaled, twiceWidth) : scaled / twiceWidth;
        }
        return Math.mulDiv(
            areaNumerator, price.numerator, price.denominator * twiceWidth, rounding
        );
    }

    function _inversePiece(
        CurveTypes.Segment memory s,
        Walk memory walk,
        uint256 cap,
        bool buy,
        Pricing memory price,
        bool forceSearch
    ) private pure returns (uint256 q, bool fallbackUsed) {
        (uint256 first, uint256 width) = _factorNumerator(s, walk.position);
        uint256 alpha = first * 2;
        uint256 beta = s.rightFactorX18 - s.leftFactorX18;
        if (price.denominator > type(uint256).max / (2 * width)) {
            return (_search(s, walk, cap, buy, price), true);
        }
        uint256 bound = Math.mulDiv(
            walk.remaining,
            price.denominator * 2 * width,
            price.numerator,
            buy ? Math.Rounding.Floor : Math.Rounding.Ceil
        );
        (q, fallbackUsed) = _quadraticCandidate(alpha, beta, bound, buy);
        if (forceSearch || fallbackUsed) return (_search(s, walk, cap, buy, price), true);
        q = Math.min(q, cap);
        // Constant correction budget, then an explicit bounded fallback.
        for (uint256 i; i < 2; ++i) {
            uint256 value = _pieceQuote(s, walk.position, q, buy, price);
            if (buy && value > walk.remaining && q != 0) {
                --q;
            } else if (
                buy && q < cap && _pieceQuote(s, walk.position, q + 1, buy, price) <= walk.remaining
            ) {
                ++q;
            } else if (!buy && value < walk.remaining && q < cap) {
                ++q;
            } else if (
                !buy && q != 0 && _pieceQuote(s, walk.position, q - 1, buy, price) >= walk.remaining
            ) {
                --q;
            } else {
                return (q, false);
            }
        }
        return (_search(s, walk, cap, buy, price), true);
    }

    function _quadraticCandidate(uint256 alpha, uint256 beta, uint256 bound, bool buy)
        private
        pure
        returns (uint256 q, bool needsSearch)
    {
        if (beta == 0) return (buy ? bound / alpha : Math.ceilDiv(bound, alpha), false);
        uint256 divisor = _gcd(alpha, beta);
        alpha /= divisor;
        beta /= divisor;
        bound = buy ? bound / divisor : Math.ceilDiv(bound, divisor);
        if (alpha > type(uint128).max || beta > type(uint256).max / 4) return (0, true);
        uint256 square = alpha * alpha;
        if (bound > type(uint256).max / (4 * beta)) return (0, true);
        uint256 term = 4 * beta * bound;
        if (buy && term > type(uint256).max - square) return (0, true);
        if (!buy && term > square) return (0, true);
        uint256 root = Math.sqrt(buy ? square + term : square - term);
        return (buy ? (root - alpha) / (2 * beta) : (alpha - root) / (2 * beta), false);
    }

    function _search(
        CurveTypes.Segment memory s,
        Walk memory walk,
        uint256 cap,
        bool buy,
        Pricing memory price
    ) private pure returns (uint256) {
        uint256 low;
        uint256 high = cap;
        for (uint256 i; low < high && i < 127; ++i) {
            uint256 mid = buy ? (low + high + 1) / 2 : (low + high) / 2;
            uint256 value = _pieceQuote(s, walk.position, mid, buy, price);
            if (buy) {
                if (value <= walk.remaining) low = mid;
                else high = mid - 1;
            } else if (value >= walk.remaining) {
                high = mid;
            } else {
                low = mid + 1;
            }
        }
        if (low != high) revert NumericEnvelope();
        return low;
    }

    function _gcd(uint256 a, uint256 b) private pure returns (uint256) {
        // Euclid on 256-bit integers needs fewer than 512 steps.
        for (uint256 i; b != 0 && i < 512; ++i) {
            (a, b) = (b, a % b);
        }
        if (b != 0) revert NumericEnvelope();
        return a;
    }
}
