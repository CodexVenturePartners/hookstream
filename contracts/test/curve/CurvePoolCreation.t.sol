// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {MockERC20Decimals} from "test/mocks/MockERC20Decimals.sol";
import {CurvePoolTestBase} from "./helpers/CurvePoolTestBase.sol";

contract CurvePoolCreationTest is CurvePoolTestBase {
    using PoolIdLibrary for PoolKey;

    function testTwoMakersOwnSeparateSamePairPoolsOnOneHook() public view {
        assertEq(hook.getState(idA).maker, MAKER_A);
        assertEq(hook.getState(idB).maker, MAKER_B);
        assertNotEq(idA, idB);
        assertEq(Currency.unwrap(keyA.currency0), Currency.unwrap(keyB.currency0));
        assertEq(Currency.unwrap(keyA.currency1), Currency.unwrap(keyB.currency1));
        assertEq(address(keyA.hooks), address(keyB.hooks));
        assertEq(idA, PoolId.unwrap(keyA.toId()));
        assertEq(idB, PoolId.unwrap(keyB.toId()));
        assertEq(_baseStock(hook.getState(idA)), 100e18);
        assertEq(_baseStock(hook.getState(idB)), 100e18);
    }

    function testMakerMayCreateMultiplePoolsIncludingSamePair() public {
        PoolKey memory c = _key(address(base), address(quoteToken), 500, 10);
        vm.prank(MAKER_A);
        bytes32 id = hook.createPool(c, address(base) < address(quoteToken), uint160(1) << 96);
        S.State memory s = hook.getState(id);
        assertEq(s.maker, MAKER_A);
        assertEq(hook.getState(idA).maker, MAKER_A);
        assertTrue(s.anchor.paused);
        assertEq(s.stock0, 0);
        assertEq(s.stock1, 0);
        assertFalse(s.configured);
    }

    function testDuplicateKeyCannotStealMakerOrChangeInventory() public {
        bytes32 a = _poolHash(idA);
        bytes32 b = _poolHash(idB);
        vm.expectRevert();
        vm.prank(MAKER_B);
        hook.createPool(keyA, address(base) < address(quoteToken), uint160(1) << 96);
        assertEq(_poolHash(idA), a);
        assertEq(_poolHash(idB), b);
    }

    function testReversedPricingOrientationDoesNotInventAnotherPoolId() public {
        vm.expectRevert();
        vm.prank(MAKER_B);
        hook.createPool(keyA, address(base) > address(quoteToken), uint160(1) << 96);
        assertEq(hook.getState(idA).maker, MAKER_A);
    }

    function testExternalDirectInitializationCannotPreemptCreation() public {
        PoolKey memory c = _key(address(base), address(quoteToken), 100, 1);
        vm.expectRevert();
        vm.prank(MAKER_B);
        manager.initialize(c, uint160(1) << 96);
        vm.prank(MAKER_A);
        bytes32 id = hook.createPool(c, true, uint160(1) << 96);
        assertEq(hook.getState(id).maker, MAKER_A);
    }

    function testInitializationRevertRollsBackRegistrationAndCanRetry() public {
        PoolKey memory c = _key(address(base), address(quoteToken), 1000, 30);
        vm.expectRevert();
        vm.prank(MAKER_B);
        hook.createPool(c, true, 0);
        vm.prank(MAKER_A);
        bytes32 id = hook.createPool(c, true, uint160(1) << 96);
        assertEq(hook.getState(id).maker, MAKER_A);
        assertEq(id, PoolId.unwrap(c.toId()));
    }

    function testUnsortedIdenticalAndWrongHookKeysReject() public {
        PoolKey memory c = _key(address(base), address(quoteToken), 300, 3);
        c.currency0 = keyA.currency1;
        c.currency1 = keyA.currency0;
        vm.expectRevert();
        hook.createPool(c, true, uint160(1) << 96);
        c.currency0 = keyA.currency0;
        c.currency1 = keyA.currency0;
        vm.expectRevert();
        hook.createPool(c, true, uint160(1) << 96);
        c = _key(address(base), address(quoteToken), 300, 3);
        c.hooks = IHooks(address(0));
        vm.expectRevert();
        hook.createPool(c, true, uint160(1) << 96);
    }

    function testCoreInvalidStaticFeeAndTickSpacingReject() public {
        PoolKey memory c = _key(address(base), address(quoteToken), 1_000_001, 1);
        vm.expectRevert();
        hook.createPool(c, true, uint160(1) << 96);
        c.fee = 300;
        c.tickSpacing = 0;
        vm.expectRevert();
        hook.createPool(c, true, uint160(1) << 96);
        c.tickSpacing = 32_768;
        vm.expectRevert();
        hook.createPool(c, true, uint160(1) << 96);
        c.tickSpacing = 1;
        c.fee = 0x800000;
        vm.expectRevert();
        hook.createPool(c, true, uint160(1) << 96);
    }

    function testGenericTokenAddressesAndDecimalsArePoolMetadata() public {
        MockERC20Decimals a = new MockERC20Decimals("Unrelated nine", "NINE", 9);
        MockERC20Decimals b = new MockERC20Decimals("Unrelated twelve", "TWELVE", 12);
        PoolKey memory c = _key(address(a), address(b), 700, 17);
        vm.prank(MAKER_B);
        bytes32 id = hook.createPool(c, address(a) < address(b), uint160(1) << 96);
        S.State memory s = hook.getState(id);
        assertEq(s.decimals0, address(a) < address(b) ? 9 : 12);
        assertEq(s.decimals1, address(a) < address(b) ? 12 : 9);
        assertEq(s.maker, MAKER_B);
        assertTrue(s.anchor.paused);
    }

    function testTokenOutsideNumericDecimalsRejectsWithoutAddressWhitelist() public {
        MockERC20Decimals unsupported = new MockERC20Decimals("Nineteen", "BAD", 19);
        PoolKey memory c = _key(address(unsupported), address(quoteToken), 100, 1);
        vm.expectRevert();
        hook.createPool(c, address(unsupported) < address(quoteToken), uint160(1) << 96);
    }

    function testMaximumValidStaticFeeAndSpacingStillUseCustomQuotedPrice() public {
        PoolKey memory c = _key(address(base), address(quoteToken), 1_000_000, 32_767);
        bytes32 id = _createAndFund(c, MAKER_A, address(base), 100e18, 260_000e6);
        _resumeAndPublish(id, MAKER_A, 100e18);
        assertEq(_swap(id, false, false, 5e18).takerIn, 13_013e6);
        assertEq(_baseStock(hook.getState(id)), 95e18);
    }
}
