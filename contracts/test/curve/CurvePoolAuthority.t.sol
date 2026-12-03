// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {CurvePoolTestBase} from "./helpers/CurvePoolTestBase.sol";

contract CurvePoolAuthorityTest is CurvePoolTestBase {
    function testMakerCannotConfigureOtherPoolOrReplaceItsRoles() public {
        bytes32 beforeB = _poolHash(idB);
        vm.expectRevert();
        vm.prank(MAKER_A);
        hook.configureRisk(idB, _risk());
        vm.expectRevert();
        vm.prank(MAKER_A);
        hook.setKeeper(idB, MAKER_A);
        vm.expectRevert();
        vm.prank(MAKER_A);
        hook.setGuardian(idB, MAKER_A);
        vm.expectRevert();
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idB, MAKER_A, 1);
        assertEq(_poolHash(idB), beforeB);
    }

    function testPoolARolesCannotPublishStopResumeOrCancelPoolB() public {
        address[3] memory actors = [MAKER_A, KEEPER_A, GUARDIAN_A];
        bytes32 beforeB = _poolHash(idB);
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = _workedSides();
        for (uint256 i; i < actors.length; ++i) {
            S.Envelope memory e = _envelope(idB);
            vm.expectRevert();
            vm.prank(actors[i]);
            hook.publishModel(
                idB, bids, asks, _controls(0), 100e18, CurveTypes.PositionMode.Recenter, e
            );
            vm.expectRevert();
            vm.prank(actors[i]);
            hook.updateReference(idB, _controls(0), 0, CurveTypes.PositionMode.Keep, e);
            vm.expectRevert();
            vm.prank(actors[i]);
            hook.pausePool(idB);
            vm.expectRevert();
            vm.prank(actors[i]);
            hook.cancelModel(idB);
            vm.expectRevert();
            vm.prank(actors[i]);
            hook.resumePool(idB);
        }
        assertEq(_poolHash(idB), beforeB);
    }

    function testPoolIdBoundEnvelopeCannotReplayIntoAnotherAuthorizedPool() public {
        // Same keeper is deliberately authorized in both pools: caller auth alone
        // is insufficient to distinguish a decision produced for A from B.
        vm.prank(MAKER_B);
        hook.setKeeper(idB, KEEPER_A);
        S.Envelope memory wrong = _envelope(idB);
        wrong.poolId = idA;
        bytes32 beforeB = _poolHash(idB);
        vm.expectRevert();
        vm.prank(KEEPER_A);
        hook.updateReference(idB, _controls(0), 0, CurveTypes.PositionMode.Keep, wrong);
        assertEq(_poolHash(idB), beforeB);
    }

    function testChangingPoolARolesDoesNotInvalidatePoolBEnvelope() public {
        S.Envelope memory e = _envelope(idB);
        vm.prank(MAKER_A);
        hook.setKeeper(idA, address(0xAA99));
        bytes32 a = _poolHash(idA);
        vm.prank(KEEPER_B);
        hook.updateReference(idB, _controls(0), 0, CurveTypes.PositionMode.Keep, e);
        assertEq(_poolHash(idA), a);
        assertEq(hook.getState(idB).nonce, e.nonce);
    }

    function testOldKeeperAndStaleEpochCannotPublishAfterRotation() public {
        S.Envelope memory old = _envelope(idA);
        vm.prank(MAKER_A);
        hook.setKeeper(idA, address(0xAA99));
        bytes32 state = _poolHash(idA);
        vm.expectRevert();
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(0), 0, CurveTypes.PositionMode.Keep, old);
        vm.expectRevert();
        vm.prank(address(0xAA99));
        hook.updateReference(idA, _controls(0), 0, CurveTypes.PositionMode.Keep, old);
        assertEq(_poolHash(idA), state);
    }

    function testGuardianCanStopOwnPoolButCannotResumeOrPriceIt() public {
        bytes32 b = _poolHash(idB);
        vm.prank(GUARDIAN_A);
        hook.pausePool(idA);
        assertTrue(hook.getState(idA).anchor.paused);
        S.Envelope memory e = _envelope(idA);
        vm.expectRevert();
        vm.prank(GUARDIAN_A);
        hook.resumePool(idA);
        vm.expectRevert();
        vm.prank(GUARDIAN_A);
        hook.updateReference(idA, _controls(0), 0, CurveTypes.PositionMode.Keep, e);
        assertEq(_poolHash(idB), b);
    }

    function testKeeperCannotResumePausedOrCancelledPoolByEitherPublication() public {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = _workedSides();
        for (uint256 stop; stop < 2; ++stop) {
            if (stop == 0) {
                vm.prank(GUARDIAN_A);
                hook.pausePool(idA);
            } else {
                _resumeAndPublish(idA, MAKER_A, 100e18);
                vm.prank(KEEPER_A);
                hook.cancelModel(idA);
            }
            S.Envelope memory e = _envelope(idA);
            vm.expectRevert();
            vm.prank(KEEPER_A);
            hook.updateReference(idA, _controls(0), 0, CurveTypes.PositionMode.Keep, e);
            vm.expectRevert();
            vm.prank(KEEPER_A);
            hook.publishModel(
                idA, bids, asks, _controls(0), 100e18, CurveTypes.PositionMode.Recenter, e
            );
            vm.expectRevert();
            vm.prank(KEEPER_A);
            hook.resumePool(idA);
        }
        vm.prank(MAKER_A);
        hook.resumePool(idA);
        _publish(idA, KEEPER_A, 100e18);
        assertFalse(hook.getState(idA).anchor.paused);
        assertFalse(hook.getState(idA).anchor.cancelled);
    }

    function testOrdinaryExpiryCanResumeThroughKeeperKeepWithoutInactiveRecovery() public {
        _setRate(5e17);
        _swap(idA, false, false, 5e18);
        // Shorten expiry to four seconds, preserving the just-filled position.
        S.Envelope memory e = _envelope(idA);
        e.validUntil = uint40(block.timestamp + 4);
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(5e17), 0, CurveTypes.PositionMode.Keep, e);
        vm.warp(block.timestamp + 20);
        assertEq(hook.getState(idA).effectiveZ, 3e18);
        bool buy = !_sellDirection(idA);
        vm.expectRevert();
        hook.quote(idA, address(router), buy, false, 1e18);
        e = _envelope(idA);
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(5e17), 0, CurveTypes.PositionMode.Keep, e);
        assertEq(hook.getState(idA).effectiveZ, 3e18);
        S.Quote memory q = hook.quote(idA, address(router), buy, false, 1e18);
        assertEq(q.takerIn, 2_603_120_000);
    }

    function testEverySecondKeeperKeepUpdatesPreserve15To11To5Recovery() public {
        _setRate(5e17);
        _swap(idA, false, false, 5e18);
        uint256 start = vm.getBlockTimestamp();
        bytes32 b = _poolHash(idB);
        for (uint256 i; i <= 10; ++i) {
            vm.warp(start + i);
            S.Envelope memory e = _envelope(idA);
            vm.prank(KEEPER_A);
            hook.updateReference(idA, _controls(5e17), 0, CurveTypes.PositionMode.Keep, e);
            assertEq(hook.getState(idA).effectiveZ, int256(i < 10 ? 5e18 - i * 5e17 : 0));
            if (i == 4) {
                S.Quote memory q =
                    hook.quote(idA, address(router), !_sellDirection(idA), false, 1e18);
                assertEq(q.takerIn, 2_603_120_000);
            }
            if (i == 10) {
                S.Quote memory q =
                    hook.quote(idA, address(router), !_sellDirection(idA), false, 1e18);
                assertEq(q.takerIn, 2_601_560_000);
            }
        }
        // B's effective time values can differ after warp; immutable controls,
        // stored stocks and anchor remain exactly unchanged.
        S.State memory sb = hook.getState(idB);
        assertEq(sb.nonce, 1);
        assertEq(sb.fillSequence, 0);
        assertEq(_baseStock(sb), 100e18);
        assertEq(_quoteStock(sb), 260_000e6);
        assertEq(_poolHash(idB), b);
    }

    function testStrictInventoryGuardRejectsRaceButWideGuardAllowsLiveFill() public {
        S.Envelope memory strict = _envelope(idA);
        strict.minBase = 100e18;
        strict.maxBase = 100e18;
        S.Envelope memory broad = _envelope(idA);
        broad.minBase = 90e18;
        broad.maxBase = 110e18;
        _swap(idA, false, false, 1e18);
        vm.expectRevert();
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(0), 0, CurveTypes.PositionMode.Keep, strict);
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(0), 0, CurveTypes.PositionMode.Keep, broad);
        assertEq(hook.getState(idA).effectiveZ, 1e18);
    }

    function testNoHookWideAdminOrGlobalStopEntryPoint() public {
        (bool ownerOk,) = address(hook).staticcall(abi.encodeWithSignature("owner()"));
        assertFalse(ownerOk);
        (bool globalPauseOk,) =
            address(hook).call(abi.encodeWithSignature("setSwapsPaused(bool)", true));
        assertFalse(globalPauseOk);
        assertFalse(hook.getState(idA).anchor.paused);
        assertFalse(hook.getState(idB).anchor.paused);
    }

    function testOwnKeeperAndGuardianHaveNoCustodyOrRoleConfigurationPower() public {
        address[2] memory actors = [KEEPER_A, GUARDIAN_A];
        bytes32 beforeA = _poolHash(idA);
        for (uint256 i; i < actors.length; ++i) {
            vm.expectRevert();
            vm.prank(actors[i]);
            hook.fundPool(idA, 1, 0);
            vm.expectRevert();
            vm.prank(actors[i]);
            hook.withdrawPool(idA, 1, 0);
            vm.expectRevert();
            vm.prank(actors[i]);
            hook.configureRisk(idA, _risk());
            vm.expectRevert();
            vm.prank(actors[i]);
            hook.setKeeper(idA, actors[i]);
            vm.expectRevert();
            vm.prank(actors[i]);
            hook.setGuardian(idA, actors[i]);
        }
        assertEq(_poolHash(idA), beforeA);
    }

    function _setRate(uint64 rate) private {
        S.Envelope memory e = _envelope(idA);
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(rate), 0, CurveTypes.PositionMode.Keep, e);
    }
}
