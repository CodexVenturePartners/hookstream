// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {SwapParams} from "v4-core/types/PoolOperation.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "v4-core/types/BalanceDelta.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {V4Quoter} from "v4-periphery/src/lens/V4Quoter.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {HookstreamCurveLens} from "src/HookstreamCurveLens.sol";
import {HookstreamCurveMathEngine} from "src/HookstreamCurveMathEngine.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {MockERC20Decimals} from "test/mocks/MockERC20Decimals.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {CurvePoolTestBase, ICurvePoolQuoter} from "./helpers/CurvePoolTestBase.sol";
import {CurvePoolSwapRouter} from "./helpers/CurvePoolActors.sol";

/// @dev Valid v4 pattern: sync and pay input before swap, settle after it.
contract CurvePoolSyncFirstRouter is IUnlockCallback {
    IPoolManager private immutable _manager;

    constructor(IPoolManager manager_) {
        _manager = manager_;
    }

    function swapExactOut(PoolKey calldata key, bool zeroForOne, uint128 exactOut, uint128 maxIn)
        external
    {
        _manager.unlock(abi.encode(msg.sender, key, zeroForOne, exactOut, maxIn));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(_manager));
        (address payer, PoolKey memory key, bool zeroForOne, uint128 exactOut, uint128 maxIn) =
            abi.decode(data, (address, PoolKey, bool, uint128, uint128));
        Currency input = zeroForOne ? key.currency0 : key.currency1;
        Currency output = zeroForOne ? key.currency1 : key.currency0;
        _manager.sync(input);
        require(IERC20(Currency.unwrap(input)).transferFrom(payer, address(_manager), maxIn));
        _manager.swap(
            key,
            SwapParams(
                zeroForOne,
                int256(uint256(exactOut)),
                zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            ),
            ""
        );
        _manager.settle();
        _manager.take(output, payer, exactOut);
        return "";
    }
}

/// @dev Passes arbitrary swap parameters and hook data through the real PoolManager.
contract CurvePoolRawRouter is IUnlockCallback {
    using BalanceDeltaLibrary for BalanceDelta;
    IPoolManager private immutable _manager;

    constructor(IPoolManager manager_) {
        _manager = manager_;
    }

    function swap(PoolKey calldata key, SwapParams calldata params, bytes calldata data)
        external
    {
        _manager.unlock(abi.encode(msg.sender, key, params, data));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        require(msg.sender == address(_manager));
        (address payer, PoolKey memory key, SwapParams memory params, bytes memory d) =
            abi.decode(raw, (address, PoolKey, SwapParams, bytes));
        BalanceDelta delta = _manager.swap(key, params, d);
        _resolve(key.currency0, payer, delta.amount0());
        _resolve(key.currency1, payer, delta.amount1());
        return "";
    }

    function _resolve(Currency currency, address payer, int128 amount) private {
        if (amount < 0) {
            _manager.sync(currency);
            require(
                IERC20(Currency.unwrap(currency))
                    .transferFrom(payer, address(_manager), uint256(uint128(-amount)))
            );
            _manager.settle();
        } else if (amount > 0) {
            _manager.take(currency, payer, uint256(uint128(amount)));
        }
    }
}

