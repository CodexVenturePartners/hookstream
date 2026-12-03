// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {CurvePoolTestBase} from "./helpers/CurvePoolTestBase.sol";

/// @notice Independent reviewer probes. Expected costs use direct worked algebra.
contract CurveIndependentReviewTest is CurvePoolTestBase {
    function testOldRecoveryRateCheckpointBeforeChangingRateAndPausing() public {
        _keep(5e17);
        _swap(idA, false, false, 5e18);
        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + 4);
        assertEq(hook.effectiveZ(idA), 3e18);
        _keep(25e16);
        assertEq(hook.effectiveZ(idA), 3e18);
        vm.warp(start + 8);
        assertEq(hook.effectiveZ(idA), 2e18);
        vm.prank(GUARDIAN_A);
        hook.pausePool(idA);
        vm.warp(start + 100);
        assertEq(hook.effectiveZ(idA), 2e18);
        vm.prank(MAKER_A);
        hook.resumePool(idA);
        _keep(25e16);
        assertEq(hook.effectiveZ(idA), 2e18);
        vm.warp(start + 104);
        assertEq(hook.effectiveZ(idA), 1e18);
        _assertClaims();
    }

    function testReferenceEventCommitsToCompletePublicationCalldata() public {
        S.Envelope memory e = _envelope(idA);
        CurveTypes.Controls memory c = _controls(0);
        bytes memory callData = abi.encodeCall(hook.updateReference,
            (idA, c, uint128(0), CurveTypes.PositionMode.Keep, e));
        vm.recordLogs();
        vm.prank(KEEPER_A);
        (bool ok,) = address(hook).call(callData);
        assertTrue(ok);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(hook) || logs[i].topics[0]
                != keccak256("ReferenceUpdated(bytes32,uint64,uint64,uint64,bytes32)")) continue;
            (, , , bytes32 hash) = abi.decode(logs[i].data, (uint64,uint64,uint64,bytes32));
            assertEq(logs[i].topics[1], idA);
            assertEq(hash, keccak256(callData));
            ++found;
        }
        assertEq(found, 1);
    }

    function testProtocolInputFeeCannotBypassRawBaseTradeCap() public {
        S.RiskConfig memory r = _risk();
        r.maxBaseTrade = 1e18;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        _publish(idA, MAKER_A, 100e18);
        // Selling 1 WETH costs the maker 2,598.44 USDC at z=0.
        // Exact output requires at least 1 WETH plus the input protocol fee.
        controller.push(keyA, uint24(1000 | (1000 << 12)));
        bytes32 a = _poolHash(idA);
        bytes32 b = _poolHash(idB);
        bool sellDirection = _sellDirection(idA);
        vm.expectRevert();
        router.swap(keyA, sellDirection, false, 2_598_440_000, type(uint128).max);
        assertEq(_poolHash(idA), a);
        assertEq(_poolHash(idB), b);
        _assertClaims();
    }

    function testFuzzExactOutputCostAndQuoteInputInverseMaximality(uint96 seed) public view {
        uint256 quantity = 1e15 + uint256(seed) % 1e18;
        bool buyDirection = !_sellDirection(idA);
        S.Quote memory exactOut = hook.quote(idA, address(router), buyDirection, false, quantity);
        // Ask at z=0 is 1.0005 of 2600; slope is 0.0002 per WETH.
        // Integral in raw USDC = q * (2601300000*1e18 + 260000*q) / 1e36.
        uint256 numerator = quantity * (2_601_300_000 * 1e18 + 260_000 * quantity);
        uint256 expected = (numerator + 1e36 - 1) / 1e36;
        assertEq(exactOut.takerIn, expected);
        S.Quote memory inverse = hook.quote(idA, address(router), buyDirection, true, expected);
        assertGe(inverse.takerOut, quantity);
        S.Quote memory next = hook.quote(idA, address(router), buyDirection, false, inverse.takerOut + 1);
        assertGt(next.takerIn, expected);
    }

    function testFuzzMaximalDiscountRoundtripCannotCreateValue(uint96 seed) public {
        uint128 quantity = uint128(1e15 + uint256(seed) % 5e18);
        uint32 discount = hook.maxCallerDiscount(idA);
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(router), discount);
        _publish(idA, MAKER_A, 100e18);
        uint256 oldBase = base.balanceOf(address(this));
        uint256 oldQuote = quoteToken.balanceOf(address(this));
        _swap(idA, false, false, quantity);
        _swap(idA, true, true, quantity);
        assertEq(base.balanceOf(address(this)), oldBase);
        assertLe(quoteToken.balanceOf(address(this)), oldQuote);
        assertEq(hook.effectiveZ(idA), 0);
        _assertClaims();
    }

    function _keep(uint64 rate) private {
        S.Envelope memory e = _envelope(idA);
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(rate), 0, CurveTypes.PositionMode.Keep, e);
    }
}
