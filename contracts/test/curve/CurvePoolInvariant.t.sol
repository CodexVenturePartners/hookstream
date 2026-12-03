// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {CurvePoolTestBase, ICurvePoolRouter} from "./helpers/CurvePoolTestBase.sol";

contract CurvePoolInvariantHandler is Test {
    HookstreamCurveHook public immutable hook;
    ICurvePoolRouter public immutable router;
    bytes32 public immutable poolA;
    bytes32 public immutable poolB;
    address private immutable _keeperA;
    address private immutable _keeperB;
    bool public badOtherPoolMutation;
    bool public badRollback;
    bool public badRiskAccounting;
    bool public badQuote;
    bool public authorityEscape;
    uint256 public fills;
    uint256 public rejectedTrades;
    uint256 public publications;

    constructor(
        HookstreamCurveHook h,
        ICurvePoolRouter r,
        bytes32 a,
        bytes32 b,
        address ka,
        address kb
    ) {
        hook = h;
        router = r;
        poolA = a;
        poolB = b;
        _keeperA = ka;
        _keeperB = kb;
        S.State memory s = h.getState(a);
        IERC20(Currency.unwrap(s.key.currency0)).approve(address(r), type(uint256).max);
        IERC20(Currency.unwrap(s.key.currency1)).approve(address(r), type(uint256).max);
    }

    function trade(uint256 seed) external {
        bytes32 id = seed & 1 == 0 ? poolA : poolB;
        bytes32 other = id == poolA ? poolB : poolA;
        S.State memory before = hook.getState(id);
        bytes32 beforeOther = _hash(other);
        bytes32 beforeSelf = _hash(id);
        bool sell = seed & 2 == 0;
        bool exact = seed & 4 == 0;
        bool direction = sell == before.baseIsCurrency0;
        uint128 amount = sell == exact ? uint128(1e15 + seed % 1e14) : uint128(3e6 + seed % 100_000);
        S.Quote memory q;
        bool quoteOk;
        try hook.quote(id, address(router), direction, exact, amount) returns (
            S.Quote memory quoted
        ) {
            q = quoted;
            quoteOk = true;
        } catch {}
        try router.swap(hook.poolKey(id), direction, exact, amount, exact ? 0 : type(uint128).max) {
            ++fills;
            if (!quoteOk) badQuote = true;
            S.State memory after_ = hook.getState(id);
            uint256 baseLeg = sell ? q.takerIn : q.makerOut;
            uint256 quoteLeg = sell ? q.makerOut : q.takerIn;
            if (
                after_.baseVolumeUsed != uint256(before.baseVolumeUsed) + baseLeg
                    || after_.quoteVolumeUsed != uint256(before.quoteVolumeUsed) + quoteLeg
            ) badRiskAccounting = true;
            if (after_.fillSequence != before.fillSequence + 1 || after_.nonce != before.nonce) {
                badQuote = true;
            }
        } catch {
            ++rejectedTrades;
            if (_hash(id) != beforeSelf) badRollback = true;
        }
        if (_hash(other) != beforeOther) badOtherPoolMutation = true;
    }

    function keep(uint256 seed) external {
        bytes32 id = seed & 1 == 0 ? poolA : poolB;
        bytes32 other = id == poolA ? poolB : poolA;
        bytes32 beforeOther = _hash(other);
        bytes32 beforeSelf = _hash(id);
        S.State memory before = hook.getState(id);
        S.Envelope memory e = _envelope(id, before);
        if (seed & 2 != 0) ++e.nonce;
        vm.prank(id == poolA ? _keeperA : _keeperB);
        try hook.updateReference(id, before.controls, 0, CurveTypes.PositionMode.Keep, e) {
            ++publications;
            S.State memory after_ = hook.getState(id);
            if (
                after_.stock0 != before.stock0 || after_.stock1 != before.stock1
                    || after_.baseVolumeUsed != before.baseVolumeUsed
                    || after_.quoteVolumeUsed != before.quoteVolumeUsed
                    || after_.effectiveZ != before.effectiveZ
            ) badRiskAccounting = true;
        } catch {
            if (_hash(id) != beforeSelf) badRollback = true;
        }
        if (_hash(other) != beforeOther) badOtherPoolMutation = true;
    }

    function replace(uint256 seed) external {
        bytes32 id = seed & 1 == 0 ? poolA : poolB;
        bytes32 other = id == poolA ? poolB : poolA;
        bytes32 beforeOther = _hash(other);
        bytes32 beforeSelf = _hash(id);
        S.State memory before = hook.getState(id);
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = hook.getModel(id);
        S.Envelope memory e = _envelope(id, before);
        uint128 target = before.baseIsCurrency0 ? before.stock0 : before.stock1;
        vm.prank(id == poolA ? _keeperA : _keeperB);
        try hook.publishModel(
            id, bids, asks, before.controls, target, CurveTypes.PositionMode.Recenter, e
        ) {
            ++publications;
            S.State memory after_ = hook.getState(id);
            if (
                after_.stock0 != before.stock0 || after_.stock1 != before.stock1
                    || after_.baseVolumeUsed != before.baseVolumeUsed
                    || after_.quoteVolumeUsed != before.quoteVolumeUsed
            ) badRiskAccounting = true;
        } catch {
            if (_hash(id) != beforeSelf) badRollback = true;
        }
        if (_hash(other) != beforeOther) badOtherPoolMutation = true;
    }

    function advance(uint16 seconds_) external {
        vm.warp(block.timestamp + seconds_ % 20);
    }

    function unauthorized(uint256 seed) external {
        bytes32 id = seed & 1 == 0 ? poolA : poolB;
        try hook.withdrawPool(id, 1, 0) {
            authorityEscape = true;
        }
            catch {}
        try hook.resumePool(id) {
            authorityEscape = true;
        }
            catch {}
        try hook.setKeeper(id, address(this)) {
            authorityEscape = true;
        }
            catch {}
    }

    function _envelope(bytes32 id, S.State memory s) private view returns (S.Envelope memory e) {
        e.poolId = id;
        e.nonce = s.nonce + 1;
        e.expectedModelVersion = s.modelVersion;
        e.controlEpoch = s.controlEpoch;
        e.observedAt = uint40(block.timestamp);
        e.validUntil = uint40(block.timestamp + 60);
        e.maxBase = type(uint128).max;
        e.maxQuote = type(uint128).max;
    }

    function _hash(bytes32 id) private view returns (bytes32) {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = hook.getModel(id);
        return keccak256(abi.encode(hook.getState(id), bids, asks));
    }
}