contract CurvePoolRC3Test is CurvePoolTestBase {
    using stdStorage for StdStorage;
    uint24 private constant FEE_5BP = uint24(500 | (500 << 12));

    // ---------------------------------------------------------------- SC-02

    function testCancelRequiresFullPublicationForEveryCancellingRole() public {
        address[3] memory roles = [MAKER_A, KEEPER_A, GUARDIAN_A];
        for (uint256 i; i < roles.length; ++i) {
            uint64 version = hook.getState(idA).modelVersion;
            vm.prank(roles[i]);
            hook.cancelModel(idA);
            assertTrue(hook.getState(idA).requiresFullPublication);
            vm.prank(MAKER_A);
            hook.resumePool(idA);
            assertTrue(hook.getState(idA).requiresFullPublication);

            S.Envelope memory e = _envelope(idA);
            vm.expectRevert(HookstreamCurveHook.NotReady.selector);
            vm.prank(KEEPER_A);
            hook.updateReference(idA, _controls(0), 0, CurveTypes.PositionMode.Keep, e);
            bool sell = _sellDirection(idA);
            vm.expectRevert(HookstreamCurveHook.StaleModel.selector);
            hook.quote(idA, address(router), sell, true, 1e18);

            _publish(idA, KEEPER_A, 100e18);
            S.State memory s = hook.getState(idA);
            assertFalse(s.requiresFullPublication);
            assertEq(s.modelVersion, version + 1);
            assertGt(hook.quote(idA, address(router), _sellDirection(idA), true, 1e18).takerOut, 0);
        }
    }

    function testPauseThenResumeKeepsShapeForFastUpdate() public {
        uint64 version = hook.getState(idA).modelVersion;
        vm.prank(GUARDIAN_A);
        hook.pausePool(idA);
        vm.prank(MAKER_A);
        hook.resumePool(idA);
        assertFalse(hook.getState(idA).requiresFullPublication);
        S.Envelope memory e = _envelope(idA);
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(0), 0, CurveTypes.PositionMode.Keep, e);
        assertEq(hook.getState(idA).modelVersion, version);
        assertGt(hook.quote(idA, address(router), _sellDirection(idA), true, 1e18).takerOut, 0);
    }

    // ------------------------------------------- SC-01 disclosed behaviour

    /// Same pattern as Uniswap's aggregator-hook template: the exact-output protocol fee is
    /// taken from PoolManager inside beforeSwap, before the router pays input.
    function testDisclosedExactOutFeeNeedsManagerFloatOfInputToken() public {
        (PoolKey memory key, bytes32 id, bool buyZeroForOne, MockERC20Decimals quoteNew) =
            _oneSidedAskPool();
        quoteNew.mint(address(this), 1_000_000e6);
        quoteNew.approve(address(router), type(uint256).max);

        // Fee on, no input-token float in PoolManager: the view quote succeeds, settlement fails.
        controller.push(key, FEE_5BP);
        S.Quote memory q = hook.quote(id, address(router), buyZeroForOne, false, 1e18);
        assertGt(q.protocolFee, 0);
        assertEq(quoteNew.balanceOf(address(manager)), 0);
        vm.expectRevert();
        router.swap(key, buyZeroForOne, false, 1e18, uint128(q.takerIn));

        // Fee off: the same exact-output buy settles with no float.
        controller.push(key, 0);
        q = hook.quote(id, address(router), buyZeroForOne, false, 1e18);
        assertEq(q.protocolFee, 0);
        router.swap(key, buyZeroForOne, false, 1e18, uint128(q.takerIn));
        controller.push(key, FEE_5BP);

        // Exact-input charges on the backed output leg and still settles.
        q = hook.quote(id, address(router), buyZeroForOne, true, 2_000e6);
        router.swap(key, buyZeroForOne, true, 2_000e6, uint128(q.takerOut));

        // Once PoolManager holds that much input float, exact-output settles.
        q = hook.quote(id, address(router), buyZeroForOne, false, 1e17);
        assertGe(quoteNew.balanceOf(address(manager)), q.protocolFee);
        router.swap(key, buyZeroForOne, false, 1e17, uint128(q.takerIn));
    }

    function testDisclosedSyncFirstRouterFailsOnlyWhenFeeIsCharged() public {
        CurvePoolSyncFirstRouter syncRouter =
            new CurvePoolSyncFirstRouter(IPoolManager(address(manager)));
        quoteToken.approve(address(syncRouter), type(uint256).max);
        bool buy = !_sellDirection(idA);

        S.Quote memory q = hook.quote(idA, address(syncRouter), buy, false, 1e18);
        assertEq(q.protocolFee, 0);
        syncRouter.swapExactOut(keyA, buy, 1e18, uint128(q.takerIn));

        controller.push(keyA, FEE_5BP);
        q = hook.quote(idA, address(syncRouter), buy, false, 1e18);
        assertGt(q.protocolFee, 0);
        vm.expectRevert(IPoolManager.CurrencyNotSettled.selector);
        syncRouter.swapExactOut(keyA, buy, 1e18, uint128(q.takerIn));
    }

    // ------------------------------------------- SC-03 disclosed behaviour

    function testDisclosedQuoterDiscountOverstatesUndiscountedRouter() public {
        ICurvePoolQuoter quoter =
            ICurvePoolQuoter(address(new V4Quoter(IPoolManager(address(manager)))));
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(quoter), 200);
        _publish(idA, MAKER_A, 100e18);
        bool sell = _sellDirection(idA);
        (uint256 quoted,) = quoter.quoteExactInputSingle(
            ICurvePoolQuoter.QuoteExactSingleParams(keyA, sell, 1e18, "")
        );
        assertGt(quoted, hook.quote(idA, address(router), sell, true, 1e18).takerOut);
        vm.expectRevert("slippage");
        router.swap(keyA, sell, true, 1e18, uint128(quoted));
    }

    // ------------------------------------------------------ SC-04 / TG-01

    function testLensReadMatchesHookAndReportsFeeContext() public {
        HookstreamCurveLens lens = new HookstreamCurveLens();
        assertEq(lens.VERSION(), "shared-curve-v2");
        HookstreamCurveLens.Snapshot memory s = lens.read(hook, idA, address(router));
        assertEq(s.chainId, block.chainid);
        assertEq(s.timestamp, block.timestamp);
        assertEq(s.hook, address(hook));
        assertEq(s.poolId, idA);
        assertEq(s.state.maker, MAKER_A);
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = hook.getModel(idA);
        assertEq(keccak256(abi.encode(s.bids, s.asks)), keccak256(abi.encode(bids, asks)));
        assertEq(s.aggregateLiability0, hook.aggregateLiability(Currency.unwrap(keyA.currency0)));
        assertGe(s.actualHookClaims0, s.aggregateLiability0);
        assertGe(s.actualHookClaims1, s.aggregateLiability1);
        assertTrue(s.feeContextValid);
        assertEq(s.feePipsZeroForOne, 0);
        assertEq(s.feePipsOneForZero, 0);
        assertEq(s.feeCollector, address(0));

        controller.push(keyA, uint24(300 | (700 << 12)));
        s = lens.read(hook, idA, address(router));
        assertTrue(s.feeContextValid);
        assertEq(s.feePipsZeroForOne, 300);
        assertEq(s.feePipsOneForZero, 700);
        assertEq(s.feeCollector, controller.TOKEN_JAR());

        controller.setCollector(address(0));
        s = lens.read(hook, idA, address(router));
        assertFalse(s.feeContextValid);
        assertEq(s.state.maker, MAKER_A);

        controller.setCollector(address(new HookstreamCurveLens()));
        bool sell = _sellDirection(idA);
        S.Quote memory hq = hook.quote(idA, address(router), sell, true, 1e18);
        S.Quote memory lq = lens.quote(hook, idA, address(router), sell, true, 1e18);
        assertEq(keccak256(abi.encode(hq)), keccak256(abi.encode(lq)));
    }

    // ---------------------------------------------------------------- TG-03

    function testBeforeSwapInputGuards() public {
        bool sell = _sellDirection(idA);
        uint160 edge = sell ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        SwapParams memory p = SwapParams(sell, -1e18, edge);

        vm.prank(address(manager));
        vm.expectRevert(HookstreamCurveHook.HookDataNotEmpty.selector);
        hook.beforeSwap(address(router), keyA, p, hex"01");

        p.sqrtPriceLimitX96 = TickMath.getSqrtPriceAtTick(0);
        vm.prank(address(manager));
        vm.expectRevert(HookstreamCurveHook.UnsupportedPriceLimit.selector);
        hook.beforeSwap(address(router), keyA, p, "");

        p.sqrtPriceLimitX96 = 0;
        p.amountSpecified = type(int256).min;
        vm.prank(address(manager));
        vm.expectRevert(HookstreamCurveHook.InvalidAmount.selector);
        hook.beforeSwap(address(router), keyA, p, "");

        p.amountSpecified = -1e18;
        vm.expectRevert(HookstreamCurveHook.Unauthorized.selector);
        hook.beforeSwap(address(router), keyA, p, "");

        // Both accepted price-limit encodings settle through the real manager.
        CurvePoolRawRouter raw = new CurvePoolRawRouter(IPoolManager(address(manager)));
        base.approve(address(raw), type(uint256).max);
        raw.swap(keyA, p, "");
        p.sqrtPriceLimitX96 = edge;
        raw.swap(keyA, p, "");
        vm.expectRevert();
        raw.swap(keyA, p, hex"01");
    }

    function testCallbacksRejectOutsideCallers() public {
        vm.expectRevert(HookstreamCurveHook.Unauthorized.selector);
        hook.unlockCallback(abi.encode(idA, MAKER_A, uint128(1), uint128(0), true));
        vm.prank(address(manager));
        vm.expectRevert(HookstreamCurveHook.InvalidUnlock.selector);
        hook.unlockCallback(abi.encode(idA, MAKER_A, uint128(1), uint128(0), true));
        vm.prank(address(manager));
        vm.expectRevert(HookstreamCurveHook.Unauthorized.selector);
        hook.beforeInitialize(address(this), keyA, TickMath.getSqrtPriceAtTick(0));
    }

    function testClaimsDeficitStopsQuoteSwapAndCustody() public {
        address token = address(base);
        uint256 liability = hook.aggregateLiability(token);
        stdstore.target(address(hook)).sig("aggregateLiability(address)").with_key(token)
            .checked_write(liability + 1);
        bool sell = _sellDirection(idA);
        vm.expectRevert(HookstreamCurveHook.ClaimsDeficit.selector);
        hook.quote(idA, address(router), sell, true, 1e18);
        vm.expectRevert();
        router.swap(keyA, sell, true, 1e18, 0);
        vm.prank(MAKER_A);
        vm.expectRevert(HookstreamCurveHook.ClaimsDeficit.selector);
        hook.withdrawPool(idA, 1, 0);
    }

    // ---------------------------------------------------------------- TG-04

    function testValidateRiskRejectsEveryOutOfRangeField() public {
        for (uint256 i; i < 24; ++i) {
            S.RiskConfig memory r = _risk();
            if (i == 0) r.maxBaseTrade = 0;
            else if (i == 1) r.maxQuoteTrade = 0;
            else if (i == 2) r.maxBaseDepth = 0;
            else if (i == 3) r.maxQuoteDepth = 0;
            else if (i == 4) r.maxBaseVolume = 0;
            else if (i == 5) r.maxQuoteVolume = 0;
            else if (i == 6) r.maxBaseTrade = uint128(CurveTypes.MAX_AMOUNT + 1);
            else if (i == 7) r.maxQuoteTrade = uint128(CurveTypes.MAX_AMOUNT + 1);
            else if (i == 8) r.maxBaseDepth = uint128(CurveTypes.MAX_AMOUNT + 1);
            else if (i == 9) r.maxQuoteDepth = uint128(CurveTypes.MAX_AMOUNT + 1);
            else if (i == 10) r.maxBaseVolume = uint128(CurveTypes.MAX_AMOUNT + 1);
            else if (i == 11) r.maxQuoteVolume = uint128(CurveTypes.MAX_AMOUNT + 1);
            else if (i == 12) r.volumeWindow = 0;
            else if (i == 13) r.volumeWindow = 1 days + 1;
            else if (i == 14) r.maxModelAge = 0;
            else if (i == 15) r.maxModelAge = 301;
            else if (i == 16) r.minSpreadPpm = 1_000_000;
            else if (i == 17) r.maxExtraSpreadBid = 1_000_000;
            else if (i == 18) r.maxExtraSpreadAsk = 1 << 20;
            else if (i == 19) r.maxAbsTiltPpm = uint32(uint24(type(int24).max)) + 1;
            else if (i == 20) r.minReferenceX18 = 0;
            else if (i == 21) r.maxReferenceX18 = r.minReferenceX18 - 1;
            else if (i == 22) r.maxTargetBaseRaw = uint128(CurveTypes.MAX_AMOUNT + 1);
            else r.minReferenceX18 = r.maxReferenceX18 + 1;
            vm.prank(MAKER_A);
            vm.expectRevert(HookstreamCurveMathEngine.InvalidRisk.selector);
            hook.configureRisk(idA, r);
        }
        S.RiskConfig memory edge = _risk();
        edge.volumeWindow = 1 days;
        edge.maxModelAge = 300;
        edge.minSpreadPpm = 999_999;
        edge.maxExtraSpreadBid = 999_999;
        edge.maxExtraSpreadAsk = (1 << 20) - 1;
        edge.maxAbsTiltPpm = uint32(uint24(type(int24).max));
        edge.maxReferenceX18 = edge.minReferenceX18;
        edge.maxTargetBaseRaw = uint128(CurveTypes.MAX_AMOUNT);
        vm.prank(MAKER_A);
        hook.configureRisk(idA, edge);
    }

    /// Bid-side quote depth is checked at the maximum discount once any discount exists.
    function testDiscountRowsInflateBidDepthCheck() public {
        // Bid-only model: span 20 base at factor 1.0015 and 2600 => exactly 52,078 quote.
        uint128 undiscounted = 52_078e6;
        uint128 discounted = 52_091_019_500; // x (1 + 250 ppm), the maximum at 500 ppm spread
        S.RiskConfig memory r = _risk();
        r.maxQuoteDepth = undiscounted + 8;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        _publishBidsOnly(idA);
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(router), 1);
        S.Envelope memory e = _envelope(idA);
        vm.prank(KEEPER_A);
        vm.expectRevert(HookstreamCurveMathEngine.NumericEnvelope.selector);
        hook.updateReference(idA, _controls(0), 0, CurveTypes.PositionMode.Keep, e);

        r.maxQuoteDepth = discounted + 7;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(router), 1);
        e = _envelope(idA);
        (CurveTypes.Segment[] memory bids,) = _workedSides();
        CurveTypes.Segment[] memory none = new CurveTypes.Segment[](0);
        vm.prank(KEEPER_A);
        vm.expectRevert(HookstreamCurveMathEngine.NumericEnvelope.selector);
        hook.publishModel(idA, bids, none, _controls(0), 100e18, CurveTypes.PositionMode.Recenter, e);

        r.maxQuoteDepth = discounted + 8;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);
        vm.prank(MAKER_A);
        hook.setCallerDiscount(idA, address(router), 1);
        _publishBidsOnly(idA);
    }

    // ---------------------------------------------------------------- TG-05

    function testFundingAndWithdrawalMoveZAndKeepPreservesIt() public {
        bool base0 = hook.getState(idA).baseIsCurrency0;
        assertEq(hook.getState(idA).anchor.z, 0);
        base.mint(MAKER_A, 5e18);
        vm.prank(MAKER_A);
        hook.fundPool(idA, base0 ? uint128(5e18) : 0, base0 ? 0 : uint128(5e18));
        assertEq(hook.getState(idA).anchor.z, -5e18);
        vm.prank(MAKER_A);
        hook.withdrawPool(idA, base0 ? uint128(2e18) : 0, base0 ? 0 : uint128(2e18));
        assertEq(hook.getState(idA).anchor.z, -3e18);

        S.Envelope memory e = _envelope(idA);
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(0), 0, CurveTypes.PositionMode.Keep, e);
        assertEq(hook.getState(idA).anchor.z, -3e18);
        bool sell = _sellDirection(idA);
        S.Quote memory kept = hook.quote(idA, address(router), sell, true, 1e18);
        assertEq(kept.positionBefore, -3e18);

        // Recenter to the same coordinate from the other direction gives the same price.
        e = _envelope(idA);
        vm.prank(KEEPER_A);
        hook.updateReference(idA, _controls(0), 100e18, CurveTypes.PositionMode.Recenter, e);
        assertEq(hook.getState(idA).anchor.z, -3e18);
        S.Quote memory recentered = hook.quote(idA, address(router), sell, true, 1e18);
        assertEq(recentered.takerOut, kept.takerOut);
        _assertClaims();
    }

    function testReferenceBoundsEnforcedOnBothRawAndTiltedNormalizedReference() public {
        S.RiskConfig memory r = _risk();
        r.minReferenceX18 = 2340e18;
        r.maxReferenceX18 = 2860e18;
        r.maxAbsTiltPpm = 100_000;
        vm.prank(MAKER_A);
        hook.configureRisk(idA, r);

        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = _workedSides();
        CurveTypes.Controls memory c;

        // 1. Raw reference at floor with negative tilt pushes normalizedReference below floor -> InvalidRisk
        c.referenceX18 = 2340e18;
        c.tiltPpm = -1;
        S.Envelope memory e = _envelope(idA);
        vm.prank(KEEPER_A);
        vm.expectRevert(HookstreamCurveMathEngine.InvalidRisk.selector);
        hook.publishModel(idA, bids, asks, c, 100e18, CurveTypes.PositionMode.Recenter, e);

        // 2. Raw reference at ceiling with positive tilt pushes normalizedReference above ceiling -> InvalidRisk
        c.referenceX18 = 2860e18;
        c.tiltPpm = 1;
        vm.prank(KEEPER_A);
        vm.expectRevert(HookstreamCurveMathEngine.InvalidRisk.selector);
        hook.publishModel(idA, bids, asks, c, 100e18, CurveTypes.PositionMode.Recenter, e);

        // 3. Valid baseline publish at 2600e18 succeeds
        _publish(idA, KEEPER_A, 100e18);

        // 4. Fast updateReference cannot tilt below minReferenceX18 or above maxReferenceX18 either
        c.referenceX18 = 2340e18;
        c.tiltPpm = -100_000;
        e = _envelope(idA);
        vm.prank(KEEPER_A);
        vm.expectRevert(HookstreamCurveMathEngine.InvalidRisk.selector);
        hook.updateReference(idA, c, 0, CurveTypes.PositionMode.Keep, e);

        c.referenceX18 = 2860e18;
        c.tiltPpm = 100_000;
        vm.prank(KEEPER_A);
        vm.expectRevert(HookstreamCurveMathEngine.InvalidRisk.selector);
        hook.updateReference(idA, c, 0, CurveTypes.PositionMode.Keep, e);

        // 5. Tilted fast update whose raw AND normalized reference both stay inside [2340e18, 2860e18] succeeds
        c.referenceX18 = 2600e18;
        c.tiltPpm = -100_000; // normalized = 2340e18 (exact floor)
        vm.prank(KEEPER_A);
        hook.updateReference(idA, c, 0, CurveTypes.PositionMode.Keep, e);
        assertEq(hook.getState(idA).controls.tiltPpm, -100_000);
    }

    // -------------------------------------------------------------- helpers

    function _publishBidsOnly(bytes32 id) private {
        (CurveTypes.Segment[] memory bids,) = _workedSides();
        CurveTypes.Segment[] memory none = new CurveTypes.Segment[](0);
        S.Envelope memory e = _envelope(id);
        vm.prank(MAKER_A);
        hook.publishModel(id, bids, none, _controls(0), 100e18, CurveTypes.PositionMode.Recenter, e);
    }

    function _oneSidedAskPool()
        private
        returns (PoolKey memory key, bytes32 id, bool buyZeroForOne, MockERC20Decimals quoteNew)
    {
        MockERC20Decimals baseNew = new MockERC20Decimals("Fresh Base", "FB", 18);
        quoteNew = new MockERC20Decimals("Fresh Quote", "FQ", 6);
        key = _key(address(baseNew), address(quoteNew), 500, 10);
        bool base0 = Currency.unwrap(key.currency0) == address(baseNew);
        uint256 ratio = base0
            ? Math.mulDiv(2600e6, uint256(1) << 192, 1e18)
            : Math.mulDiv(1e18, uint256(1) << 192, 2600e6);
        vm.startPrank(MAKER_A);
        id = hook.createPool(key, base0, uint160(Math.sqrt(ratio)));
        hook.configureRisk(id, _risk());
        baseNew.mint(MAKER_A, 100e18);
        baseNew.approve(address(hook), type(uint256).max);
        hook.fundPool(id, base0 ? uint128(100e18) : 0, base0 ? 0 : uint128(100e18));
        hook.resumePool(id);
        CurveTypes.Segment[] memory none = new CurveTypes.Segment[](0);
        CurveTypes.Segment[] memory asks = new CurveTypes.Segment[](1);
        asks[0] = CurveTypes.Segment(0, 20e18, 1_000_500_000_000_000_000, 1_000_500_000_000_000_000);
        hook.publishModel(
            id, none, asks, _controls(0), 100e18, CurveTypes.PositionMode.Recenter, _envelope(id)
        );
        vm.stopPrank();
        buyZeroForOne = !base0;
    }
}
