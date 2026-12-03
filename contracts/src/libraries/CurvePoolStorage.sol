// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurveTypes} from "./CurveTypes.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";

/// @notice Shared-hook vocabulary. Stock values are pool allocations, never aggregate claims.
library CurvePoolStorage {
    struct RiskConfig {
        uint128 maxBaseTrade;
        uint128 maxQuoteTrade;
        uint128 maxBaseDepth;
        uint128 maxQuoteDepth;
        uint128 maxBaseVolume;
        uint128 maxQuoteVolume;
        uint32 volumeWindow;
        uint32 maxModelAge;
        uint32 minSpreadPpm;
        uint32 maxExtraSpreadBid;
        uint32 maxExtraSpreadAsk;
        uint64 maxRecoveryRate;
        uint32 maxAbsTiltPpm;
        uint128 minReferenceX18;
        uint128 maxReferenceX18;
        uint128 maxTargetBaseRaw;
    }

    struct Envelope {
        bytes32 poolId;
        uint64 nonce;
        uint64 expectedModelVersion;
        uint64 controlEpoch;
        uint40 observedAt;
        uint40 validUntil;
        uint128 minBase;
        uint128 maxBase;
        uint128 minQuote;
        uint128 maxQuote;
    }

    struct Pool {
        PoolKey key;
        address maker;
        address keeper;
        address guardian;
        bool baseIsCurrency0;
        uint8 decimals0;
        uint8 decimals1;
        bool configured;
        bool requiresFullPublication;
        uint128 stock0;
        uint128 stock1;
        uint256 controlsWord;
        CurveTypes.RecoveryAnchor anchor;
        uint64 nonce;
        uint64 modelVersion;
        uint64 controlEpoch;
        uint64 fillSequence;
        uint64 discountEpoch;
        bool hasDiscounts;
        uint128 baseDebt;
        uint128 quoteDebt;
        uint40 debtTimestamp;
        RiskConfig risk;
        CurveTypes.Segment[] bids;
        CurveTypes.Segment[] asks;
    }

    struct State {
        PoolKey key;
        address maker;
        address keeper;
        address guardian;
        bool baseIsCurrency0;
        uint8 decimals0;
        uint8 decimals1;
        bool configured;
        bool requiresFullPublication;
        uint128 stock0;
        uint128 stock1;
        CurveTypes.Controls controls;
        CurveTypes.RecoveryAnchor anchor;
        int128 effectiveZ;
        uint64 nonce;
        uint64 modelVersion;
        uint64 controlEpoch;
        uint64 fillSequence;
        uint64 discountEpoch;
        uint128 baseVolumeUsed;
        uint128 quoteVolumeUsed;
        RiskConfig risk;
    }

    struct Quote {
        uint256 makerIn;
        uint256 makerOut;
        uint256 takerIn;
        uint256 takerOut;
        uint256 baseAmount;
        uint256 quoteAmount;
        uint256 protocolFee;
        uint24 feePips;
        address feeCurrency;
        address collector;
        int128 positionBefore;
        int128 positionAfter;
        uint32 discountPpm;
        uint64 nonce;
        uint64 modelVersion;
        uint64 controlEpoch;
    }

    struct Discount {
        uint64 epoch;
        uint32 ppm;
    }
}
