// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurveTypes} from "./CurveTypes.sol";

/// @notice Explicit 128+24+20+20+64 packing; no silently truncated ABI fields.
library CurveControls {
    error InvalidControls();

    uint256 private constant EXTRA_MASK = (uint256(1) << 20) - 1;

    function pack(
        CurveTypes.Controls memory controls,
        uint32 maxBidExtra,
        uint32 maxAskExtra,
        uint64 maxRecoveryRate
    ) internal pure returns (uint256 word) {
        if (
            controls.referenceX18 == 0 || controls.tiltPpm <= -1_000_000
                || controls.extraSpreadBid >= CurveTypes.PPM || controls.extraSpreadBid > EXTRA_MASK
                || controls.extraSpreadAsk > EXTRA_MASK || controls.extraSpreadBid > maxBidExtra
                || controls.extraSpreadAsk > maxAskExtra || controls.recoveryRate > maxRecoveryRate
        ) revert InvalidControls();
        normalizedReference(controls);
        word = uint256(controls.referenceX18) | uint256(uint24(controls.tiltPpm)) << 128
            | uint256(controls.extraSpreadBid) << 152 | uint256(controls.extraSpreadAsk) << 172
            | uint256(controls.recoveryRate) << 192;
    }

    function unpack(uint256 word) internal pure returns (CurveTypes.Controls memory controls) {
        controls.referenceX18 = uint128(word);
        controls.tiltPpm = int24(uint24(word >> 128));
        controls.extraSpreadBid = uint32((word >> 152) & EXTRA_MASK);
        controls.extraSpreadAsk = uint32((word >> 172) & EXTRA_MASK);
        controls.recoveryRate = uint64(word >> 192);
    }

    function normalizedReference(CurveTypes.Controls memory controls)
        internal
        pure
        returns (uint128)
    {
        if (controls.referenceX18 == 0 || controls.tiltPpm <= -1_000_000) {
            revert InvalidControls();
        }
        uint256 value = uint256(controls.referenceX18)
            * uint256(int256(CurveTypes.PPM) + controls.tiltPpm) / CurveTypes.PPM;
        if (value == 0 || value > type(uint128).max) revert InvalidControls();
        return uint128(value);
    }
}
