// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {PoolManager} from "v4-core/PoolManager.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {CurvePoolSwapRouter} from "./CurvePoolActors.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {MockERC20Decimals} from "test/mocks/MockERC20Decimals.sol";

interface ICurvePoolRouter {
    function swap(
        PoolKey calldata key,
        bool zeroForOne,
        bool exactInput,
        uint128 amount,
        uint128 limit
    ) external;
}

interface ICurvePoolQuoter {
    struct QuoteExactSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 exactAmount;
        bytes hookData;
    }

    function quoteExactInputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountOut, uint256 gasEstimate);
    function quoteExactOutputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountIn, uint256 gasEstimate);
}

contract CurvePoolFeeCollector {}

contract CurvePoolFeeController {
    IPoolManager private immutable _manager;
    address public TOKEN_JAR;

    constructor(IPoolManager manager_) {
        _manager = manager_;
        TOKEN_JAR = address(new CurvePoolFeeCollector());
    }

    function push(PoolKey memory key, uint24 packedFee) external {
        _manager.setProtocolFee(key, packedFee);
    }

    function setCollector(address collector) external {
        TOKEN_JAR = collector;
    }
}

abstract contract CurvePoolTestBase is Test {
    using PoolIdLibrary for PoolKey;

    address internal constant MAKER_A = address(0xA11CE);
    address internal constant MAKER_B = address(0xB0B);
    address internal constant KEEPER_A = address(0xAA01);
    address internal constant KEEPER_B = address(0xBB01);
    address internal constant GUARDIAN_A = address(0xAA02);
    address internal constant GUARDIAN_B = address(0xBB02);
    uint256 internal constant WAD = 1e18;

    PoolManager internal manager;
    HookstreamCurveHook internal hook;
    MockERC20Decimals internal base;
    MockERC20Decimals internal quoteToken;
    ICurvePoolRouter internal router;
    CurvePoolFeeController internal controller;
    PoolKey internal keyA;
    PoolKey internal keyB;
    bytes32 internal idA;
    bytes32 internal idB;

    function setUp() public virtual {
        _setup(false);
    }

    function _setup(bool reverse) internal {
        vm.warp(1_000_000);
        manager = new PoolManager(address(this));
        MockERC20Decimals baseTemplate = new MockERC20Decimals("Base", "BASE", 18);
        MockERC20Decimals quoteTemplate = new MockERC20Decimals("Quote", "QUOTE", 6);
        address baseAddress = reverse ? address(0x2000) : address(0x1000);
        address quoteAddress = reverse ? address(0x1000) : address(0x2000);
        vm.etch(baseAddress, address(baseTemplate).code);
        vm.etch(quoteAddress, address(quoteTemplate).code);
        base = MockERC20Decimals(baseAddress);
        quoteToken = MockERC20Decimals(quoteAddress);
        address target = address(uint160(reverse ? 0x22888 : 0x12888));
        deployCodeTo(
            "HookstreamCurveHook.sol:HookstreamCurveHook",
            abi.encode(IPoolManager(address(manager))),
            target
        );
        hook = HookstreamCurveHook(target);
        router = ICurvePoolRouter(address(new CurvePoolSwapRouter(IPoolManager(address(manager)))));
        controller = new CurvePoolFeeController(IPoolManager(address(manager)));
        manager.setProtocolFeeController(address(controller));
        keyA = _key(address(base), address(quoteToken), 0, 60);
        keyB = _key(address(base), address(quoteToken), 3000, 120);
        idA = _createAndFund(keyA, MAKER_A, address(base), 100e18, 260_000e6);
        idB = _createAndFund(keyB, MAKER_B, address(base), 100e18, 260_000e6);
        vm.prank(MAKER_A);
        hook.setKeeper(idA, KEEPER_A);
        vm.prank(MAKER_A);
        hook.setGuardian(idA, GUARDIAN_A);
        vm.prank(MAKER_B);
        hook.setKeeper(idB, KEEPER_B);
        vm.prank(MAKER_B);
        hook.setGuardian(idB, GUARDIAN_B);
        _resumeAndPublish(idA, MAKER_A, 100e18);
        _resumeAndPublish(idB, MAKER_B, 100e18);
        base.mint(address(this), 10_000e18);
        quoteToken.mint(address(this), 26_000_000e6);
        base.approve(address(router), type(uint256).max);
        quoteToken.approve(address(router), type(uint256).max);
    }

    function _key(address a, address b, uint24 fee, int24 spacing)
        internal
        view
        returns (PoolKey memory)
    {
        return PoolKey(
            Currency.wrap(a < b ? a : b),
            Currency.wrap(a < b ? b : a),
            fee,
            spacing,
            IHooks(address(hook))
        );
    }

    function _createAndFund(
        PoolKey memory key,
        address maker,
        address baseToken,
        uint128 baseAmount,
        uint128 quoteAmount
    ) internal returns (bytes32 id) {
        bool base0 = Currency.unwrap(key.currency0) == baseToken;
        // This fixture uses a 2600 quote/base reference with base18 and quote6.
        uint256 ratio = base0
            ? Math.mulDiv(2600e6, uint256(1) << 192, 1e18)
            : Math.mulDiv(1e18, uint256(1) << 192, 2600e6);
        vm.prank(maker);
        id = hook.createPool(key, base0, uint160(Math.sqrt(ratio)));
        vm.prank(maker);
        hook.configureRisk(id, _risk());
        MockERC20Decimals token0 = MockERC20Decimals(Currency.unwrap(key.currency0));
        MockERC20Decimals token1 = MockERC20Decimals(Currency.unwrap(key.currency1));
        uint128 a0 = base0 ? baseAmount : quoteAmount;
        uint128 a1 = base0 ? quoteAmount : baseAmount;
        token0.mint(maker, a0);
        token1.mint(maker, a1);
        vm.startPrank(maker);
        token0.approve(address(hook), type(uint256).max);
        token1.approve(address(hook), type(uint256).max);
        hook.fundPool(id, a0, a1);
        vm.stopPrank();
    }

    function _risk() internal pure returns (S.RiskConfig memory r) {
        r.maxBaseTrade = 20e18;
        r.maxQuoteTrade = 60_000e6;
        r.maxBaseDepth = 1000e18;
        r.maxQuoteDepth = 2_600_000e6;
        r.maxBaseVolume = 200e18;
        r.maxQuoteVolume = 520_000e6;
        r.volumeWindow = 60;
        r.maxModelAge = 120;
        r.minSpreadPpm = 500;
        r.maxExtraSpreadBid = 100_000;
        r.maxExtraSpreadAsk = 100_000;
        r.maxRecoveryRate = 5e18;
        r.maxAbsTiltPpm = 100_000;
        r.minReferenceX18 = 1;
        r.maxReferenceX18 = 1e30;
        r.maxTargetBaseRaw = 1000e18;
    }

    function _controls(uint64 rate) internal pure returns (CurveTypes.Controls memory c) {
        c.referenceX18 = 2600e18;
        c.recoveryRate = rate;
    }

    function _workedSides()
        internal
        pure
        returns (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks)
    {
        bids = new CurveTypes.Segment[](1);
        asks = new CurveTypes.Segment[](1);
        bids[0] =
            CurveTypes.Segment(-10e18, 10e18, 997_500_000_000_000_000, 1_001_500_000_000_000_000);
        asks[0] =
            CurveTypes.Segment(-10e18, 10e18, 998_500_000_000_000_000, 1_002_500_000_000_000_000);
    }

    function _envelope(bytes32 id) internal view returns (S.Envelope memory e) {
        S.State memory s = hook.getState(id);
        e.poolId = id;
        e.nonce = s.nonce + 1;
        e.expectedModelVersion = s.modelVersion;
        e.controlEpoch = s.controlEpoch;
        e.observedAt = uint40(block.timestamp);
        e.validUntil = uint40(block.timestamp + 60);
        e.maxBase = type(uint128).max;
        e.maxQuote = type(uint128).max;
    }

    function _publish(bytes32 id, address sender, uint128 target) internal {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = _workedSides();
        S.Envelope memory e = _envelope(id);
        vm.prank(sender);
        hook.publishModel(id, bids, asks, _controls(0), target, CurveTypes.PositionMode.Recenter, e);
    }

    function _resumeAndPublish(bytes32 id, address maker, uint128 target) internal {
        vm.prank(maker);
        hook.resumePool(id);
        _publish(id, maker, target);
    }

    function _baseStock(S.State memory s) internal pure returns (uint128) {
        return s.baseIsCurrency0 ? s.stock0 : s.stock1;
    }

    function _quoteStock(S.State memory s) internal pure returns (uint128) {
        return s.baseIsCurrency0 ? s.stock1 : s.stock0;
    }

    function _sellDirection(bytes32 id) internal view returns (bool) {
        return hook.getState(id).baseIsCurrency0;
    }

    function _poolHash(bytes32 id) internal view returns (bytes32) {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = hook.getModel(id);
        return keccak256(abi.encode(hook.getState(id), bids, asks));
    }

    function _swap(bytes32 id, bool sellBase, bool exactInput, uint128 amount)
        internal
        returns (S.Quote memory q)
    {
        bool direction = sellBase == _sellDirection(id);
        q = hook.quote(id, address(router), direction, exactInput, amount);
        router.swap(
            hook.poolKey(id),
            direction,
            exactInput,
            amount,
            uint128(exactInput ? q.takerOut : q.takerIn)
        );
    }

    function _assertClaims() internal view {
        address t0 = Currency.unwrap(keyA.currency0);
        address t1 = Currency.unwrap(keyA.currency1);
        S.State memory a = hook.getState(idA);
        S.State memory b = hook.getState(idB);
        assertEq(hook.aggregateLiability(t0), uint256(a.stock0) + b.stock0);
        assertEq(hook.aggregateLiability(t1), uint256(a.stock1) + b.stock1);
        assertGe(
            manager.balanceOf(address(hook), uint256(uint160(t0))), hook.aggregateLiability(t0)
        );
        assertGe(
            manager.balanceOf(address(hook), uint256(uint160(t1))), hook.aggregateLiability(t1)
        );
    }
}
