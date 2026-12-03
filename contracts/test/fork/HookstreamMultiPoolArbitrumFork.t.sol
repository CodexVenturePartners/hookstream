// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {
    IERC20Metadata
} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {CurvePoolStorage as CPS} from "src/libraries/CurvePoolStorage.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";

interface ISharedForkQuoter {
    struct Params {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 exactAmount;
        bytes hookData;
    }
    function quoteExactInputSingle(Params memory params) external returns (uint256, uint256);
    function quoteExactOutputSingle(Params memory params) external returns (uint256, uint256);
}

interface ISharedForkRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline)
        external
        payable;
}

interface ISharedForkPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface ISharedFeeAdapter {
    function getFee(PoolKey calldata key) external view returns (uint24);
    function triggerFeeUpdate(PoolKey calldata key) external;
}

struct SharedForkExactInput {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 amountIn;
    uint128 amountOutMinimum;
    uint256 minHopPriceX36;
    bytes hookData;
}

struct SharedForkExactOutput {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 amountOut;
    uint128 amountInMaximum;
    uint256 minHopPriceX36;
    bytes hookData;
}

/// @notice SAME-pair/two-maker/one-hook proof against actual pinned official contracts.
/// @dev Fork-only hook deployment and labelled token balance fixtures; never live sends.
abstract contract HookstreamMultiPoolArbitrumForkBase is Test {
    using PoolIdLibrary for PoolKey;
    address private constant MANAGER = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address private constant QUOTER = 0x3972C00f7ed4885e145823eb7C655375d275A1C5;
    address private immutable router;
    address private constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address private constant BASE = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address private constant QUOTE = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address private constant FIXTURE_HOOK = address(uint160(0x992888));
    address private constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    bytes32 private constant SWAP_TOPIC =
        keccak256("HookSwap(bytes32,address,int256,int256,uint24)");
    IPoolManager private manager;
    HookstreamCurveHook private hook;
    address[2] private makers;
    PoolKey[2] private keys;
    bytes32[2] private ids;
    bool private forkEnabled;

    constructor(address officialRouter) {
        router = officialRouter;
    }

    function setUp() public {
        string memory rpc = vm.envOr("ARBITRUM_MAINNET_RPC_URL", string(""));
        bool required = vm.envOr("HOOKSTREAM_SHARED_REQUIRE_FORK", false);
        if (bytes(rpc).length == 0) {
            if (required) fail("required shared fork RPC missing");
            return;
        }
        uint256 pin = vm.envOr("ARBITRUM_MAINNET_FORK_BLOCK", uint256(0));
        if (required) assertGt(pin, 0, "required fork block must be pinned");
        vm.selectFork(pin == 0 ? vm.createFork(rpc) : vm.createFork(rpc, pin));
        assertEq(block.chainid, 42_161);
        manager = IPoolManager(MANAGER);
        forkEnabled = true;
    }

    function test_officialPeripheryAddressesAndSamePairMakerIdentity() public {
        if (!_fork()) return;
        _deployFixture();
        assertGt(MANAGER.code.length, 0);
        assertGt(QUOTER.code.length, 0);
        assertGt(router.code.length, 0);
        assertGt(PERMIT2.code.length, 0);
        assertEq(IERC20Metadata(BASE).decimals(), 18);
        assertEq(IERC20Metadata(QUOTE).decimals(), 6);
        assertTrue(makers[0] != makers[1]);
        assertTrue(ids[0] != ids[1]);
        assertEq(Currency.unwrap(keys[0].currency0), Currency.unwrap(keys[1].currency0));
        assertEq(Currency.unwrap(keys[0].currency1), Currency.unwrap(keys[1].currency1));
        assertEq(address(keys[0].hooks), address(keys[1].hooks));
        assertEq(hook.getState(ids[0]).maker, makers[0]);
        assertEq(hook.getState(ids[1]).maker, makers[1]);
        emit log_named_address("official_router", router);
        emit log_named_address("shared_hook", address(hook));
        emit log_named_address("maker_A", makers[0]);
        emit log_named_address("maker_B", makers[1]);
        emit log_named_bytes32("pool_id_A", ids[0]);
        emit log_named_bytes32("pool_id_B", ids[1]);
        emit log_named_uint("key_fee_A", keys[0].fee);
        emit log_named_uint("key_fee_B", keys[1].fee);
    }

    function test_nativeKeyFeeMetadataDoesNotAddHiddenCustomFillFee() public {
        if (!_fork()) return;
        _deployFixture();
        assertEq(keys[0].fee, 0);
        assertEq(keys[1].fee, 3000);
        for (uint256 mode; mode < 4; ++mode) {
            (bool zeroForOne, bool exactInput, uint128 amount) = _mode(mode);
            CPS.Quote memory a = hook.quote(ids[0], QUOTER, zeroForOne, exactInput, amount);
            CPS.Quote memory b = hook.quote(ids[1], QUOTER, zeroForOne, exactInput, amount);
            assertEq(a.feePips, b.feePips);
            assertEq(a.takerIn, b.takerIn);
            assertEq(a.takerOut, b.takerOut);
            (uint256 resultA,) = _officialQuote(0, zeroForOne, exactInput, amount);
            (uint256 resultB,) = _officialQuote(1, zeroForOne, exactInput, amount);
            assertEq(resultA, resultB, "native key fee is not a hidden custom swap fee");
        }
    }

    function test_officialQuoterBothPoolsAllFourModesDoesNotMutate() public {
        if (!_fork()) return;
        _deployFixture();
        for (uint256 p; p < 2; ++p) {
            for (uint256 mode; mode < 4; ++mode) {
                (bool zeroForOne, bool exactInput, uint128 amount) = _mode(mode);
                CPS.Quote memory q = hook.quote(ids[p], QUOTER, zeroForOne, exactInput, amount);
                bytes32 beforeState = _bothHash();
                (uint256 result,) = _officialQuote(p, zeroForOne, exactInput, amount);
                assertEq(result, exactInput ? q.takerOut : q.takerIn);
                assertEq(_bothHash(), beforeState, "quoter cannot commit either pool fill");
            }
        }
    }

    function test_officialUniversalRouterBothPoolsAllFourModesConserveStocks() public {
        if (!_fork()) return;
        _deployFixture();
        for (uint256 p; p < 2; ++p) {
            for (uint256 mode; mode < 4; ++mode) {
                _assertRoute(p, mode);
            }
        }
    }

    function test_sharedQuoteExhaustionCannotSpendOtherMakerInventory() public {
        if (!_fork()) return;
        _deployFixture();
        CPS.State memory a = hook.getState(ids[0]);
        bytes32 bHash = _poolHash(1);
        vm.prank(makers[0]);
        hook.withdrawPool(ids[0], 0, a.stock1);
        assertEq(_poolHash(1), bHash, "A withdrawal cannot change B");
        assertEq(hook.getState(ids[0]).stock1, 0);
        assertGt(hook.getState(ids[1]).stock1, 0);
        assertEq(hook.aggregateLiability(QUOTE), hook.getState(ids[1]).stock1);
        _resumeAndPublish(0);
        vm.expectRevert();
        hook.quote(ids[0], router, true, true, 1e16);
        assertEq(_poolHash(1), bHash);
        _assertRoute(1, 0);
        assertGt(hook.getState(ids[1]).stock1, 0);
    }

    function test_routerSlippageFailureRollsBackBothPools() public {
        if (!_fork()) return;
        _deployFixture();
        for (uint256 p; p < 2; ++p) {
            for (uint256 mode; mode < 4; ++mode) {
                (bool zeroForOne, bool exactInput, uint128 amount) = _mode(mode);
                CPS.Quote memory q = hook.quote(ids[p], router, zeroForOne, exactInput, amount);
                bytes32 oldState = _bothHash();
                uint128 bad = uint128(exactInput ? q.takerOut + 1 : q.takerIn - 1);
                vm.expectRevert();
                _route(p, zeroForOne, exactInput, amount, bad, 0);
                assertEq(_bothHash(), oldState);
            }
        }
    }

    function test_actualAdapterPolicyForFundedPools() public {
        if (!_fork()) return;
        _deployFixture();
        ISharedFeeAdapter adapter = ISharedFeeAdapter(manager.protocolFeeController());
        for (uint256 p; p < 2; ++p) {
            uint24 packed = adapter.getFee(keys[p]);
            adapter.triggerFeeUpdate(keys[p]);
            (uint24 zeroForOne,) = hook.feeContext(ids[p], true);
            (uint24 oneForZero,) = hook.feeContext(ids[p], false);
            assertEq(zeroForOne, packed & 0xfff);
            assertEq(oneForZero, packed >> 12);
            emit log_named_uint("pool_index", p);
            emit log_named_uint("directional_policy_packed", packed);
            _assertRoute(p, 0);
            _assertRoute(p, 3);
        }
    }

    function test_poolSpecificProtocolFeesPayRealCollector() public {
        if (!_fork()) return;
        _deployFixture();
        address controller = manager.protocolFeeController();
        assertGt(controller.code.length, 0, "actual protocol controller");
        vm.prank(controller);
        manager.setProtocolFee(keys[0], uint24(300 | (500 << 12)));
        vm.prank(controller);
        manager.setProtocolFee(keys[1], uint24(700 | (900 << 12)));
        emit log("SIMULATED fork-local protocol policy overrides; not actual live policy settings");
        for (uint256 p; p < 2; ++p) {
            for (uint256 mode; mode < 4; ++mode) {
                _assertRoute(p, mode);
            }
        }
    }

    function test_poolSpecificCallerDiscountAndQuoterIdentity() public {
        if (!_fork()) return;
        _deployFixture();
        vm.startPrank(makers[0]);
        hook.setCallerDiscount(ids[0], QUOTER, 100);
        hook.setCallerDiscount(ids[0], router, 100);
        vm.stopPrank();
        _resumeAndPublish(0);
        for (uint256 mode; mode < 4; ++mode) {
            (bool zeroForOne, bool exactInput, uint128 amount) = _mode(mode);
            CPS.Quote memory a = hook.quote(ids[0], router, zeroForOne, exactInput, amount);
            CPS.Quote memory b = hook.quote(ids[1], router, zeroForOne, exactInput, amount);
            assertEq(a.discountPpm, 100);
            assertEq(b.discountPpm, 0);
            (uint256 quoted,) = _officialQuote(0, zeroForOne, exactInput, amount);
            assertEq(quoted, exactInput ? a.takerOut : a.takerIn);
            _assertRoute(0, mode);
        }
        CPS.Quote memory publicPrice = hook.quote(ids[0], address(0xBEEF), true, true, 1e16);
        assertEq(publicPrice.discountPpm, 0);
        emit log("One shared Quoter identity represents only its aligned router discount row.");
    }

    /// Same pair, third maker, opposite orientation: USDC (currency1) is this pool's base.
    function test_baseAsCurrency1PoolOnSamePairSettlesAllFourModes() public {
        if (!_fork()) return;
        _deployFixture();
        address maker = makeAddr("shared-fork-maker-C");
        PoolKey memory key =
            PoolKey(Currency.wrap(BASE), Currency.wrap(QUOTE), 500, 30, IHooks(address(hook)));
        vm.startPrank(maker);
        bytes32 id = hook.createPool(
            key, false, uint160(Math.sqrt(Math.mulDiv(2600e6, uint256(1) << 192, 1e18)))
        );
        hook.configureRisk(id, _reverseRisk());
        deal(BASE, maker, 8e18);
        deal(QUOTE, maker, 20_000e6);
        IERC20(BASE).approve(address(hook), type(uint256).max);
        IERC20(QUOTE).approve(address(hook), type(uint256).max);
        hook.fundPool(id, 8e18, 20_000e6);
        hook.resumePool(id);
        CPS.State memory s = hook.getState(id);
        assertFalse(s.baseIsCurrency0);
        CurveTypes.Segment[] memory bids = new CurveTypes.Segment[](1);
        CurveTypes.Segment[] memory asks = new CurveTypes.Segment[](1);
        bids[0] = CurveTypes.Segment(-20_000e6, 20_000e6, 9975e14, 10_015e14);
        asks[0] = CurveTypes.Segment(-20_000e6, 20_000e6, 9985e14, 10_025e14);
        hook.publishModel(
            id,
            bids,
            asks,
            CurveTypes.Controls(uint128(uint256(1e18) / 2600), 0, 0, 0, 0),
            s.stock1,
            CurveTypes.PositionMode.Recenter,
            _envelope(id, s)
        );
        vm.stopPrank();
        bytes32 othersBefore = keccak256(abi.encode(_poolHash(0), _poolHash(1)));
        for (uint256 mode; mode < 4; ++mode) {
            (bool zeroForOne, bool exactInput, uint128 amount) = _mode(mode);
            CPS.Quote memory q = hook.quote(id, router, zeroForOne, exactInput, amount);
            CPS.State memory beforeState = hook.getState(id);
            IERC20 input = IERC20(zeroForOne ? BASE : QUOTE);
            IERC20 output = IERC20(zeroForOne ? QUOTE : BASE);
            uint256 inBefore = input.balanceOf(address(this));
            uint256 outBefore = output.balanceOf(address(this));
            _routeKey(
                key,
                zeroForOne,
                exactInput,
                amount,
                uint128(exactInput ? q.takerOut : q.takerIn),
                Math.mulDiv(q.takerOut, 1e36, q.takerIn)
            );
            assertEq(inBefore - input.balanceOf(address(this)), q.takerIn);
            assertEq(output.balanceOf(address(this)) - outBefore, q.takerOut);
            CPS.State memory afterState = hook.getState(id);
            assertEq(
                afterState.stock0,
                zeroForOne ? beforeState.stock0 + q.makerIn : beforeState.stock0 - q.makerOut
            );
            assertEq(
                afterState.stock1,
                zeroForOne ? beforeState.stock1 - q.makerOut : beforeState.stock1 + q.makerIn
            );
            // Buying base (USDC) moves z up by the base delivered, on currency1's side.
            int256 zMove = int256(afterState.effectiveZ) - int256(beforeState.effectiveZ);
            assertEq(zMove, zeroForOne ? int256(q.baseAmount) : -int256(q.baseAmount));
        }
        assertEq(keccak256(abi.encode(_poolHash(0), _poolHash(1))), othersBefore);
        CPS.State memory c = hook.getState(id);
        assertEq(
            hook.aggregateLiability(BASE),
            hook.getState(ids[0]).stock0 + hook.getState(ids[1]).stock0 + c.stock0
        );
        assertEq(
            hook.aggregateLiability(QUOTE),
            hook.getState(ids[0]).stock1 + hook.getState(ids[1]).stock1 + c.stock1
        );
    }

    /// One Universal Router call, one unlock, two SWAP_EXACT_IN_SINGLE hops into both makers.
    function test_oneRouterCallSplitsAcrossBothMakerPools() public {
        if (!_fork()) return;
        _deployFixture();
        uint128[2] memory amounts = [uint128(1e16), uint128(2e16)];
        CPS.Quote[2] memory q;
        CPS.State[2] memory before;
        bytes[] memory params = new bytes[](4);
        for (uint256 p; p < 2; ++p) {
            q[p] = hook.quote(ids[p], router, true, true, amounts[p]);
            before[p] = hook.getState(ids[p]);
            params[p] = abi.encode(
                SharedForkExactInput(
                    keys[p],
                    true,
                    amounts[p],
                    uint128(q[p].takerOut),
                    Math.mulDiv(q[p].takerOut, 1e36, q[p].takerIn),
                    ""
                )
            );
        }
        params[2] = abi.encode(keys[0].currency0, uint256(amounts[0]) + amounts[1]);
        params[3] = abi.encode(keys[0].currency1, q[0].takerOut + q[1].takerOut);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            abi.encodePacked(bytes1(0x06), bytes1(0x06), bytes1(0x0c), bytes1(0x0f)), params
        );
        uint256 inBefore = IERC20(BASE).balanceOf(address(this));
        uint256 outBefore = IERC20(QUOTE).balanceOf(address(this));
        vm.recordLogs();
        ISharedForkRouter(router).execute(hex"10", inputs, block.timestamp + 60);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(inBefore - IERC20(BASE).balanceOf(address(this)), uint256(amounts[0]) + amounts[1]);
        assertEq(IERC20(QUOTE).balanceOf(address(this)) - outBefore, q[0].takerOut + q[1].takerOut);
        uint256 events;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == SWAP_TOPIC) ++events;
        }
        assertEq(events, 2, "one hook fill event per maker pool");
        for (uint256 p; p < 2; ++p) {
            CPS.State memory a = hook.getState(ids[p]);
            assertEq(a.stock0, before[p].stock0 + q[p].makerIn);
            assertEq(a.stock1, before[p].stock1 - q[p].makerOut);
            assertEq(a.fillSequence, before[p].fillSequence + 1);
        }
        assertEq(
            hook.aggregateLiability(BASE),
            hook.getState(ids[0]).stock0 + hook.getState(ids[1]).stock0
        );
        assertEq(
            hook.aggregateLiability(QUOTE),
            hook.getState(ids[0]).stock1 + hook.getState(ids[1]).stock1
        );
    }

    /// Real CREATE2 through the standard deterministic deployer, not deployCodeTo.
    function test_create2DeploymentThroughDeterministicDeployer() public {
        if (!_fork()) return;
        assertGt(CREATE2_DEPLOYER.code.length, 0);
        bytes memory init = abi.encodePacked(
            vm.getCode("HookstreamCurveHook.sol:HookstreamCurveHook"), abi.encode(MANAGER)
        );
        bytes32 initHash = keccak256(init);
        bytes32 salt;
        address predicted;
        for (uint256 i;; ++i) {
            salt = bytes32(i);
            predicted = vm.computeCreate2Address(salt, initHash, CREATE2_DEPLOYER);
            if (uint160(predicted) & 0x3FFF == 0x2888 && predicted.code.length == 0) break;
        }
        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, init));
        assertTrue(ok, "deterministic deployment");
        HookstreamCurveHook deployed = HookstreamCurveHook(predicted);
        assertEq(address(deployed.poolManager()), MANAGER);
        assertEq(address(deployed.mathEngine()), vm.computeCreateAddress(predicted, 1));
        assertGt(address(deployed.mathEngine()).code.length, 0);
        // The real PoolManager accepts the mined flags and the hook serves a funded swap.
        hook = deployed;
        address maker = makeAddr("shared-fork-create2-maker");
        PoolKey memory key =
            PoolKey(Currency.wrap(BASE), Currency.wrap(QUOTE), 0, 10, IHooks(predicted));
        vm.startPrank(maker);
        bytes32 id = deployed.createPool(
            key, true, uint160(Math.sqrt(Math.mulDiv(2600e6, uint256(1) << 192, 1e18)))
        );
        deployed.configureRisk(id, _risk());
        deal(BASE, maker, 10e18);
        deal(QUOTE, maker, 50_000e6);
        IERC20(BASE).approve(predicted, type(uint256).max);
        IERC20(QUOTE).approve(predicted, type(uint256).max);
        deployed.fundPool(id, 10e18, 50_000e6);
        deployed.resumePool(id);
        CPS.State memory s = deployed.getState(id);
        CurveTypes.Segment[] memory bids = new CurveTypes.Segment[](1);
        CurveTypes.Segment[] memory asks = new CurveTypes.Segment[](1);
        bids[0] = CurveTypes.Segment(-10e18, 10e18, 9975e14, 10_015e14);
        asks[0] = CurveTypes.Segment(-10e18, 10e18, 9985e14, 10_025e14);
        deployed.publishModel(
            id,
            bids,
            asks,
            CurveTypes.Controls(2600e18, 0, 0, 0, 0),
            s.stock0,
            CurveTypes.PositionMode.Recenter,
            _envelope(id, s)
        );
        vm.stopPrank();
        deal(BASE, address(this), 1e18);
        IERC20(BASE).approve(PERMIT2, type(uint256).max);
        ISharedForkPermit2(PERMIT2)
            .approve(BASE, router, type(uint160).max, uint48(block.timestamp + 1 days));
        CPS.Quote memory q = deployed.quote(id, router, true, true, 1e16);
        uint256 outBefore = IERC20(QUOTE).balanceOf(address(this));
        _routeKey(key, true, true, 1e16, uint128(q.takerOut), Math.mulDiv(q.takerOut, 1e36, q.takerIn));
        assertEq(IERC20(QUOTE).balanceOf(address(this)) - outBefore, q.takerOut);
    }

    function _deployFixture() private {
        assertEq(FIXTURE_HOOK.code.length, 0, "fixture address must be unused");
        deployCodeTo(
            "HookstreamCurveHook.sol:HookstreamCurveHook", abi.encode(manager), FIXTURE_HOOK
        );
        hook = HookstreamCurveHook(FIXTURE_HOOK);
        makers[0] = makeAddr("shared-fork-maker-A");
        makers[1] = makeAddr("shared-fork-maker-B");
        for (uint256 p; p < 2; ++p) {
            keys[p] = PoolKey(
                Currency.wrap(BASE),
                Currency.wrap(QUOTE),
                p == 0 ? uint24(0) : uint24(3000),
                p == 0 ? int24(10) : int24(60),
                IHooks(address(hook))
            );
            uint256 ratioX192 = Math.mulDiv(2600e6, uint256(1) << 192, 1e18);
            vm.prank(makers[p]);
            ids[p] = hook.createPool(keys[p], true, uint160(Math.sqrt(ratioX192)));
            vm.prank(makers[p]);
            hook.configureRisk(ids[p], _risk());
            deal(BASE, makers[p], 10e18);
            deal(QUOTE, makers[p], 50_000e6);
            vm.startPrank(makers[p]);
            IERC20(BASE).approve(address(hook), type(uint256).max);
            IERC20(QUOTE).approve(address(hook), type(uint256).max);
            hook.fundPool(ids[p], 10e18, 50_000e6);
            vm.stopPrank();
            _resumeAndPublish(p);
        }
        deal(BASE, address(this), 10e18);
        deal(QUOTE, address(this), 100_000e6);
        IERC20(BASE).approve(PERMIT2, type(uint256).max);
        IERC20(QUOTE).approve(PERMIT2, type(uint256).max);
        ISharedForkPermit2(PERMIT2)
            .approve(BASE, router, type(uint160).max, uint48(block.timestamp + 1 days));
        ISharedForkPermit2(PERMIT2)
            .approve(QUOTE, router, type(uint160).max, uint48(block.timestamp + 1 days));
    }

    function _risk() private pure returns (CPS.RiskConfig memory r) {
        r.maxBaseTrade = 5e18;
        r.maxQuoteTrade = 20_000e6;
        r.maxBaseDepth = 20e18;
        r.maxQuoteDepth = 100_000e6;
        r.maxBaseVolume = 200e18;
        r.maxQuoteVolume = 5_000_000e6;
        r.volumeWindow = 60;
        r.maxModelAge = 300;
        r.minSpreadPpm = 500;
        r.maxExtraSpreadBid = 10_000;
        r.maxExtraSpreadAsk = 10_000;
        r.maxRecoveryRate = 2e18;
        r.maxAbsTiltPpm = 100_000;
        r.minReferenceX18 = 1e18;
        r.maxReferenceX18 = 1e30;
        r.maxTargetBaseRaw = 100e18;
    }

    function _reverseRisk() private pure returns (CPS.RiskConfig memory r) {
        r.maxBaseTrade = 20_000e6;
        r.maxQuoteTrade = 10e18;
        r.maxBaseDepth = 40_000e6;
        r.maxQuoteDepth = 100e18;
        r.maxBaseVolume = 1_000_000e6;
        r.maxQuoteVolume = 1_000e18;
        r.volumeWindow = 60;
        r.maxModelAge = 300;
        r.minSpreadPpm = 500;
        r.maxExtraSpreadBid = 10_000;
        r.maxExtraSpreadAsk = 10_000;
        r.maxRecoveryRate = 1e9;
        r.maxAbsTiltPpm = 100_000;
        r.minReferenceX18 = 1;
        r.maxReferenceX18 = 1e30;
        r.maxTargetBaseRaw = 1e12;
    }

    function _envelope(bytes32 id, CPS.State memory s) private view returns (CPS.Envelope memory) {
        return CPS.Envelope(
            id,
            s.nonce + 1,
            s.modelVersion,
            s.controlEpoch,
            uint40(block.timestamp),
            uint40(block.timestamp + 120),
            0,
            uint128(type(int128).max),
            0,
            uint128(type(int128).max)
        );
    }

    function _resumeAndPublish(uint256 p) private {
        vm.prank(makers[p]);
        hook.resumePool(ids[p]);
        CPS.State memory s = hook.getState(ids[p]);
        CPS.Envelope memory e = CPS.Envelope(
            ids[p],
            s.nonce + 1,
            s.modelVersion,
            s.controlEpoch,
            uint40(block.timestamp),
            uint40(block.timestamp + 120),
            0,
            uint128(type(int128).max),
            0,
            uint128(type(int128).max)
        );
        CurveTypes.Segment[] memory bids = new CurveTypes.Segment[](1);
        CurveTypes.Segment[] memory asks = new CurveTypes.Segment[](1);
        bids[0] = CurveTypes.Segment(-10e18, 10e18, 9975e14, 10_015e14);
        asks[0] = CurveTypes.Segment(-10e18, 10e18, 9985e14, 10_025e14);
        vm.prank(makers[p]);
        hook.publishModel(
            ids[p],
            bids,
            asks,
            CurveTypes.Controls(2600e18, 0, 0, 0, 5e17),
            s.stock0,
            CurveTypes.PositionMode.Recenter,
            e
        );
    }

    function _officialQuote(uint256 p, bool zeroForOne, bool exactInput, uint128 amount)
        private
        returns (uint256, uint256)
    {
        ISharedForkQuoter.Params memory params =
            ISharedForkQuoter.Params(keys[p], zeroForOne, amount, "");
        return exactInput
            ? ISharedForkQuoter(QUOTER).quoteExactInputSingle(params)
            : ISharedForkQuoter(QUOTER).quoteExactOutputSingle(params);
    }

    function _assertRoute(uint256 p, uint256 mode) private {
        (bool zeroForOne, bool exactInput, uint128 amount) = _mode(mode);
        CPS.Quote memory q = hook.quote(ids[p], router, zeroForOne, exactInput, amount);
        CPS.State memory beforeState = hook.getState(ids[p]);
        bytes32 otherBefore = _poolHash(1 - p);
        IERC20 input = IERC20(zeroForOne ? BASE : QUOTE);
        IERC20 output = IERC20(zeroForOne ? QUOTE : BASE);
        uint256 inBefore = input.balanceOf(address(this));
        uint256 outBefore = output.balanceOf(address(this));
        uint256 collectorBefore =
            q.protocolFee == 0 ? 0 : IERC20(q.feeCurrency).balanceOf(q.collector);
        vm.recordLogs();
        _route(
            p,
            zeroForOne,
            exactInput,
            amount,
            uint128(exactInput ? q.takerOut : q.takerIn),
            Math.mulDiv(q.takerOut, 1e36, q.takerIn)
        );
        _assertEvent(vm.getRecordedLogs(), p, q, zeroForOne);
        assertEq(inBefore - input.balanceOf(address(this)), q.takerIn);
        assertEq(output.balanceOf(address(this)) - outBefore, q.takerOut);
        CPS.State memory afterState = hook.getState(ids[p]);
        assertEq(
            afterState.stock0,
            zeroForOne ? beforeState.stock0 + q.makerIn : beforeState.stock0 - q.makerOut
        );
        assertEq(
            afterState.stock1,
            zeroForOne ? beforeState.stock1 - q.makerOut : beforeState.stock1 + q.makerIn
        );
        assertEq(afterState.fillSequence, beforeState.fillSequence + 1);
        assertEq(_poolHash(1 - p), otherBefore, "other maker state remains unchanged");
        assertEq(
            hook.aggregateLiability(BASE),
            hook.getState(ids[0]).stock0 + hook.getState(ids[1]).stock0
        );
        assertEq(
            hook.aggregateLiability(QUOTE),
            hook.getState(ids[0]).stock1 + hook.getState(ids[1]).stock1
        );
        if (q.protocolFee != 0) {
            assertEq(IERC20(q.feeCurrency).balanceOf(q.collector) - collectorBefore, q.protocolFee);
        }
    }

    function _assertEvent(Vm.Log[] memory logs, uint256 p, CPS.Quote memory q, bool zeroForOne)
        private
        view
    {
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter != address(hook) || logs[i].topics.length == 0
                    || logs[i].topics[0] != SWAP_TOPIC
            ) continue;
            ++count;
            assertEq(logs[i].topics[1], ids[p]);
            (int256 amount0, int256 amount1, uint24 fee) =
                abi.decode(logs[i].data, (int256, int256, uint24));
            assertEq(amount0, zeroForOne ? int256(q.takerIn) : -int256(q.takerOut));
            assertEq(amount1, zeroForOne ? -int256(q.takerOut) : int256(q.takerIn));
            assertEq(fee, q.feePips);
        }
        assertEq(count, 1, "one authoritative hook fill event");
    }

    function _route(
        uint256 p,
        bool zeroForOne,
        bool exactInput,
        uint128 amount,
        uint128 limit,
        uint256 hopPrice
    ) private {
        _routeKey(keys[p], zeroForOne, exactInput, amount, limit, hopPrice);
    }

    function _routeKey(
        PoolKey memory key,
        bool zeroForOne,
        bool exactInput,
        uint128 amount,
        uint128 limit,
        uint256 hopPrice
    ) private {
        bytes[] memory params = new bytes[](3);
        params[0] = exactInput
            ? abi.encode(SharedForkExactInput(key, zeroForOne, amount, limit, hopPrice, ""))
            : abi.encode(SharedForkExactOutput(key, zeroForOne, amount, limit, hopPrice, ""));
        params[1] = abi.encode(
            zeroForOne ? key.currency0 : key.currency1, uint256(exactInput ? amount : limit)
        );
        params[2] = abi.encode(
            zeroForOne ? key.currency1 : key.currency0, uint256(exactInput ? limit : amount)
        );
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            abi.encodePacked(
                bytes1(exactInput ? uint8(0x06) : uint8(0x08)), bytes1(0x0c), bytes1(0x0f)
            ),
            params
        );
        ISharedForkRouter(router).execute(hex"10", inputs, block.timestamp + 60);
    }

    function _mode(uint256 mode)
        private
        pure
        returns (bool zeroForOne, bool exactInput, uint128 amount)
    {
        if (mode == 0) return (true, true, 1e16);
        if (mode == 1) return (false, true, 26e6);
        if (mode == 2) return (true, false, 10e6);
        return (false, false, 3e15);
    }

    function _poolHash(uint256 p) private view returns (bytes32) {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = hook.getModel(ids[p]);
        return keccak256(abi.encode(hook.getState(ids[p]), bids, asks));
    }

    function _bothHash() private view returns (bytes32) {
        return keccak256(
            abi.encode(
                _poolHash(0),
                _poolHash(1),
                hook.aggregateLiability(BASE),
                hook.aggregateLiability(QUOTE)
            )
        );
    }

    function _fork() private returns (bool) {
        if (!forkEnabled) vm.skip(true);
        return forkEnabled;
    }
}

contract HookstreamMultiPoolArbitrumFork211Test is HookstreamMultiPoolArbitrumForkBase {
    constructor() HookstreamMultiPoolArbitrumForkBase(0x8B844f885672f333Bc0042cB669255f93a4C1E6b) {}
}

contract HookstreamMultiPoolArbitrumFork212Test is HookstreamMultiPoolArbitrumForkBase {
    constructor() HookstreamMultiPoolArbitrumForkBase(0x2d01411773c8C24805306E89A41F7855C3c4Fe65) {}
}
