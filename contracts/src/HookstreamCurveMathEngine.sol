// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurvePoolStorage as CPS} from "./libraries/CurvePoolStorage.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {CurveControls} from "./libraries/CurveControls.sol";
import {CurveTypes} from "./libraries/CurveTypes.sol";
import {
    HookstreamParametricCurveMath as CurveMath
} from "./libraries/HookstreamParametricCurveMath.sol";

/// @notice Fixed pure arithmetic companion; no state, authority, upgrade or token access.
/// @dev The hook constructs and immutably binds its own instance.
contract HookstreamCurveMathEngine {
    error InvalidRisk();
    error TradeCap();
    error ModelDomainExhausted();
    error NumericEnvelope();

    function validateRisk(CPS.RiskConfig calldata cfg) external pure {
        if (
            cfg.maxBaseTrade == 0 || cfg.maxQuoteTrade == 0 || cfg.maxBaseDepth == 0
                || cfg.maxQuoteDepth == 0 || cfg.maxBaseVolume == 0 || cfg.maxQuoteVolume == 0
                || cfg.maxBaseTrade > CurveTypes.MAX_AMOUNT
                || cfg.maxQuoteTrade > CurveTypes.MAX_AMOUNT
                || cfg.maxBaseDepth > CurveTypes.MAX_AMOUNT
                || cfg.maxQuoteDepth > CurveTypes.MAX_AMOUNT
                || cfg.maxBaseVolume > CurveTypes.MAX_AMOUNT
                || cfg.maxQuoteVolume > CurveTypes.MAX_AMOUNT || cfg.volumeWindow == 0
                || cfg.volumeWindow > 1 days || cfg.maxModelAge == 0 || cfg.maxModelAge > 300
                || cfg.minSpreadPpm >= CurveTypes.PPM || cfg.maxExtraSpreadBid >= CurveTypes.PPM
                || cfg.maxExtraSpreadAsk >= (1 << 20)
                || cfg.maxAbsTiltPpm > uint32(uint24(type(int24).max)) || cfg.minReferenceX18 == 0
                || cfg.maxReferenceX18 < cfg.minReferenceX18
                || cfg.maxTargetBaseRaw > CurveTypes.MAX_AMOUNT
        ) revert InvalidRisk();
    }

    struct SideBounds {
        int128 left;
        int128 right;
        uint128 rightFactorX18;
    }

    /// @dev A validated monotone side is bounded by its two endpoints for every fast update.
    function validateControls(
        CurveTypes.Controls calldata c,
        CPS.RiskConfig calldata risk,
        SideBounds calldata bid,
        SideBounds calldata ask,
        int128 z,
        uint8 baseDecimals,
        uint8 quoteDecimals,
        bool hasDiscounts
    ) external pure returns (uint256 packed) {
        if (
            c.referenceX18 < risk.minReferenceX18 || c.referenceX18 > risk.maxReferenceX18
                || uint256(c.tiltPpm < 0 ? -int256(c.tiltPpm) : int256(c.tiltPpm))
                    > risk.maxAbsTiltPpm
        ) revert InvalidRisk();
        packed = CurveControls.pack(
            c, risk.maxExtraSpreadBid, risk.maxExtraSpreadAsk, risk.maxRecoveryRate
        );
        uint128 effectiveReferenceX18 = CurveControls.normalizedReference(c);
        if (
            effectiveReferenceX18 < risk.minReferenceX18
                || effectiveReferenceX18 > risk.maxReferenceX18
        ) revert InvalidRisk();
        uint32 maxDiscount = hasDiscounts
            ? uint32(CurveTypes.PPM * risk.minSpreadPpm / (2 * CurveTypes.PPM - risk.minSpreadPpm))
            : 0;
        _validateSideLimits(bid, z, c, risk, baseDecimals, quoteDecimals, false, maxDiscount);
        _validateSideLimits(ask, z, c, risk, baseDecimals, quoteDecimals, true, 0);
    }

    struct QuoteInput {
        CurveTypes.Controls controls;
        int128 z;
        uint8 baseDecimals;
        uint8 quoteDecimals;
        bool buy;
        bool exactInput;
        uint256 specified;
        uint32 discount;
        uint24 feePips;
        uint256 baseLimit;
        uint256 quoteLimit;
    }

    struct Fill {
        uint256 makerIn;
        uint256 makerOut;
        uint256 takerIn;
        uint256 takerOut;
        uint256 baseAmount;
        uint256 quoteAmount;
        uint256 protocolFee;
    }

    function computeQuote(CurveTypes.Segment[] memory side, QuoteInput calldata input)
        external
        pure
        returns (Fill memory f)
    {
        CurveMath.Pricing memory price = _pricing(
            input.controls, input.baseDecimals, input.quoteDecimals, input.buy, input.discount
        );
        bool baseSpecified = input.buy != input.exactInput;
        if (baseSpecified) {
            f.baseAmount = input.specified;
            f.quoteAmount = CurveMath.quoteBase(side, input.z, input.specified, input.buy, price);
        } else {
            (f.baseAmount,) =
                CurveMath.inverseQuote(side, input.z, input.specified, input.buy, price, false);
            if (input.buy) f.baseAmount = _fundedBuyAmount(side, input, price, f.baseAmount);
            f.quoteAmount = input.specified;
        }
        if (f.baseAmount == 0 || f.quoteAmount == 0) revert CurveMath.InvalidAmount();
        f.makerIn = input.buy ? f.quoteAmount : f.baseAmount;
        f.makerOut = input.buy ? f.baseAmount : f.quoteAmount;
        f.protocolFee = input.feePips == 0
            ? 0
            : Math.mulDiv(
                input.exactInput ? f.makerOut : f.makerIn,
                input.feePips,
                input.exactInput ? 1_000_000 : 1_000_000 - input.feePips,
                Math.Rounding.Ceil
            );
        if (input.exactInput && f.protocolFee >= f.makerOut) revert CurveMath.InvalidAmount();
        f.takerIn = f.makerIn + (input.exactInput ? 0 : f.protocolFee);
        f.takerOut = f.makerOut - (input.exactInput ? f.protocolFee : 0);
    }

    /// @dev In an exact-input buy, the maker can retain rounding only if one
    /// more gross base atom could execute within both live token limits.
    function _fundedBuyAmount(
        CurveTypes.Segment[] memory side,
        QuoteInput calldata input,
        CurveMath.Pricing memory price,
        uint256 quantity
    ) private pure returns (uint256) {
        // Keep invalid/dust and ordinary limit reverts on their existing paths.
        // The hook always checks the returned fill against its specific risk limits.
        if (quantity == 0 || input.baseLimit == 0 || input.specified > input.quoteLimit) {
            return quantity;
        }
        uint256 funded = Math.min(quantity, input.baseLimit);
        uint256 cost = CurveMath.quoteBase(side, input.z, funded, true, price);
        // Several consecutive quantities can cost the same quote atom. If that
        // plateau straddles the stock or risk boundary, deliver its funded end.
        if (input.specified == cost) return funded;
        if (quantity > input.baseLimit) return quantity;
        if (
            quantity == input.baseLimit
                || CurveMath.quoteBase(side, input.z, quantity + 1, true, price) > input.quoteLimit
        ) revert CurveMath.ExecutableCapacityExceeded();
        return quantity;
    }

    function _validateSideLimits(
        SideBounds calldata side,
        int128 z,
        CurveTypes.Controls calldata c,
        CPS.RiskConfig calldata risk,
        uint8 baseDecimals,
        uint8 quoteDecimals,
        bool buy,
        uint32 discount
    ) private pure {
        // A nonempty side has strictly positive endpoint factors after validateModel.
        if (side.rightFactorX18 == 0) return;
        if (
            z < side.left || z > side.right
                || (c.recoveryRate != 0 && (side.left > 0 || side.right < 0))
        ) {
            revert ModelDomainExhausted();
        }
        uint256 span = uint256(int256(side.right) - side.left);
        if (span > risk.maxBaseDepth) revert TradeCap();
        CurveMath.Pricing memory price = _pricing(c, baseDecimals, quoteDecimals, buy, discount);
        uint256 bound = Math.mulDiv(
            span * side.rightFactorX18, price.numerator, price.denominator, Math.Rounding.Ceil
        );
        // Whole-domain rectangle plus at most one rounding unit per segment.
        if (bound > CurveTypes.MAX_AMOUNT - 8 || bound + 8 > risk.maxQuoteDepth) {
            revert NumericEnvelope();
        }
    }

    function _pricing(
        CurveTypes.Controls memory c,
        uint8 baseDecimals,
        uint8 quoteDecimals,
        bool buy,
        uint32 discount
    ) private pure returns (CurveMath.Pricing memory price) {
        price = CurveMath.pricing(c, baseDecimals, quoteDecimals, buy);
        if (discount != 0) {
            price.numerator *= buy ? CurveTypes.PPM - discount : CurveTypes.PPM + discount;
            price.denominator *= CurveTypes.PPM;
        }
    }

    function validateModel(
        CurveTypes.Segment[] calldata bids,
        CurveTypes.Segment[] calldata asks,
        CurveTypes.Controls memory intrinsicControls,
        uint32 minSpreadPpm
    ) external pure {
        intrinsicControls.extraSpreadBid = 0;
        intrinsicControls.extraSpreadAsk = 0;
        CurveMath.validateSide(bids, CurveTypes.PIECE_CAP);
        CurveMath.validateSide(asks, CurveTypes.PIECE_CAP);
        CurveMath.validateCrossing(bids, asks, intrinsicControls, minSpreadPpm);
    }
}
