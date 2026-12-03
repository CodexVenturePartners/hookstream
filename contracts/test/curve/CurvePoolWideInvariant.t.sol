// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {CurvePoolTestBase, ICurvePoolRouter} from "./helpers/CurvePoolTestBase.sol";

/// @dev Wider random-sequence coverage than CurvePoolInvariant (whose 2,000 x 50 run is
/// pinned by the export check): recovery, tilt, extra spreads, protocol fees, a caller
/// discount, multi-piece curves, funding, withdrawal, pause, cancel and reconfiguration.
contract CurvePoolWideHandler is Test {
    struct Roles {
        address maker;
        address keeper;
        address guardian;
    }

    HookstreamCurveHook public immutable hook;
    ICurvePoolRouter public immutable router;
    bytes32 public immutable poolA;
    bytes32 public immutable poolB;
    mapping(bytes32 => Roles) private _roles;
    mapping(bytes32 => uint64) private _rate;

    bool public badOtherPoolMutation;
    bool public badRollback;
    bool public badSettlement;
    bool public badPositionAccounting;
    bool public badRiskAccounting;
    bool public cancelResurrected;
    uint256 public fills;
    uint256 public updates;
    uint256 public custody;
    uint256 public stops;

    constructor(
        HookstreamCurveHook h,
        ICurvePoolRouter r,
        bytes32 a,
        bytes32 b,
        address[6] memory roles,
        uint64 rateA,
        uint64 rateB
    ) {
        hook = h;
        router = r;
        poolA = a;
        poolB = b;
        _roles[a] = Roles(roles[0], roles[1], roles[2]);
        _roles[b] = Roles(roles[3], roles[4], roles[5]);
        _rate[a] = rateA;
        _rate[b] = rateB;
        S.State memory s = h.getState(a);
        IERC20(Currency.unwrap(s.key.currency0)).approve(address(r), type(uint256).max);
        IERC20(Currency.unwrap(s.key.currency1)).approve(address(r), type(uint256).max);
    }

    // ------------------------------------------------------------ actions

    function trade(uint256 seed) external {
        bytes32 id = _id(seed);
        bytes32 other = _other(id);
        bytes32 beforeOther = _hash(other);
        bytes32 beforeSelf = _hash(id);
        S.State memory before = hook.getState(id);
        bool sell = seed & 2 == 0;
        bool exact = seed & 4 == 0;
        bool direction = sell == before.baseIsCurrency0;
        uint128 amount = sell == exact
            ? uint128(1e15 + (seed >> 8) % 3e18)
            : uint128(3e6 + (seed >> 8) % 6_000e6);
        S.Quote memory q;
        try hook.quote(id, address(router), direction, exact, amount) returns (S.Quote memory x) {
            q = x;
        } catch {
            return;
        }
        (int256 d0, int256 d1) = _balances(before);
        try router.swap(
            hook.poolKey(id), direction, exact, amount, uint128(exact ? q.takerOut : q.takerIn)
        ) {
            ++fills;
            S.State memory after_ = hook.getState(id);
            (int256 e0, int256 e1) = _balances(before);
            int256 inDelta = direction ? d0 - e0 : d1 - e1;
            int256 outDelta = direction ? e1 - d1 : e0 - d0;
            if (inDelta != int256(q.takerIn) || outDelta != int256(q.takerOut)) {
                badSettlement = true;
            }
            if (_sum(after_) != _sum(before)) badPositionAccounting = true;
            uint256 baseLeg = sell ? q.takerIn : q.makerOut;
            uint256 quoteLeg = sell ? q.makerOut : q.takerIn;
            if (
                after_.baseVolumeUsed != uint256(before.baseVolumeUsed) + baseLeg
                    || after_.quoteVolumeUsed != uint256(before.quoteVolumeUsed) + quoteLeg
            ) badRiskAccounting = true;
        } catch {
            if (_hash(id) != beforeSelf) badRollback = true;
        }
        if (_hash(other) != beforeOther) badOtherPoolMutation = true;
    }

    function fast(uint256 seed) external {
        bytes32 id = _id(seed);
        bytes32 other = _other(id);
        bytes32 beforeOther = _hash(other);
        bytes32 beforeSelf = _hash(id);
        S.State memory before = hook.getState(id);
        CurveTypes.Controls memory c = _controls(id, seed >> 8);
        bool recenter = seed & 2 != 0;
        uint128 target = recenter ? _target(before, seed >> 40) : 0;
        vm.prank(_roles[id].keeper);
        try hook.updateReference(
            id,
            c,
            target,
            recenter ? CurveTypes.PositionMode.Recenter : CurveTypes.PositionMode.Keep,
            _envelope(id, before)
        ) {
            ++updates;
            S.State memory after_ = hook.getState(id);
            if (
                after_.stock0 != before.stock0 || after_.stock1 != before.stock1
                    || after_.baseVolumeUsed != before.baseVolumeUsed
                    || after_.quoteVolumeUsed != before.quoteVolumeUsed
                    || after_.modelVersion != before.modelVersion
            ) badRiskAccounting = true;
            if (!recenter && after_.effectiveZ != before.effectiveZ) badPositionAccounting = true;
            if (recenter && int256(after_.effectiveZ) != int256(uint256(target)) - int256(uint256(_base(after_)))) {
                badPositionAccounting = true;
            }
            if (before.requiresFullPublication) cancelResurrected = true;
        } catch {
            if (_hash(id) != beforeSelf) badRollback = true;
        }
        if (_hash(other) != beforeOther) badOtherPoolMutation = true;
    }

    function replace(uint256 seed) external {
        bytes32 id = _id(seed);
        bytes32 other = _other(id);
        bytes32 beforeOther = _hash(other);
        bytes32 beforeSelf = _hash(id);
        S.State memory before = hook.getState(id);
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = _shape(seed >> 8);
        uint128 target = _target(before, seed >> 40);
        vm.prank(_roles[id].keeper);
        try hook.publishModel(
            id,
            bids,
            asks,
            _controls(id, seed >> 16),
            target,
            CurveTypes.PositionMode.Recenter,
            _envelope(id, before)
        ) {
            ++updates;
            S.State memory after_ = hook.getState(id);
            if (
                after_.stock0 != before.stock0 || after_.stock1 != before.stock1
                    || after_.baseVolumeUsed != before.baseVolumeUsed
                    || after_.quoteVolumeUsed != before.quoteVolumeUsed
                    || after_.requiresFullPublication
            ) badRiskAccounting = true;
        } catch {
            if (_hash(id) != beforeSelf) badRollback = true;
        }
        if (_hash(other) != beforeOther) badOtherPoolMutation = true;
    }

    function moveInventory(uint256 seed) external {
        bytes32 id = _id(seed);
        bytes32 other = _other(id);
        bytes32 beforeOther = _hash(other);
        S.State memory before = hook.getState(id);
        bool fund = seed & 2 == 0;
        uint128 baseAmount = uint128((seed >> 8) % 2e18);
        uint128 quoteAmount = uint128((seed >> 80) % 5_000e6);
        if (!fund) {
            baseAmount = uint128(baseAmount % (uint256(_base(before)) + 1));
            quoteAmount = uint128(quoteAmount % (uint256(_quote(before)) + 1));
        }
        if (baseAmount == 0 && quoteAmount == 0) return;
        (uint128 a0, uint128 a1) =
            before.baseIsCurrency0 ? (baseAmount, quoteAmount) : (quoteAmount, baseAmount);
        vm.prank(_roles[id].maker);
        if (fund) hook.fundPool(id, a0, a1);
        else hook.withdrawPool(id, a0, a1);
        ++custody;
        S.State memory after_ = hook.getState(id);
        if (_sum(after_) != _sum(before)) badPositionAccounting = true;
        if (
            after_.baseVolumeUsed != before.baseVolumeUsed
                || after_.quoteVolumeUsed != before.quoteVolumeUsed
        ) badRiskAccounting = true;
        if (_hash(other) != beforeOther) badOtherPoolMutation = true;
    }

    function stop(uint256 seed) external {
        bytes32 id = _id(seed);
        bytes32 other = _other(id);
        bytes32 beforeOther = _hash(other);
        Roles memory r = _roles[id];
        bool cancel = seed & 2 != 0;
        vm.prank(seed & 4 == 0 ? r.guardian : r.maker);
        if (cancel) hook.cancelModel(id);
        else hook.pausePool(id);
        ++stops;
        vm.prank(r.maker);
        hook.resumePool(id);
        S.State memory s = hook.getState(id);
        if (cancel && !s.requiresFullPublication) cancelResurrected = true;
        if (cancel) {
            vm.prank(r.keeper);
            try hook.updateReference(
                id, s.controls, 0, CurveTypes.PositionMode.Keep, _envelope(id, s)
            ) {
                cancelResurrected = true;
            } catch {}
        }
        if (_hash(other) != beforeOther) badOtherPoolMutation = true;
    }

    function reconfigure(uint256 seed) external {
        bytes32 id = _id(seed);
        bytes32 other = _other(id);
        bytes32 beforeOther = _hash(other);
        S.State memory before = hook.getState(id);
        vm.prank(_roles[id].maker);
        hook.configureRisk(id, before.risk);
        S.State memory after_ = hook.getState(id);
        if (
            !after_.requiresFullPublication || after_.baseVolumeUsed != before.baseVolumeUsed
                || after_.quoteVolumeUsed != before.quoteVolumeUsed
        ) badRiskAccounting = true;
        if (_hash(other) != beforeOther) badOtherPoolMutation = true;
    }

    function advance(uint16 seconds_) external {
        vm.warp(block.timestamp + seconds_ % 30);
    }

    // ------------------------------------------------------------ helpers

    function _controls(bytes32 id, uint256 seed)
        private
        view
        returns (CurveTypes.Controls memory c)
    {
        c.referenceX18 = uint128(2590e18 + (seed % 20e18));
        c.tiltPpm = int24(int256(seed >> 64) % 300);
        c.extraSpreadBid = uint32((seed >> 96) % 400);
        c.extraSpreadAsk = uint32((seed >> 128) % 400);
        c.recoveryRate = _rate[id];
    }

    function _shape(uint256 seed)
        private
        pure
        returns (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks)
    {
        uint128 step = uint128(seed % 1e15);
        if (seed & 1 == 0) {
            bids = new CurveTypes.Segment[](1);
            asks = new CurveTypes.Segment[](1);
            bids[0] = CurveTypes.Segment(-10e18, 10e18, 997_500e12, 1_001_500e12 - step);
            asks[0] = CurveTypes.Segment(-10e18, 10e18, 998_500e12 + step, 1_002_500e12);
        } else {
            bids = new CurveTypes.Segment[](2);
            asks = new CurveTypes.Segment[](2);
            bids[0] = CurveTypes.Segment(-10e18, 0, 996_000e12, 999_000e12);
            bids[1] = CurveTypes.Segment(0, 10e18, 999_000e12, 1_001_000e12 - step);
            asks[0] = CurveTypes.Segment(-10e18, 0, 999_000e12 + step, 1_001_000e12);
            asks[1] = CurveTypes.Segment(0, 10e18, 1_001_000e12, 1_004_000e12);
        }
    }

    function _target(S.State memory s, uint256 seed) private pure returns (uint128) {
        int256 offset = int256(seed % 8e18) - 4e18;
        int256 value = int256(uint256(_base(s))) + offset;
        return value < 0 ? 0 : uint128(uint256(value));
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

    function _balances(S.State memory s) private view returns (int256, int256) {
        return (
            int256(IERC20(Currency.unwrap(s.key.currency0)).balanceOf(address(this))),
            int256(IERC20(Currency.unwrap(s.key.currency1)).balanceOf(address(this)))
        );
    }

    /// z + base stock: unchanged by fills, funding and withdrawal at a fixed timestamp.
    function _sum(S.State memory s) private pure returns (int256) {
        return int256(s.effectiveZ) + int256(uint256(_base(s)));
    }

    function _base(S.State memory s) private pure returns (uint128) {
        return s.baseIsCurrency0 ? s.stock0 : s.stock1;
    }

    function _quote(S.State memory s) private pure returns (uint128) {
        return s.baseIsCurrency0 ? s.stock1 : s.stock0;
    }

    function _id(uint256 seed) private view returns (bytes32) {
        return seed & 1 == 0 ? poolA : poolB;
    }

    function _other(bytes32 id) private view returns (bytes32) {
        return id == poolA ? poolB : poolA;
    }

    function _hash(bytes32 id) private view returns (bytes32) {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = hook.getModel(id);
        return keccak256(abi.encode(hook.getState(id), bids, asks));
    }
}

contract CurvePoolWideInvariantTest is CurvePoolTestBase {
    CurvePoolWideHandler internal handler;

    function setUp() public override {
        super.setUp();
        // Pool A: recovery on, a caller discount. Pool B: protocol fee on both directions.
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(router), 100);
        _publishWith(idA, MAKER_A, 2e17);
        _publishWith(idB, MAKER_B, 0);
        controller.push(keyB, uint24(300 | (700 << 12)));
        handler = new CurvePoolWideHandler(
            hook,
            router,
            idA,
            idB,
            [MAKER_A, KEEPER_A, GUARDIAN_A, MAKER_B, KEEPER_B, GUARDIAN_B],
            2e17,
            0
        );
        base.mint(address(handler), 10_000e18);
        quoteToken.mint(address(handler), 26_000_000e6);
        for (uint256 i; i < 2; ++i) {
            address maker = i == 0 ? MAKER_A : MAKER_B;
            base.mint(maker, 1_000e18);
            quoteToken.mint(maker, 10_000_000e6);
        }
        bytes4[] memory selectors = new bytes4[](7);
        selectors[0] = handler.trade.selector;
        selectors[1] = handler.fast.selector;
        selectors[2] = handler.replace.selector;
        selectors[3] = handler.moveInventory.selector;
        selectors[4] = handler.stop.selector;
        selectors[5] = handler.reconfigure.selector;
        selectors[6] = handler.advance.selector;
        targetSelector(FuzzSelector(address(handler), selectors));
        targetContract(address(handler));
    }

    function testWideHandlerReachesEveryAction() public {
        for (uint256 i; i < 40; ++i) {
            uint256 seed = uint256(keccak256(abi.encode(i)));
            handler.trade(seed & ~uint256(6));
            handler.trade(seed | 6);
            if (i % 5 == 0) handler.moveInventory(seed);
            if (i % 7 == 0) {
                handler.stop(seed | 2);
                handler.replace(seed);
            }
            if (i % 9 == 0) {
                handler.reconfigure(seed);
                handler.replace(seed);
            }
            handler.fast(seed);
            handler.advance(uint16(seed));
        }
        assertGt(handler.fills(), 0);
        assertGt(handler.updates(), 0);
        assertGt(handler.custody(), 0);
        assertGt(handler.stops(), 0);
        invariantWideSettlementPositionIsolationAndStops();
    }

    function invariantWideSettlementPositionIsolationAndStops() public view {
        assertFalse(handler.badOtherPoolMutation(), "other pool mutated");
        assertFalse(handler.badRollback(), "failed call left state");
        assertFalse(handler.badSettlement(), "fill differs from quote");
        assertFalse(handler.badPositionAccounting(), "z + base stock drifted");
        assertFalse(handler.badRiskAccounting(), "risk debt or stock changed by control");
        assertFalse(handler.cancelResurrected(), "cancelled shape revived by fast update");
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

    function _publishWith(bytes32 id, address maker, uint64 rate) private {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = _workedSides();
        CurveTypes.Controls memory c = _controls(rate);
        S.Envelope memory e = _envelope(id);
        vm.prank(maker);
        hook.publishModel(id, bids, asks, c, 100e18, CurveTypes.PositionMode.Recenter, e);
    }
}