contract CurvePoolInvariantTest is CurvePoolTestBase {
    CurvePoolInvariantHandler internal handler;

    function setUp() public override {
        super.setUp();
        S.RiskConfig memory r = _risk();
        r.maxBaseVolume = 1e16;
        r.maxQuoteVolume = 30e6;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        vm.prank(MAKER_B);
        hook.configureRisk(idB, r);
        _publish(idA, MAKER_A, 100e18);
        _publish(idB, MAKER_B, 100e18);
        handler = new CurvePoolInvariantHandler(hook, router, idA, idB, KEEPER_A, KEEPER_B);
        base.mint(address(handler), 10_000e18);
        quoteToken.mint(address(handler), 26_000_000e6);
        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = handler.trade.selector;
        selectors[1] = handler.keep.selector;
        selectors[2] = handler.replace.selector;
        selectors[3] = handler.advance.selector;
        selectors[4] = handler.unauthorized.selector;
        targetSelector(FuzzSelector(address(handler), selectors));
        targetContract(address(handler));
    }

    function testHandlerActuallyExecutesAndReachesRejection() public {
        for (uint256 i; i < 30; ++i) {
            handler.trade(0);
        }
        assertGt(handler.fills(), 0);
        assertGt(handler.rejectedTrades(), 0);
        invariantPoolIsolationAuthorityConservationAndRisk();
    }

    function invariantPoolIsolationAuthorityConservationAndRisk() public view {
        assertFalse(handler.badOtherPoolMutation());
        assertFalse(handler.badRollback());
        assertFalse(handler.badRiskAccounting());
        assertFalse(handler.badQuote());
        assertFalse(handler.authorityEscape());
        S.State memory a = hook.getState(idA);
        S.State memory b = hook.getState(idB);
        assertEq(a.maker, MAKER_A);
        assertEq(b.maker, MAKER_B);
        assertLe(a.baseVolumeUsed, a.risk.maxBaseVolume);
        assertLe(a.quoteVolumeUsed, a.risk.maxQuoteVolume);
        assertLe(b.baseVolumeUsed, b.risk.maxBaseVolume);
        assertLe(b.quoteVolumeUsed, b.risk.maxQuoteVolume);
        _assertClaims();
    }
}
