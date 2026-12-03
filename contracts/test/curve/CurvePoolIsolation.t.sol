// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {MockERC20Decimals} from "test/mocks/MockERC20Decimals.sol";
import {CurvePoolTestBase} from "./helpers/CurvePoolTestBase.sol";
import {
    CurvePoolClaimsDonor,
    CurvePoolReentrantToken,
    CurvePoolOutsideLP
} from "./helpers/CurvePoolActors.sol";

contract CurvePoolIsolationTest is CurvePoolTestBase {
    using PoolIdLibrary for PoolKey;

    function testEmptyBasePoolCannotSpendOtherMakersBase() public {
        bytes32 b = _poolHash(idB);
        S.State memory a = hook.getState(idA);
        vm.prank(MAKER_A);
        hook.withdrawPool(idA, a.baseIsCurrency0 ? a.stock0 : 0, a.baseIsCurrency0 ? 0 : a.stock1);
        _publish(idA, MAKER_A, 0);
        assertEq(_baseStock(hook.getState(idA)), 0);
        assertEq(_baseStock(hook.getState(idB)), 100e18);
        assertGe(manager.balanceOf(address(hook), uint256(uint160(address(base)))), 100e18);
        bytes32 beforeA = _poolHash(idA);
        bool buyDirection = !_sellDirection(idA);
        vm.expectRevert();
        router.swap(keyA, buyDirection, false, 1e18, type(uint128).max);
        assertEq(_poolHash(idA), beforeA);
        assertEq(_poolHash(idB), b);
        _assertClaims();
    }

    function testEmptyQuotePoolCannotSpendOtherMakersQuote() public {
        bytes32 b = _poolHash(idB);
        S.State memory a = hook.getState(idA);
        vm.prank(MAKER_A);
        hook.withdrawPool(idA, a.baseIsCurrency0 ? 0 : a.stock0, a.baseIsCurrency0 ? a.stock1 : 0);
        _publish(idA, MAKER_A, _baseStock(hook.getState(idA)));
        assertEq(_quoteStock(hook.getState(idA)), 0);
        assertEq(_quoteStock(hook.getState(idB)), 260_000e6);
        bytes32 beforeA = _poolHash(idA);
        bool sellDirection = _sellDirection(idA);
        vm.expectRevert();
        router.swap(keyA, sellDirection, true, 1e18, 0);
        assertEq(_poolHash(idA), beforeA);
        assertEq(_poolHash(idB), b);
        _assertClaims();
    }

    function testFullMakerWithdrawalLeavesOtherPoolExactlyUnchanged() public {
        bytes32 b = _poolHash(idB);
        S.State memory a = hook.getState(idA);
        uint256 baseBefore = base.balanceOf(MAKER_A);
        uint256 quoteBefore = quoteToken.balanceOf(MAKER_A);
        vm.prank(MAKER_A);
        hook.withdrawPool(idA, a.stock0, a.stock1);
        assertEq(base.balanceOf(MAKER_A) - baseBefore, 100e18);
        assertEq(quoteToken.balanceOf(MAKER_A) - quoteBefore, 260_000e6);
        assertEq(hook.getState(idA).stock0, 0);
        assertEq(hook.getState(idA).stock1, 0);
        assertEq(_poolHash(idB), b);
        _assertClaims();
    }

    function testSwapChangesOnlyItsPoolAndAggregateMakerLegs() public {
        bytes32 b = _poolHash(idB);
        uint256 baseLiability = hook.aggregateLiability(address(base));
        uint256 quoteLiability = hook.aggregateLiability(address(quoteToken));
        S.Quote memory q = _swap(idA, false, false, 5e18);
        assertEq(q.makerIn, 13_013e6);
        assertEq(q.makerOut, 5e18);
        assertEq(_poolHash(idB), b);
        assertEq(hook.aggregateLiability(address(base)), baseLiability - 5e18);
        assertEq(hook.aggregateLiability(address(quoteToken)), quoteLiability + 13_013e6);
        _assertClaims();
    }

    function testDirectClaimSurplusCannotBeAdoptedOrWithdrawnByMaker() public {
        CurvePoolClaimsDonor donor = new CurvePoolClaimsDonor(manager);
        quoteToken.mint(address(donor), 1000e6);
        bytes32 a = _poolHash(idA);
        bytes32 b = _poolHash(idB);
        uint256 liability = hook.aggregateLiability(address(quoteToken));
        donor.donate(address(quoteToken), address(hook), 1000e6);
        assertEq(hook.aggregateLiability(address(quoteToken)), liability);
        assertEq(
            manager.balanceOf(address(hook), uint256(uint160(address(quoteToken)))),
            liability + 1000e6
        );
        assertEq(_poolHash(idA), a);
        assertEq(_poolHash(idB), b);
        S.State memory s = hook.getState(idA);
        vm.expectRevert();
        vm.prank(MAKER_A);
        hook.withdrawPool(
            idA, s.baseIsCurrency0 ? 0 : s.stock0 + 1, s.baseIsCurrency0 ? s.stock1 + 1 : 0
        );
        assertEq(_poolHash(idA), a);
        assertEq(_poolHash(idB), b);
    }

    function testNoGlobalClaimsOperatorOrAllowanceEscapeHatch() public {
        assertFalse(manager.isOperator(address(hook), MAKER_A));
        assertEq(manager.allowance(address(hook), MAKER_A, uint256(uint160(address(base)))), 0);
        assertEq(
            manager.allowance(address(hook), MAKER_A, uint256(uint160(address(quoteToken)))), 0
        );
        vm.prank(MAKER_A);
        (bool ok,) = address(hook)
            .call(abi.encodeWithSignature("setClaimsOperator(address,bool)", MAKER_A, true));
        assertFalse(ok);
        vm.expectRevert();
        vm.prank(MAKER_A);
        manager.transferFrom(address(hook), MAKER_A, uint256(uint160(address(base))), 1);
        _assertClaims();
    }

    function testSharedTokenAsBaseInOnePoolAndQuoteInOtherHasOneCurrencyLedger() public {
        PoolKey memory reverse = _key(address(base), address(quoteToken), 500, 25);
        vm.prank(MAKER_B);
        bytes32 id = hook.createPool(reverse, address(quoteToken) < address(base), uint160(1) << 96);
        vm.prank(MAKER_B);
        hook.configureRisk(id, _risk());
        base.mint(MAKER_B, 2e18);
        quoteToken.mint(MAKER_B, 5000e6);
        vm.startPrank(MAKER_B);
        base.approve(address(hook), type(uint256).max);
        quoteToken.approve(address(hook), type(uint256).max);
        hook.fundPool(
            id,
            address(base) < address(quoteToken) ? uint128(2e18) : uint128(5000e6),
            address(base) < address(quoteToken) ? uint128(5000e6) : uint128(2e18)
        );
        vm.stopPrank();
        S.State memory s = hook.getState(id);
        assertEq(_baseStock(s), 5000e6);
        assertEq(_quoteStock(s), 2e18);
        bytes32 a = _poolHash(idA);
        bytes32 b = _poolHash(idB);
        vm.prank(MAKER_B);
        hook.withdrawPool(id, s.stock0, s.stock1);
        assertEq(_poolHash(idA), a);
        assertEq(_poolHash(idB), b);
        _assertClaims();
    }

    function testAuthenticatedTokenMakerCannotReenterAnotherPoolManagementDuringFunding() public {
        CurvePoolReentrantToken token = new CurvePoolReentrantToken();
        PoolKey memory ka = _key(address(base), address(token), 100, 1);
        PoolKey memory kb = _key(address(base), address(token), 500, 10);
        bytes32 pa = _createAndFund(ka, MAKER_A, address(base), 1e18, 2600e6);
        bytes32 pb = _createAndFund(kb, address(token), address(base), 1e18, 2600e6);
        bytes32 beforeB = _poolHash(pb);
        token.arm(address(hook), abi.encodeCall(hook.pausePool, (pb)));
        token.mint(MAKER_A, 100e6);
        vm.startPrank(MAKER_A);
        token.approve(address(hook), type(uint256).max);
        hook.fundPool(
            pa,
            address(base) < address(token) ? 0 : uint128(100e6),
            address(base) < address(token) ? uint128(100e6) : 0
        );
        vm.stopPrank();
        assertTrue(token.attempted());
        assertFalse(token.succeeded());
        assertEq(_poolHash(pb), beforeB);
    }

    function testMakerKeeperAndGuardianOfACannotFundOrWithdrawB() public {
        address[3] memory actors = [MAKER_A, KEEPER_A, GUARDIAN_A];
        bytes32 b = _poolHash(idB);
        for (uint256 i; i < actors.length; ++i) {
            vm.expectRevert();
            vm.prank(actors[i]);
            hook.fundPool(idB, 1, 1);
            vm.expectRevert();
            vm.prank(actors[i]);
            hook.withdrawPool(idB, 1, 1);
        }
        assertEq(_poolHash(idB), b);
        _assertClaims();
    }

    function testNativeLiquidityDepositsRejectForBothPoolsWithoutMovingFunds() public {
        CurvePoolOutsideLP outsider = new CurvePoolOutsideLP(manager);
        bytes32 a = _poolHash(idA);
        bytes32 b = _poolHash(idB);
        uint256 baseBefore = base.balanceOf(address(manager));
        uint256 quoteBefore = quoteToken.balanceOf(address(manager));
        vm.expectRevert();
        outsider.add(keyA);
        vm.expectRevert();
        outsider.add(keyB);
        assertEq(_poolHash(idA), a);
        assertEq(_poolHash(idB), b);
        assertEq(base.balanceOf(address(manager)), baseBefore);
        assertEq(quoteToken.balanceOf(address(manager)), quoteBefore);
    }

    function testManagerCallbackWithoutAuthenticatedPendingActionRejects() public {
        bytes32 a = _poolHash(idA);
        bytes32 b = _poolHash(idB);
        bytes memory payload = abi.encode(idA, MAKER_A, uint128(1), uint128(0), false);
        vm.expectRevert();
        vm.prank(address(manager));
        hook.unlockCallback(payload);
        assertEq(_poolHash(idA), a);
        assertEq(_poolHash(idB), b);
    }
}
