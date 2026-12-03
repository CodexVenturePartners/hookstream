// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";

/// @notice Demo-only keeper that anyone may call. A testnet maker names it as their pool's
/// keeper so a visitor's own transaction can re-arm a quote that has lapsed (a quote lives at
/// most 300 s and nobody runs a pricing engine for the demo pools).
/// @dev It can only extend the life of what the maker already published: it reads the pool's
/// current controls from the hook and sends them back unchanged in Keep mode, with a fresh
/// envelope. It never calls publishModel or cancelModel and takes no price from its caller.
/// Never name it keeper of a pool that holds anything of value: re-arming an old price on a
/// live market hands the difference to whoever trades next.
contract DemoOpenKeeper {
    HookstreamCurveHook public immutable hook;
    /// @notice A quote with less than this many seconds left is re-armed.
    uint256 public constant MIN_LEFT = 30;

    event Rearmed(bytes32 indexed id, address indexed by, uint64 nonce, uint40 validUntil);

    constructor(HookstreamCurveHook hook_) {
        hook = hook_;
    }

    /// @notice True when `refresh` would send an update for this pool.
    function lapsed(bytes32 id) external view returns (bool) {
        return hook.getState(id).anchor.validUntil < block.timestamp + MIN_LEFT;
    }

    /// @notice Re-arm the pool's quote if it has lapsed or is about to. Open to anyone.
    /// @return sent Whether an update was sent.
    function refresh(bytes32 id) external returns (bool sent) {
        S.State memory s = hook.getState(id);
        if (s.anchor.validUntil >= block.timestamp + MIN_LEFT) return false;
        S.Envelope memory e;
        e.poolId = id;
        e.nonce = s.nonce + 1;
        e.expectedModelVersion = s.modelVersion;
        e.controlEpoch = s.controlEpoch;
        e.observedAt = uint40(block.timestamp);
        e.validUntil = uint40(block.timestamp + s.risk.maxModelAge);
        e.maxBase = type(uint128).max;
        e.maxQuote = type(uint128).max;
        hook.updateReference(id, s.controls, 0, CurveTypes.PositionMode.Keep, e);
        emit Rearmed(id, msg.sender, e.nonce, e.validUntil);
        return true;
    }
}
