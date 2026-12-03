// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice FP1 curve vocabulary. The shipping piece cap is a compile-time constant.
library CurveTypes {
    uint256 internal constant PIECE_CAP = 8;
    uint256 internal constant PPM = 1_000_000;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant MAX_AMOUNT = uint256(uint128(type(int128).max));

    enum PositionMode {
        Keep,
        Recenter
    }

    struct Segment {
        int128 leftRaw;
        int128 rightRaw;
        uint128 leftFactorX18;
        uint128 rightFactorX18;
    }

    struct Controls {
        uint128 referenceX18;
        int24 tiltPpm;
        uint32 extraSpreadBid;
        uint32 extraSpreadAsk;
        uint64 recoveryRate;
    }

    struct RecoveryAnchor {
        int128 z;
        uint40 lastTouched;
        uint40 validUntil;
        bool paused;
        bool cancelled;
    }
}
