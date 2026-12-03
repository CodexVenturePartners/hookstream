// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {DemoKit} from "./DemoKit.sol";

interface IUniversalRouterLike {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline)
        external
        payable;
}

interface IPermit2Like {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IDemoToken {
    function mint(address to, uint256 amount) external;
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

/// @dev Uniswap v4's exact-output single-pool swap, as the Universal Router on Unichain Sepolia
/// decodes it. Universal Router 2.1.1 and 2.1.2 take one more field before hookData (a per-hop
/// price limit); the fork suite covers those two.
struct ExactOutputSingle {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 amountOut;
    uint128 amountInMaximum;
    bytes hookData;
}

/// @notice One swap through Uniswap's own Universal Router, split across both demo makers.
/// Buys SIZE dWETH for dUSDC in a single `execute` call: one exact-output swap into each maker's
/// pool, the dUSDC paid once, the dWETH taken once. The wallet first republishes both makers'
/// quotes, because a quote lives at most 300 s.
/// @dev The split is chosen here, in steps of 0.5 dWETH, as the cheapest total by the hook's own
/// quotes for this router. Uniswap's router contract only executes it; choosing a split inside
/// Uniswap's own apps is what its routing service does for hooks it has allowlisted.
/// The two makers get the shapes of the demo page's story (maker A wide spread and big size,
/// maker B tight spread and small size) at 2,600 dUSDC, both recentred. REFRESH=false keeps the
/// quotes already on chain. SIZE is in raw base units (default 12e18: more than the 10 dWETH
/// either maker fills in one trade). UNIVERSAL_ROUTER overrides the router address.
contract SplitViaUniversalRouter is DemoKit {
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    /// Uniswap v4 deployments page, Unichain Sepolia; checked on chain.
    address internal constant UNICHAIN_SEPOLIA_ROUTER = 0xf70536B3bcC1bD1a972dc186A2cf84cC6da6Be5D;
    uint128 internal constant STEP = 5e17;
    uint8 internal constant SWAP_EXACT_OUT_SINGLE = 0x08;
    uint8 internal constant SETTLE_ALL = 0x0c;
    uint8 internal constant TAKE_ALL = 0x0f;
    bytes internal constant V4_SWAP = hex"10";
    uint128 internal constant REFERENCE_X18 = 2600e18;

    error NoRouter();
    error NoSplit();
    error NotFilled();

    function run() external {
        Deployment memory d = _readDeployment();
        HookstreamCurveHook hook = HookstreamCurveHook(d.hook);
        address router = vm.envOr(
            "UNIVERSAL_ROUTER", block.chainid == 1301 ? UNICHAIN_SEPOLIA_ROUTER : address(0)
        );
        if (router == address(0)) revert NoRouter();
        uint128 size = uint128(vm.envOr("SIZE", uint256(12e18)));
        // Buying base pays quote: zeroForOne when quote is currency0.
        bool zeroForOne = !hook.getState(d.poolA).baseIsCurrency0;

        if (vm.envOr("REFRESH", true)) {
            CurveTypes.Controls memory controls;
            controls.referenceX18 = REFERENCE_X18;
            CurveTypes.PositionMode recenter = CurveTypes.PositionMode.Recenter;
            vm.startBroadcast();
            uint128 stockA = _baseStock(hook, d.poolA);
            uint128 stockB = _baseStock(hook, d.poolB);
            _publishModel(hook, d.poolA, _wideBids(), _wideAsks(), controls, recenter, stockA);
            _publishModel(hook, d.poolB, _tightBids(), _tightAsks(), controls, recenter, stockB);
            vm.stopBroadcast();
        }

        (uint128 partA, uint256 costA, uint256 costB) =
            _cheapestSplit(hook, d, router, zeroForOne, size);
        // A tenth of a percent of room, in case another fill lands first. What is paid is what
        // the hook charges; the receipt shows it.
        uint256 maxA = costA + costA / 1000;
        uint256 maxB = costB + costB / 1000;

        bytes[] memory params = new bytes[](4);
        params[0] = abi.encode(
            ExactOutputSingle(_key(d, FEE_A, SPACING_A), zeroForOne, partA, uint128(maxA), "")
        );
        params[1] = abi.encode(
            ExactOutputSingle(
                _key(d, FEE_B, SPACING_B), zeroForOne, size - partA, uint128(maxB), ""
            )
        );
        params[2] = abi.encode(d.quote, maxA + maxB); // pay at most this
        params[3] = abi.encode(d.base, uint256(size)); // receive at least this
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            abi.encodePacked(SWAP_EXACT_OUT_SINGLE, SWAP_EXACT_OUT_SINGLE, SETTLE_ALL, TAKE_ALL),
            params
        );

        vm.startBroadcast();
        (, address wallet,) = vm.readCallers();
        uint256 before = IDemoToken(d.base).balanceOf(wallet);
        IDemoToken(d.quote).mint(wallet, maxA + maxB); // test token with an open mint
        IDemoToken(d.quote).approve(PERMIT2, type(uint256).max);
        IPermit2Like(PERMIT2)
            .approve(d.quote, router, type(uint160).max, uint48(block.timestamp + 1 days));
        IUniversalRouterLike(router).execute(V4_SWAP, inputs, block.timestamp + 900);
        vm.stopBroadcast();
        if (IDemoToken(d.base).balanceOf(wallet) != before + size) revert NotFilled();

        console2.log("router", router);
        console2.log("maker A fills, raw dWETH", partA);
        console2.log("maker B fills, raw dWETH", size - partA);
        console2.log("quoted cost, raw dUSDC", costA + costB);
    }

