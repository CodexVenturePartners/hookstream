// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {CurvePoolTestBase, ICurvePoolRouter} from "./helpers/CurvePoolTestBase.sol";
import {CurvePoolSwapRouter} from "./helpers/CurvePoolActors.sol";

contract CurvePoolDiscountTest is CurvePoolTestBase {
    function testCallerDiscountIsPoolLocalAndPublicPriceRemainsDefault() public {
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(router), 200);
        _publish(idA, MAKER_A, 100e18);
        assertEq(hook.discountPpm(idA, address(router)), 200);
        assertEq(hook.discountPpm(idB, address(router)), 0);
        assertEq(hook.discountPpm(idA, address(0x1234)), 0);
        bool sell = _sellDirection(idA);
        S.Quote memory aBid = hook.quote(idA, address(router), sell, true, 1e18);
        S.Quote memory bBid = hook.quote(idB, address(router), sell, true, 1e18);
        S.Quote memory aAsk = hook.quote(idA, address(router), !sell, false, 1e18);
        S.Quote memory bAsk = hook.quote(idB, address(router), !sell, false, 1e18);
        assertEq(aBid.takerOut, 2_598_959_688);
        assertEq(bBid.takerOut, 2_598_440_000);
        assertEq(aAsk.takerIn, 2_601_039_688);
        assertEq(bAsk.takerIn, 2_601_560_000);
        _swap(idA, true, true, 1e18);
        assertEq(hook.getState(idB).fillSequence, 0);
    }

    function testOnlyMakerCanWriteItsDiscountRowsAndGlobalCapBinds() public {
        uint32 cap = hook.maxCallerDiscount(idA);
        assertEq(cap, 250);
        vm.expectRevert();
        vm.prank(KEEPER_A);
        hook.setCallerDiscount(idA, address(router), 1);
        vm.expectRevert();
        vm.prank(GUARDIAN_A);
        hook.setCallerDiscount(idA, address(router), 1);
        vm.expectRevert();
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(router), cap + 1);
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(router), cap);
        assertEq(hook.discountPpm(idA, address(router)), cap);
        assertEq(hook.discountPpm(idB, address(router)), 0);
    }

    function testRiskFloorChangeInvalidatesOnlyThatPoolsOldDiscountRows() public {
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(router), 200);
        vm.prank(MAKER_B);
        hook.setCallerDiscount(idB, address(router), 200);
        _publish(idA, MAKER_A, 100e18);
        _publish(idB, MAKER_B, 100e18);
        bytes32 beforeB = _poolHash(idB);
        S.RiskConfig memory r = _risk();
        r.minSpreadPpm = 100;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        assertEq(hook.discountPpm(idA, address(router)), 0);
        assertEq(hook.discountPpm(idB, address(router)), 200);
        assertEq(_poolHash(idB), beforeB);
        assertEq(hook.maxCallerDiscount(idA), 50);
    }

    function testDifferentCallerRowsCannotExtractFixedTimestampRoundtrip() public {
        ICurvePoolRouter other = ICurvePoolRouter(address(new CurvePoolSwapRouter(manager)));
        base.approve(address(other), type(uint256).max);
        quoteToken.approve(address(other), type(uint256).max);
        uint32 cap = hook.maxCallerDiscount(idA);
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(router), cap);
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(other), cap);
        _publish(idA, MAKER_A, 100e18);
        bytes32 b = _poolHash(idB);
        uint256 originalBase = base.balanceOf(address(this));
        uint256 originalQuote = quoteToken.balanceOf(address(this));
        _swap(idA, false, false, 5e18);
        S.Quote memory sell = hook.quote(idA, address(other), _sellDirection(idA), true, 5e18);
        other.swap(keyA, _sellDirection(idA), true, 5e18, uint128(sell.takerOut));
        assertEq(base.balanceOf(address(this)), originalBase);
        assertLe(quoteToken.balanceOf(address(this)), originalQuote);
        assertEq(hook.getState(idA).effectiveZ, 0);
        assertEq(_poolHash(idB), b);
        _assertClaims();
    }

    function testRoleAndDiscountInvalidationMaterializeRecoveryBeforeExpiryReset() public {
        S.Envelope memory e = _envelope(idA);
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(5e17), 0, CurveTypes.PositionMode.Keep, e);
        _swap(idA, false, false, 5e18);
        vm.warp(block.timestamp + 4);
        assertEq(hook.getState(idA).effectiveZ, 3e18);
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(router), 1);
        assertEq(hook.getState(idA).effectiveZ, 3e18);
        e = _envelope(idA);
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(5e17), 0, CurveTypes.PositionMode.Keep, e);
        assertEq(hook.getState(idA).effectiveZ, 3e18);
    }
}
