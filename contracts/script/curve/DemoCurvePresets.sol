// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";

/// @notice Fixture curve shapes for the public demo. These are illustrative shapes, not a
/// pricing strategy: every factor is a constant multiple of the reference price.
/// @dev Inventory coordinate z is in base-token raw units (18 decimals). Each side covers
/// z in [-10, +10] base tokens. A factor of 1.0005e18 prices 5 bps above the reference.
library DemoCurvePresets {
    uint256 internal constant WAD = 1e18;
    uint8 internal constant COUNT = 6;

    uint8 internal constant REFERENCE = 0;
    uint8 internal constant TIGHT = 1;
    uint8 internal constant INVENTORY_SKEW = 2;
    uint8 internal constant PIECEWISE_IMPACT = 3;
    uint8 internal constant DEFENSIVE = 4;
    /// @dev Sloped shape with 0.5 base/s recovery. After a 5 base buy the marginal ask is
    /// 15 bps; recovery brings it to 11 bps after 4 s and 5 bps after 10 s.
    uint8 internal constant RECOVERY = 5;

    /// @dev Demo reference price: 2,600 quote per base.
    uint128 internal constant REFERENCE_X18 = 2600e18;

    error UnknownPreset(uint8 id);

    function name(uint8 id) internal pure returns (string memory) {
        if (id == REFERENCE) return "reference";
        if (id == TIGHT) return "tight";
        if (id == INVENTORY_SKEW) return "inventory_skew";
        if (id == PIECEWISE_IMPACT) return "piecewise_impact";
        if (id == DEFENSIVE) return "defensive";
        if (id == RECOVERY) return "recovery";
        revert UnknownPreset(id);
    }

    function preset(uint8 id)
        internal
        pure
        returns (
            CurveTypes.Segment[] memory bids,
            CurveTypes.Segment[] memory asks,
            CurveTypes.Controls memory controls
        )
    {
        controls.referenceX18 = REFERENCE_X18;
        if (id == REFERENCE) {
            bids = _one(-10e18, 10e18, 0.9995e18, 0.9995e18);
            asks = _one(-10e18, 10e18, 1.0005e18, 1.0005e18);
        } else if (id == TIGHT) {
            bids = _one(-10e18, 10e18, 0.9987e18, 1.0007e18);
            asks = _one(-10e18, 10e18, 0.9993e18, 1.0013e18);
        } else if (id == INVENTORY_SKEW) {
            bids = _one(-10e18, 10e18, 0.9987e18, 1.0007e18);
            asks = _one(-10e18, 10e18, 1.001e18, 1.003e18);
            controls.tiltPpm = -100;
        } else if (id == PIECEWISE_IMPACT) {
            bids = new CurveTypes.Segment[](4);
            bids[0] = CurveTypes.Segment(-10e18, 0, 0.9955e18, 0.9995e18);
            bids[1] = CurveTypes.Segment(0, 1e18, 0.9995e18, 0.9996e18);
            bids[2] = CurveTypes.Segment(1e18, 4e18, 0.9996e18, 1.0005e18);
            bids[3] = CurveTypes.Segment(4e18, 10e18, 1.0005e18, 1.0025e18);
            asks = new CurveTypes.Segment[](4);
            asks[0] = CurveTypes.Segment(-10e18, 0, 0.9995e18, 1.0005e18);
            asks[1] = CurveTypes.Segment(0, 0.5e18, 1.0005e18, 1.00055e18);
            asks[2] = CurveTypes.Segment(0.5e18, 2e18, 1.00055e18, 1.001e18);
            asks[3] = CurveTypes.Segment(2e18, 10e18, 1.001e18, 1.005e18);
        } else if (id == DEFENSIVE) {
            bids = _one(-10e18, 10e18, 0.9985e18, 1.0005e18);
            asks = _one(-10e18, 10e18, 0.9995e18, 1.0015e18);
            controls.extraSpreadBid = 2000;
            controls.extraSpreadAsk = 2000;
        } else if (id == RECOVERY) {
            bids = _one(-10e18, 10e18, 0.9975e18, 1.0015e18);
            asks = _one(-10e18, 10e18, 0.9985e18, 1.0025e18);
            controls.recoveryRate = 0.5e18;
        } else {
            revert UnknownPreset(id);
        }
    }

    /// @notice Demo risk limits. maxModelAge is the hook's ceiling (300 s), so a published
    /// quote lives at most five minutes; RefreshDemoQuotes renews it.
    function risk() internal pure returns (S.RiskConfig memory r) {
        r.maxBaseTrade = 10e18;
        r.maxQuoteTrade = 100_000e6;
        r.maxBaseDepth = 20e18;
        r.maxQuoteDepth = 100_000e6;
        r.maxBaseVolume = 100e18;
        r.maxQuoteVolume = 1_000_000e6;
        r.volumeWindow = 60;
        r.maxModelAge = 300;
        r.minSpreadPpm = 500;
        r.maxExtraSpreadBid = 10_000;
        r.maxExtraSpreadAsk = 10_000;
        r.maxRecoveryRate = 1e18;
        r.maxAbsTiltPpm = 50_000;
        r.minReferenceX18 = 1000e18;
        r.maxReferenceX18 = 5000e18;
        r.maxTargetBaseRaw = 200e18;
    }

    function _one(int128 left, int128 right, uint128 leftFactor, uint128 rightFactor)
        private
        pure
        returns (CurveTypes.Segment[] memory side)
    {
        side = new CurveTypes.Segment[](1);
        side[0] = CurveTypes.Segment(left, right, leftFactor, rightFactor);
    }
}