    /// @dev Both makers take part: `size` is meant to be more than either fills alone.
    function _cheapestSplit(
        HookstreamCurveHook hook,
        Deployment memory d,
        address router,
        bool zeroForOne,
        uint128 size
    ) private view returns (uint128 partA, uint256 costA, uint256 costB) {
        uint256 best = type(uint256).max;
        for (uint128 a = STEP; a < size; a += STEP) {
            try hook.quote(d.poolA, router, zeroForOne, false, a) returns (S.Quote memory qa) {
                try hook.quote(d.poolB, router, zeroForOne, false, size - a) returns (
                    S.Quote memory qb
                ) {
                    if (qa.takerIn + qb.takerIn < best) {
                        best = qa.takerIn + qb.takerIn;
                        (partA, costA, costB) = (a, qa.takerIn, qb.takerIn);
                    }
                } catch {}
            } catch {}
        }
        if (partA == 0) revert NoSplit();
    }

    // The story's two makers, as price factors against the reference over a position z of -10 to
    // +10 dWETH sold. Mirror of SHAPES.deep and SHAPES.tight in demo/curve-workbench/src/core.js,
    // so the page names them the same way.
    function _wideBids() private pure returns (CurveTypes.Segment[] memory s) {
        s = new CurveTypes.Segment[](1);
        s[0] = CurveTypes.Segment(-10e18, 10e18, 0.9991e18, 0.9995e18);
    }

    function _wideAsks() private pure returns (CurveTypes.Segment[] memory s) {
        s = new CurveTypes.Segment[](1);
        s[0] = CurveTypes.Segment(-10e18, 10e18, 1.0005e18, 1.0009e18);
    }

    function _tightBids() private pure returns (CurveTypes.Segment[] memory s) {
        s = new CurveTypes.Segment[](4);
        s[0] = CurveTypes.Segment(-10e18, -4e18, 0.9961e18, 0.9985e18);
        s[1] = CurveTypes.Segment(-4e18, -1e18, 0.9985e18, 0.99955e18);
        s[2] = CurveTypes.Segment(-1e18, 0, 0.99955e18, 0.9997e18);
        s[3] = CurveTypes.Segment(0, 10e18, 0.9997e18, 1.0002e18);
    }

    function _tightAsks() private pure returns (CurveTypes.Segment[] memory s) {
        s = new CurveTypes.Segment[](4);
        s[0] = CurveTypes.Segment(-10e18, 0, 0.9998e18, 1.0003e18);
        s[1] = CurveTypes.Segment(0, 1e18, 1.0003e18, 1.00045e18);
        s[2] = CurveTypes.Segment(1e18, 4e18, 1.00045e18, 1.0015e18);
        s[3] = CurveTypes.Segment(4e18, 10e18, 1.0015e18, 1.0039e18);
    }
}
