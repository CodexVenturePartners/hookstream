// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {CurvePoolTestBase} from "./helpers/CurvePoolTestBase.sol";

contract CurvePoolSettlementTest is CurvePoolTestBase {
    function testIndependentFourModeGoldensAtTarget() public {
        for (uint256 mode; mode < 4; ++mode) {
            uint256 snap = vm.snapshotState();
            bool sell = mode % 2 == 0;
            bool exact = mode < 2;
            uint128 specified =
                sell == exact ? uint128(5e18) : sell ? uint128(12_987e6) : uint128(13_013e6);
            S.Quote memory q = _swap(idA, sell, exact, specified);
            assertEq(q.baseAmount, 5e18);
            assertEq(q.quoteAmount, sell ? 12_987e6 : 13_013e6);
            assertEq(q.takerIn, sell ? 5e18 : 13_013e6);
            assertEq(q.takerOut, sell ? 12_987e6 : 5e18);
            _assertClaims();
            assertTrue(vm.revertToStateAndDelete(snap));
        }
    }

    function testBuyFiveThenSellFiveReturns13000AndOriginalInventory() public {
        S.Quote memory buy = _swap(idA, false, false, 5e18);
        assertEq(buy.takerIn, 13_013e6);
        assertEq(hook.getState(idA).effectiveZ, 5e18);
        S.Quote memory sell = _swap(idA, true, true, 5e18);
        assertEq(sell.takerOut, 13_000e6);
        S.State memory state = hook.getState(idA);
        assertEq(state.effectiveZ, 0);
        assertEq(_baseStock(state), 100e18);
        assertEq(_quoteStock(state), 260_013e6);
        assertEq(state.baseVolumeUsed, 10e18);
        assertEq(state.quoteVolumeUsed, 26_013e6);
        _assertClaims();
    }

    function testSameCurveDifferentNativeKeyFeesDoNotAddUnchargedLpFee() public view {
        for (uint256 mode; mode < 4; ++mode) {
            bool sell = mode % 2 == 0;
            bool exact = mode < 2;
            uint256 amount = sell == exact ? 1e18 : 2600e6;
            S.Quote memory a =
                hook.quote(idA, address(router), sell == _sellDirection(idA), exact, amount);
            S.Quote memory b =
                hook.quote(idB, address(router), sell == _sellDirection(idB), exact, amount);
            assertEq(a.takerIn, b.takerIn);
            assertEq(a.takerOut, b.takerOut);
            assertEq(a.protocolFee, b.protocolFee);
        }
        assertEq(keyA.fee, 0);
        assertEq(keyB.fee, 3000);
    }

    function testAllFourModesSettleProtocolFeeAndCollectorExactly() public {
        controller.push(keyA, uint24(123 | (777 << 12)));
        for (uint256 mode; mode < 4; ++mode) {
            uint256 snap = vm.snapshotState();
            bool sell = mode % 2 == 0;
            bool exact = mode < 2;
            _assertFeeTrade(idA, sell, exact, sell == exact ? uint128(1e18) : uint128(2600e6));
            assertTrue(vm.revertToStateAndDelete(snap));
        }
    }

    function testReverseBaseOrientationAllFourModesAndFees() public {
        _setup(true);
        assertFalse(hook.getState(idA).baseIsCurrency0);
        controller.push(keyA, uint24(997 | (43 << 12)));
        for (uint256 mode; mode < 4; ++mode) {
            uint256 snap = vm.snapshotState();
            bool sell = mode % 2 == 0;
            bool exact = mode < 2;
            _assertFeeTrade(idA, sell, exact, sell == exact ? uint128(1e18) : uint128(2600e6));
            assertTrue(vm.revertToStateAndDelete(snap));
        }
    }

    function testFeeConfigurationForADoesNotChargeB() public {
        controller.push(keyA, uint24(1000 | (1000 << 12)));
        S.Quote memory a = hook.quote(idA, address(router), _sellDirection(idA), true, 1e18);
        S.Quote memory b = hook.quote(idB, address(router), _sellDirection(idB), true, 1e18);
        assertGt(a.protocolFee, 0);
        assertEq(b.protocolFee, 0);
        assertEq(a.makerOut, b.makerOut);
        assertLt(a.takerOut, b.takerOut);
        bytes32 beforeA = _poolHash(idA);
        _swap(idB, true, true, 1e18);
        assertEq(_poolHash(idA), beforeA);
    }

    function testSlippageRejectsWholeSwapAndLeavesBothPoolsUnchanged() public {
        bytes32 a = _poolHash(idA);
        bytes32 b = _poolHash(idB);
        S.Quote memory q = hook.quote(idA, address(router), _sellDirection(idA), true, 1e18);
        uint256 beforeBase = base.balanceOf(address(this));
        bool sellDirection = _sellDirection(idA);
        vm.expectRevert();
        router.swap(keyA, sellDirection, true, 1e18, uint128(q.takerOut + 1));
        assertEq(_poolHash(idA), a);
        assertEq(_poolHash(idB), b);
        assertEq(base.balanceOf(address(this)), beforeBase);
        _assertClaims();
    }

    function testBrokenFeeCollectorRefusesRatherThanWaivesFee() public {
        controller.push(keyA, uint24(1000 | (1000 << 12)));
        controller.setCollector(address(0));
        bytes32 a = _poolHash(idA);
        bool sellDirection = _sellDirection(idA);
        vm.expectRevert();
        router.swap(keyA, sellDirection, true, 1e18, 0);
        assertEq(_poolHash(idA), a);
        // Pool B has no configured protocol fee and remains available.
        _swap(idB, true, true, 1e18);
    }

    function testFastUnsafeReferenceRejectedAtomicallyBeforeItCanBrickInverse() public {
        S.State memory s = hook.getState(idA);
        CurveTypes.Controls memory c = s.controls;
        c.referenceX18 = s.risk.maxReferenceX18;
        S.Envelope memory e = _envelope(idA);
        bytes32 beforeA = _poolHash(idA);
        vm.expectRevert();
        vm.prank(KEEPER_A);
        hook.updateReference(idA, c, 0, CurveTypes.PositionMode.Keep, e);
        assertEq(_poolHash(idA), beforeA);
        S.Quote memory q = _swap(idA, false, true, 2600e6);
        assertGt(q.takerOut, 0);
    }

    function testSwapEventCarriesActualPoolAndNetSignedLegs() public {
        S.Quote memory q = hook.quote(idB, address(router), _sellDirection(idB), true, 1e18);
        vm.recordLogs();
        _swap(idB, true, true, 1e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(hook)
                    && logs[i].topics[0]
                        == keccak256("HookSwap(bytes32,address,int256,int256,uint24)")
            ) {
                assertEq(logs[i].topics[1], idB);
                assertEq(address(uint160(uint256(logs[i].topics[2]))), address(router));
                (int256 a0, int256 a1, uint24 fee) =
                    abi.decode(logs[i].data, (int256, int256, uint24));
                bool z = _sellDirection(idB);
                assertEq(a0, z ? int256(q.takerIn) : -int256(q.takerOut));
                assertEq(a1, z ? -int256(q.takerOut) : int256(q.takerIn));
                assertEq(fee, q.feePips);
                ++count;
            }
        }
        assertEq(count, 1);
    }

    function _assertFeeTrade(bytes32 id, bool sell, bool exactInput, uint128 amount) private {
        bool direction = sell == _sellDirection(id);
        S.Quote memory q = hook.quote(id, address(router), direction, exactInput, amount);
        address input = sell ? address(base) : address(quoteToken);
        address output = sell ? address(quoteToken) : address(base);
        uint256 userIn = IERC20(input).balanceOf(address(this));
        uint256 userOut = IERC20(output).balanceOf(address(this));
        uint256 claimsIn = manager.balanceOf(address(hook), uint256(uint160(input)));
        uint256 claimsOut = manager.balanceOf(address(hook), uint256(uint160(output)));
        uint256 collector = IERC20(q.feeCurrency).balanceOf(q.collector);
        S.State memory beforeState = hook.getState(id);
        _swap(id, sell, exactInput, amount);
        assertEq(userIn - IERC20(input).balanceOf(address(this)), q.takerIn);
        assertEq(IERC20(output).balanceOf(address(this)) - userOut, q.takerOut);
        assertEq(manager.balanceOf(address(hook), uint256(uint160(input))), claimsIn + q.makerIn);
        assertEq(manager.balanceOf(address(hook), uint256(uint160(output))), claimsOut - q.makerOut);
        assertEq(IERC20(q.feeCurrency).balanceOf(q.collector) - collector, q.protocolFee);
        if (exactInput) {
            assertEq(q.protocolFee, (q.makerOut * q.feePips + 999_999) / 1_000_000);
        } else {
            assertEq(
                q.protocolFee,
                (q.makerIn * q.feePips + (1_000_000 - q.feePips) - 1) / (1_000_000 - q.feePips)
            );
        }
        S.State memory afterState = hook.getState(id);
        assertEq(
            afterState.baseVolumeUsed - beforeState.baseVolumeUsed, sell ? q.takerIn : q.makerOut
        );
        assertEq(
            afterState.quoteVolumeUsed - beforeState.quoteVolumeUsed, sell ? q.makerOut : q.takerIn
        );
        _assertClaims();
    }
}
