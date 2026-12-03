// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurveTypes} from "./CurveTypes.sol";

/// @notice R8: one timestamp-projected coordinate; no token/risk/identity access.
library CurveRecovery {
    error InvalidTimestamp();

    function effectiveZ(CurveTypes.RecoveryAnchor memory anchor, uint64 rate, uint40 timestamp)
        internal
        pure
        returns (int128)
    {
        if (timestamp < anchor.lastTouched) revert InvalidTimestamp();
        if (anchor.paused || anchor.cancelled || rate == 0 || anchor.z == 0) return anchor.z;
        uint40 through = timestamp < anchor.validUntil ? timestamp : anchor.validUntil;
        if (through <= anchor.lastTouched) return anchor.z;
        // 64 rate bits + 40 elapsed bits fit comfortably in uint256.
        uint256 decay = uint256(rate) * uint256(through - anchor.lastTouched);
        uint256 magnitude = uint256(anchor.z < 0 ? -int256(anchor.z) : int256(anchor.z));
        if (decay >= magnitude) return 0;
        int256 remaining = int256(magnitude - decay);
        return int128(anchor.z < 0 ? -remaining : remaining);
    }
}
