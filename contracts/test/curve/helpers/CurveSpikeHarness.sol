// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurveTypes} from "../../../src/libraries/CurveTypes.sol";
import {CurveControls} from "../../../src/libraries/CurveControls.sol";
import {CurveRecovery} from "../../../src/libraries/CurveRecovery.sol";
import {
    HookstreamParametricCurveMath as CurveMath
} from "../../../src/libraries/HookstreamParametricCurveMath.sol";

/// @notice FP1 GAS HARNESS ONLY. No PoolManager, actual tokens/claims, fees or keeper.
/// @dev Measures curve validation/storage/arithmetic and representative inventory writes.
abstract contract CurveSpikeHarness {
    error OwnerOnly();
    error Inactive();
    error Backing();
    error TargetOutsideDomain();
    error InvalidPositionIntent();

    address public immutable owner;
    uint256 public controlsWord;
    CurveTypes.RecoveryAnchor public anchor;
    CurveTypes.Segment[] internal bids;
    CurveTypes.Segment[] internal asks;
    uint128 public baseStock = 100e18;
    uint128 public quoteStock = 10_000_000e6;
    uint128 public baseDebt;
    uint128 public quoteDebt;
    uint64 public nonce;
    uint64 public modelVersion;
    uint64 public fillSequence;

    constructor() {
        owner = msg.sender;
    }
    modifier onlyOwner() {
        if (msg.sender != owner) revert OwnerOnly();
        _;
    }
    function pieceCap() public pure virtual returns (uint256);

    function publishModel(
        CurveTypes.Segment[] memory bid,
        CurveTypes.Segment[] memory ask,
        CurveTypes.Controls memory controls,
        uint128 target,
        uint40 validUntil,
        CurveTypes.PositionMode positionMode
    ) external onlyOwner {
        _checkpoint();
        if (validUntil <= block.timestamp || bid.length + ask.length == 0) revert Inactive();
        uint256 word = CurveControls.pack(controls, 999_999, 1_048_575, type(uint64).max);
        CurveMath.validateSide(bid, pieceCap());
        CurveMath.validateSide(ask, pieceCap());
        CurveTypes.Controls memory intrinsic = CurveTypes.Controls(
            controls.referenceX18, controls.tiltPpm, 0, 0, controls.recoveryRate
        );
        CurveMath.validateCrossing(bid, ask, intrinsic, 500);
        int128 z = _positionForUpdate(target, positionMode);
        _requireDomain(bid, z, controls.recoveryRate);
        _requireDomain(ask, z, controls.recoveryRate);
        delete bids;
        delete asks;
        for (uint256 i; i < bid.length; ++i) {
            bids.push(bid[i]);
        }
        for (uint256 i; i < ask.length; ++i) {
            asks.push(ask[i]);
        }
        controlsWord = word;
        anchor = CurveTypes.RecoveryAnchor(z, uint40(block.timestamp), validUntil, false, false);
        ++nonce;
        ++modelVersion;
    }

    function updateReference(
        CurveTypes.Controls memory controls,
        uint128 target,
        uint40 validUntil,
        CurveTypes.PositionMode positionMode
    ) external onlyOwner {
        _checkpoint();
        if (modelVersion == 0 || anchor.paused || anchor.cancelled || validUntil <= block.timestamp)
        {
            revert Inactive();
        }
        int128 z = _positionForUpdate(target, positionMode);
        uint256 word = CurveControls.pack(controls, 999_999, 1_048_575, type(uint64).max);
        _requireStoredDomain(bids, z, controls.recoveryRate);
        _requireStoredDomain(asks, z, controls.recoveryRate);
        controlsWord = word;
        anchor.z = z;
        anchor.lastTouched = uint40(block.timestamp);
        anchor.validUntil = validUntil;
        ++nonce;
    }

    function quote(bool buy, bool baseSpecified, uint256 amount, bool forceSearch)
        public
        view
        returns (uint256 baseAmount, uint256 quoteAmount, bool fallbackUsed)
    {
        _requireLive();
        int128 z = effectiveZ();
        CurveTypes.Segment[] memory side = buy ? asks : bids;
        CurveMath.Pricing memory price =
            CurveMath.pricing(CurveControls.unpack(controlsWord), 18, 6, buy);
        if (baseSpecified) {
            return (amount, CurveMath.quoteBase(side, z, amount, buy, price), false);
        }
        (baseAmount, fallbackUsed) =
            CurveMath.inverseQuote(side, z, amount, buy, price, forceSearch);
        return (baseAmount, amount, fallbackUsed);
    }

    function swap(bool buy, bool baseSpecified, uint256 amount, bool forceSearch)
        external
        returns (uint256 baseAmount, uint256 quoteAmount, bool fallbackUsed)
    {
        (baseAmount, quoteAmount, fallbackUsed) = quote(buy, baseSpecified, amount, forceSearch);
        _checkpoint();
        if ((buy && baseAmount > baseStock) || (!buy && quoteAmount > quoteStock)) {
            revert Backing();
        }
        baseStock = uint128(buy ? baseStock - baseAmount : baseStock + baseAmount);
        quoteStock = uint128(buy ? quoteStock + quoteAmount : quoteStock - quoteAmount);
        anchor.z = int128(
            buy ? int256(anchor.z) + int256(baseAmount) : int256(anchor.z) - int256(baseAmount)
        );
        baseDebt += uint128(baseAmount);
        quoteDebt += uint128(quoteAmount);
        ++fillSequence;
    }

    function effectiveZ() public view returns (int128) {
        return CurveRecovery.effectiveZ(
            anchor, CurveControls.unpack(controlsWord).recoveryRate, uint40(block.timestamp)
        );
    }

    function checkpoint() external {
        _checkpoint();
    }

    function pause() external onlyOwner {
        _checkpoint();
        anchor.paused = true;
    }

    function cancel() external onlyOwner {
        _checkpoint();
        anchor.cancelled = true;
    }

    function shapeHash() external view returns (bytes32) {
        return keccak256(abi.encode(bids, asks));
    }

    function _checkpoint() internal {
        if (anchor.paused || anchor.cancelled) return;
        anchor.z = effectiveZ();
        uint40 now_ = uint40(block.timestamp);
        if (now_ > anchor.lastTouched) {
            anchor.lastTouched = now_ < anchor.validUntil ? now_ : anchor.validUntil;
        }
    }

    function _newCoordinate(uint128 target) private view returns (int128) {
        int256 z = int256(uint256(target)) - int256(uint256(baseStock));
        if (z < type(int128).min || z > type(int128).max) revert TargetOutsideDomain();
        return int128(z);
    }

    function _positionForUpdate(uint128 target, CurveTypes.PositionMode positionMode)
        private
        view
        returns (int128)
    {
        if (positionMode == CurveTypes.PositionMode.Keep) {
            if (target != 0 || modelVersion == 0) revert InvalidPositionIntent();
            return anchor.z;
        }
        return _newCoordinate(target);
    }

    function _requireDomain(CurveTypes.Segment[] memory side, int128 z, uint64 rate) private pure {
        if (side.length == 0) return;
        if (z < side[0].leftRaw || z > side[side.length - 1].rightRaw) {
            revert TargetOutsideDomain();
        }
        if (rate > 0 && (side[0].leftRaw > 0 || side[side.length - 1].rightRaw < 0)) {
            revert TargetOutsideDomain();
        }
    }

    function _requireLive() private view {
        if (anchor.paused || anchor.cancelled || block.timestamp >= anchor.validUntil) {
            revert Inactive();
        }
    }

    function _requireStoredDomain(CurveTypes.Segment[] storage side, int128 z, uint64 rate)
        private
        view
    {
        if (side.length == 0) return;
        int128 first = side[0].leftRaw;
        int128 last = side[side.length - 1].rightRaw;
        if (z < first || z > last || (rate > 0 && (first > 0 || last < 0))) {
            revert TargetOutsideDomain();
        }
    }
}

contract CurveSpike8 is CurveSpikeHarness {
    function pieceCap() public pure override returns (uint256) {
        return CurveTypes.PIECE_CAP;
    }
}

/// @dev Separate compile-time comparison artifact; not a runtime configuration.
contract CurveSpike16 is CurveSpikeHarness {
    function pieceCap() public pure override returns (uint256) {
        return 16;
    }
}
