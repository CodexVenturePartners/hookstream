// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {DemoSplitRouter} from "script/curve/DemoSplitRouter.sol";
import {DemoOpenKeeper} from "script/curve/DemoOpenKeeper.sol";
import {DemoTryItRouter} from "script/curve/DemoTryItRouter.sol";
import {CurvePoolTestBase} from "./helpers/CurvePoolTestBase.sol";

/// @dev The testnet try-it path: a keeper anyone may call that can only re-arm what the maker
/// published, and one call that re-arms, mints the test input, swaps and pays the visitor.
contract DemoTryItRouterTest is CurvePoolTestBase {
    DemoOpenKeeper internal keeper;
    DemoTryItRouter internal demo;
    address internal visitor = address(0x5151);

    event Rearmed(bytes32 indexed id, address indexed by, uint64 nonce, uint40 validUntil);

    function setUp() public override {
        super.setUp();
        keeper = new DemoOpenKeeper(hook);
        demo = new DemoTryItRouter(IPoolManager(address(manager)), keeper);
        vm.prank(MAKER_A);
        hook.setKeeper(idA, address(keeper));
        vm.prank(MAKER_B);
        hook.setKeeper(idB, address(keeper));
    }

    function _pricing(bytes32 id) internal view returns (bytes32) {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = hook.getModel(id);
        S.State memory s = hook.getState(id);
        return keccak256(abi.encode(s.controls, bids, asks, s.modelVersion, s.anchor.z, s.risk));
    }

    function _parts(uint128 a, uint128 b) internal view returns (DemoSplitRouter.Part[] memory p) {
        p = new DemoSplitRouter.Part[](2);
        p[0] = DemoSplitRouter.Part(keyA, a, 0);
        p[1] = DemoSplitRouter.Part(keyB, b, 0);
    }

    /// Reads what the call would be quoted, the way the page does with eth_call.
    function _preview(DemoSplitRouter.Part[] memory p, bool direction, bool exact)
        internal
        returns (uint256[] memory quoted)
    {
        uint256 snap = vm.snapshotState();
        quoted = demo.preview(p, direction, exact);
        vm.revertToState(snap);
    }

    /// Naming the keeper invalidates the quote. Anyone can then re-arm it, and the re-armed
    /// pool has the maker's controls, shape, position and limits exactly as they were.
    function testAnyoneRearmsALapsedQuoteAndNothingElseChanges() public {
        bool buy = !_sellDirection(idA);
        vm.expectRevert(HookstreamCurveHook.StaleModel.selector);
        hook.quote(idA, address(demo), buy, false, 1e18);
        bytes32 before = _pricing(idA);
        S.State memory s0 = hook.getState(idA);

        vm.expectEmit(true, true, false, true, address(keeper));
        emit Rearmed(idA, visitor, s0.nonce + 1, uint40(block.timestamp + s0.risk.maxModelAge));
        vm.prank(visitor);
        assertTrue(keeper.refresh(idA));

        S.State memory s1 = hook.getState(idA);
        assertEq(_pricing(idA), before, "controls, shape, position and limits are untouched");
        assertEq(s1.nonce, s0.nonce + 1);
        assertEq(s1.controlEpoch, s0.controlEpoch);
        assertEq(s1.anchor.validUntil, block.timestamp + s0.risk.maxModelAge);
        assertFalse(keeper.lapsed(idA));
        uint256 live = hook.quote(idA, address(demo), buy, false, 1e18).takerIn;

        // While the quote has life left, a second call sends nothing.
        vm.prank(visitor);
        assertFalse(keeper.refresh(idA));
        assertEq(hook.getState(idA).nonce, s1.nonce);

        // Long after it lapses, the re-armed price is the same price.
        vm.warp(block.timestamp + 1 days);
        assertTrue(keeper.lapsed(idA));
        vm.expectRevert(HookstreamCurveHook.StaleModel.selector);
        hook.quote(idA, address(demo), buy, false, 1e18);
        assertTrue(keeper.refresh(idA));
        assertEq(hook.quote(idA, address(demo), buy, false, 1e18).takerIn, live);
        assertEq(_pricing(idA), before);
    }

    /// The open keeper cannot bring back what the maker or guardian stopped.
    function testItCannotReviveAPausedCancelledOrReconfiguredPool() public {
        vm.prank(GUARDIAN_A);
        hook.pausePool(idA);
        vm.expectRevert(HookstreamCurveHook.Paused.selector);
        keeper.refresh(idA);

        vm.prank(MAKER_B);
        hook.cancelModel(idB);
        vm.expectRevert(HookstreamCurveHook.Paused.selector);
        keeper.refresh(idB);

        vm.startPrank(MAKER_A);
        hook.resumePool(idA);
        hook.configureRisk(idA, _risk());
        vm.stopPrank();
        vm.expectRevert(HookstreamCurveHook.NotReady.selector);
        keeper.refresh(idA);
    }

    /// It only works where the maker named it.
    function testItHasNoPowerOverAPoolThatDidNotNameIt() public {
        vm.prank(MAKER_A);
        hook.setKeeper(idA, KEEPER_A);
        vm.expectRevert(HookstreamCurveHook.Unauthorized.selector);
        keeper.refresh(idA);
    }

    /// A visitor with no tokens and no approvals buys, then sells, across both makers, one
    /// call each, long after the quotes lapsed. They receive exactly the hook's two quotes.
    function testAVisitorWithNothingBuysAndSellsInOneCallEach() public {
        vm.warp(block.timestamp + 1 hours);
        assertEq(base.balanceOf(visitor) + quoteToken.balanceOf(visitor), 0);
        for (uint256 i; i < 2; ++i) {
            bool sell = i == 1;
            bool direction = sell == _sellDirection(idA);
            // Buy names the base it wants (exact output); sell names the base it gives.
            DemoSplitRouter.Part[] memory p = _parts(3e18, 2e18);
            uint256[] memory quoted = _preview(p, direction, sell);
            p[0].limit = uint128(quoted[0]);
            p[1].limit = uint128(quoted[1]);
            uint64[2] memory fills =
                [hook.getState(idA).fillSequence, hook.getState(idB).fillSequence];
            uint256 b0 = base.balanceOf(visitor);
            uint256 q0 = quoteToken.balanceOf(visitor);

            vm.prank(visitor);
            (uint256 paid, uint256 received) = demo.tryIt(p, direction, sell);

            if (sell) {
                assertEq(paid, 5e18);
                assertEq(received, quoted[0] + quoted[1]);
                assertEq(quoteToken.balanceOf(visitor) - q0, received);
                assertEq(base.balanceOf(visitor), b0, "the base sold was minted, not taken");
            } else {
                assertEq(received, 5e18);
                assertEq(paid, quoted[0] + quoted[1]);
                assertEq(base.balanceOf(visitor) - b0, 5e18);
                assertEq(quoteToken.balanceOf(visitor), q0);
            }
            assertEq(hook.getState(idA).fillSequence, fills[0] + 1);
            assertEq(hook.getState(idB).fillSequence, fills[1] + 1);
            // Sell lands inside the life of the quote the buy re-armed: no second update.
            assertEq(hook.getState(idA).nonce, hook.getState(idB).nonce);
        }
        // A buy of 5 then a sell of 5: the makers' controls and shapes never changed.
        (CurveTypes.Segment[] memory bids,) = hook.getModel(idA);
        assertEq(bids.length, 1);
        S.State memory s = hook.getState(idA);
        assertEq(s.controls.referenceX18, 2600e18);
        // The position moved with the fills, so only the controls and the shape are compared.
        _assertClaims();
    }

    /// A part one unit past its quote reverts everything, the re-arm included.
    function testAPartMissingItsLimitRevertsTheWholeCall() public {
        vm.warp(block.timestamp + 1 hours);
        bool buy = !_sellDirection(idA);
        DemoSplitRouter.Part[] memory p = _parts(3e18, 2e18);
        uint256[] memory quoted = _preview(p, buy, false);
        p[0].limit = uint128(quoted[0]);
        p[1].limit = uint128(quoted[1] - 1);
        bytes32 a = _poolHash(idA);
        bytes32 b = _poolHash(idB);
        vm.prank(visitor);
        vm.expectRevert();
        demo.tryIt(p, buy, false);
        assertEq(_poolHash(idA), a);
        assertEq(_poolHash(idB), b);
        assertEq(base.balanceOf(visitor), 0);
    }

    function testAnEmptyOrderIsRefused() public {
        vm.expectRevert(DemoSplitRouter.NoParts.selector);
        demo.tryIt(new DemoSplitRouter.Part[](0), true, false);
    }
}
