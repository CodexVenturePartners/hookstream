// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {CurveTypes} from "../../src/libraries/CurveTypes.sol";
import {CurveSpikeHarness, CurveSpike8, CurveSpike16} from "./helpers/CurveSpikeHarness.sol";

/// @notice One state-changing measured call per test, against setUp state.
/// @dev vm.cool resets account/slot warmth. Report plain-call and isolated
///      transaction gas separately; neither is final PoolManager/token gas.
abstract contract CurveGasBase is Test {
    CurveSpikeHarness internal fresh;
    CurveSpikeHarness internal main;
    CurveSpikeHarness internal buyer;
    CurveSpikeHarness internal seller;

    function count() internal pure virtual returns (uint256);
    function deploy() internal virtual returns (CurveSpikeHarness);

    function setUp() public {
        vm.warp(100);
        fresh = deploy();
        main = deploy();
        buyer = deploy();
        seller = deploy();
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = pieces();
        CurveTypes.Controls memory c = controls();
        uint128 half = uint128(count() / 2 * 1e18);
        main.publishModel(bids, asks, c, 101e18, 1000, CurveTypes.PositionMode.Recenter);
        buyer.publishModel(bids, asks, c, 100e18 - half, 1000, CurveTypes.PositionMode.Recenter);
        seller.publishModel(bids, asks, c, 100e18 + half, 1000, CurveTypes.PositionMode.Recenter);
    }

    function testGasFullUpdateFresh() public {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = pieces();
        CurveTypes.Controls memory c = controls();
        vm.cool(address(fresh));
        uint256 before_ = gasleft();
        fresh.publishModel(bids, asks, c, 100e18, 1000, CurveTypes.PositionMode.Recenter);
        record("full_update_fresh", before_ - gasleft());
        assertEq(fresh.nonce(), 1);
    }

    function testGasFullUpdateReplace() public {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = pieces();
        CurveTypes.Controls memory c = controls();
        c.referenceX18 += 1;
        vm.warp(101);
        vm.cool(address(main));
        uint256 before_ = gasleft();
        main.publishModel(bids, asks, c, 100e18, 1000, CurveTypes.PositionMode.Recenter);
        record("full_update_replace", before_ - gasleft());
        assertEq(main.nonce(), 2);
    }

    function testGasFastUpdate() public {
        CurveTypes.Controls memory c = controls();
        c.referenceX18 += 1;
        c.tiltPpm = 1;
        c.extraSpreadBid = 100;
        c.extraSpreadAsk = 200;
        c.recoveryRate = 4e17;
        vm.warp(101);
        vm.cool(address(main));
        uint256 before_ = gasleft();
        main.updateReference(c, 100e18, 1000, CurveTypes.PositionMode.Recenter);
        record("fast_update", before_ - gasleft());
        assertEq(int256(main.effectiveZ()), 0);
        assertEq(main.nonce(), 2);
        assertEq(main.modelVersion(), 1);
    }

    function testGasFastUpdateKeep() public {
        CurveTypes.Controls memory c = controls();
        c.referenceX18 += 1;
        c.extraSpreadAsk = 200;
        c.recoveryRate = 4e17;
        vm.warp(101);
        vm.cool(address(main));
        uint256 before_ = gasleft();
        main.updateReference(c, 0, 1000, CurveTypes.PositionMode.Keep);
        record("fast_update_keep", before_ - gasleft());
        assertEq(int256(main.effectiveZ()), 5e17);
        assertEq(main.nonce(), 2);
        assertEq(main.modelVersion(), 1);
    }

    function testGasFullUpdateKeep() public {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = pieces();
        CurveTypes.Controls memory c = controls();
        c.referenceX18 += 1;
        vm.warp(101);
        vm.cool(address(main));
        uint256 before_ = gasleft();
        main.publishModel(bids, asks, c, 0, 1000, CurveTypes.PositionMode.Keep);
        record("full_update_keep", before_ - gasleft());
        assertEq(int256(main.effectiveZ()), 5e17);
        assertEq(main.nonce(), 2);
        assertEq(main.modelVersion(), 2);
    }

    function testGasBuyExactBase() public {
        measureSwap(true, true, false);
    }

    function testGasBuyExactQuote() public {
        measureSwap(true, false, false);
    }

    function testGasSellExactBase() public {
        measureSwap(false, true, false);
    }

    function testGasSellExactQuote() public {
        measureSwap(false, false, false);
    }

    function testGasBuyExactQuoteFallback() public {
        measureSwap(true, false, true);
    }

    function testGasSellExactQuoteFallback() public {
        measureSwap(false, false, true);
    }

    function measureSwap(bool buy, bool baseSpecified, bool forceSearch) internal {
        vm.warp(101); // Recovery is ON and has actually moved z by 0.5 WETH.
        CurveSpikeHarness hook = buy ? buyer : seller;
        uint256 amount = count() * 1e18 - 5e17; // traverses EVERY published piece.
        if (!baseSpecified) {
            (, amount,) = hook.quote(buy, true, amount, false);
            --amount; // force an interior inverse in the final traversed piece.
        }
        string memory name = string.concat(
            buy ? "buy_" : "sell_",
            baseSpecified ? "exact_base" : "exact_quote",
            forceSearch ? "_fallback" : ""
        );
        vm.cool(address(hook));
        uint256 before_ = gasleft();
        (uint256 baseAmount, uint256 quoteAmount,) =
            hook.swap(buy, baseSpecified, amount, forceSearch);
        record(string.concat("swap_", name), before_ - gasleft());
        assertGt(baseAmount, (count() - 1) * 1e18);
        assertGt(quoteAmount, 0);
        assertEq(hook.fillSequence(), 1);
        assertEq(hook.nonce(), 1);
        assertEq(hook.modelVersion(), 1);
    }

    function record(string memory name, uint256 used) internal {
        emit log_named_uint(string.concat("clean.", vm.toString(count()), ".", name), used);
    }

    function controls() internal pure returns (CurveTypes.Controls memory) {
        return CurveTypes.Controls(2600e18, 0, 0, 0, 5e17);
    }

    function pieces()
        internal
        pure
        returns (CurveTypes.Segment[] memory bid, CurveTypes.Segment[] memory ask)
    {
        uint256 n = count();
        bid = new CurveTypes.Segment[](n);
        ask = new CurveTypes.Segment[](n);
        int128 first = -int128(int256(n / 2 * 1e18));
        for (uint256 i; i < n; ++i) {
            int128 left = first + int128(int256(i * 1e18));
            uint128 middle = uint128(uint256(int256(1e18) + int256(left) * 2e14 / 1e18));
            bid[i] = CurveTypes.Segment(left, left + 1e18, middle - 5e14, middle - 3e14);
            ask[i] = CurveTypes.Segment(left, left + 1e18, middle + 5e14, middle + 7e14);
        }
    }
}

contract CurveGas8Test is CurveGasBase {
    function count() internal pure override returns (uint256) {
        return 8;
    }

    function deploy() internal override returns (CurveSpikeHarness) {
        return new CurveSpike8();
    }
}

contract CurveGas16Test is CurveGasBase {
    function count() internal pure override returns (uint256) {
        return 16;
    }

    function deploy() internal override returns (CurveSpikeHarness) {
        return new CurveSpike16();
    }
}
