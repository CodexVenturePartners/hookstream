// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {HookstreamCurveHook} from "./HookstreamCurveHook.sol";
import {CurvePoolStorage as CPS} from "./libraries/CurvePoolStorage.sol";
import {CurveTypes} from "./libraries/CurveTypes.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";

/// @notice Atomic pool-scoped model readout; shared claims are labelled separately.
contract HookstreamCurveLens {
    using CurrencyLibrary for Currency;
    string public constant VERSION = "shared-curve-v2";

    struct Snapshot {
        uint256 chainId;
        uint256 blockNumber;
        uint256 timestamp;
        address hook;
        bytes32 poolId;
        address caller;
        CPS.State state;
        CurveTypes.Segment[] bids;
        CurveTypes.Segment[] asks;
        uint32 callerDiscountPpm;
        uint256 actualHookClaims0;
        uint256 actualHookClaims1;
        uint256 aggregateLiability0;
        uint256 aggregateLiability1;
        // Live protocol-fee context. Valid is false when the hook's fee read reverts.
        bool feeContextValid;
        uint24 feePipsZeroForOne;
        uint24 feePipsOneForZero;
        address feeCollector;
    }

    function read(HookstreamCurveHook hook, bytes32 poolId, address caller)
        external
        view
        returns (Snapshot memory s)
    {
        s.chainId = block.chainid;
        s.blockNumber = block.number;
        s.timestamp = block.timestamp;
        s.hook = address(hook);
        s.poolId = poolId;
        s.caller = caller;
        s.state = hook.getState(poolId);
        (s.bids, s.asks) = hook.getModel(poolId);
        s.callerDiscountPpm = hook.discountPpm(poolId, caller);
        s.actualHookClaims0 =
            hook.poolManager().balanceOf(address(hook), s.state.key.currency0.toId());
        s.actualHookClaims1 =
            hook.poolManager().balanceOf(address(hook), s.state.key.currency1.toId());
        s.aggregateLiability0 = hook.aggregateLiability(Currency.unwrap(s.state.key.currency0));
        s.aggregateLiability1 = hook.aggregateLiability(Currency.unwrap(s.state.key.currency1));
        _readFees(hook, poolId, s);
    }

    function _readFees(HookstreamCurveHook hook, bytes32 poolId, Snapshot memory s) private view {
        try hook.feeContext(poolId, true) returns (uint24 fee, address collector) {
            s.feePipsZeroForOne = fee;
            s.feeCollector = collector;
        } catch {
            return;
        }
        try hook.feeContext(poolId, false) returns (uint24 fee, address collector) {
            s.feePipsOneForZero = fee;
            if (collector != address(0)) s.feeCollector = collector;
        } catch {
            return;
        }
        s.feeContextValid = true;
    }

    function quote(
        HookstreamCurveHook hook,
        bytes32 poolId,
        address caller,
        bool zeroForOne,
        bool exactInput,
        uint256 specified
    ) external view returns (CPS.Quote memory) {
        return hook.quote(poolId, caller, zeroForOne, exactInput, specified);
    }
}
