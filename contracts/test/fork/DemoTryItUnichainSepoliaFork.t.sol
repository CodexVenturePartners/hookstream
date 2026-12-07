// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {DemoMakerProxy} from "script/curve/DemoMakerProxy.sol";
import {DemoOpenKeeper} from "script/curve/DemoOpenKeeper.sol";
import {DemoSplitRouter} from "script/curve/DemoSplitRouter.sol";
import {DemoTryItRouter} from "script/curve/DemoTryItRouter.sol";

/// @dev The try-it path against the hook and the two demo pools as they are deployed on
/// Unichain Sepolia. Needs UNICHAIN_SEPOLIA_RPC_URL (https://sepolia.unichain.org works);
/// without it every test returns at once. Not part of the offline run.
contract DemoTryItUnichainSepoliaForkTest is Test {
    address internal constant HOOK = 0x558569fA71c8a176B2E364F3A19e8064CDDe6888;
    address internal constant MANAGER = 0x00B036B58a818B1BC34d502D3fE730Db729e62AC;
    bytes32 internal constant POOL_A =
        0xc46321c4d34757e5db4ebd3f8795194f52cf448e72765465580359c0016a417d;
    bytes32 internal constant POOL_B =
        0xa5ac4eca8011480d485c79cdc254ab173a00b38db03af91dfb6e6626bb002c49;

    HookstreamCurveHook internal hook;
    DemoOpenKeeper internal keeper;
    DemoTryItRouter internal demo;
    IERC20 internal base;
    IERC20 internal quoteToken;
    address internal visitor = address(0x51515151);
    bool internal forkEnabled;

    function setUp() public {
        string memory rpc = vm.envOr("UNICHAIN_SEPOLIA_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 1301);
        hook = HookstreamCurveHook(HOOK);
        keeper = new DemoOpenKeeper(hook);
        demo = new DemoTryItRouter(IPoolManager(MANAGER), keeper);
        S.State memory a = hook.getState(POOL_A);
        S.State memory b = hook.getState(POOL_B);
        base = IERC20(Currency.unwrap(a.baseIsCurrency0 ? a.key.currency0 : a.key.currency1));
        quoteToken =
            IERC20(Currency.unwrap(a.baseIsCurrency0 ? a.key.currency1 : a.key.currency0));
        // The two real sends, as the makers make them: A is a wallet, B is the demo proxy
        // that the same wallet owns.
        vm.prank(a.maker);
        hook.setKeeper(POOL_A, address(keeper));
        DemoMakerProxy proxy = DemoMakerProxy(b.maker);
        vm.prank(proxy.owner());
        proxy.execute(HOOK, abi.encodeCall(hook.setKeeper, (POOL_B, address(keeper))));
        forkEnabled = true;
    }

    /// Everything a maker set, without the position (fills move that).
    function _published(bytes32 id) internal view returns (bytes32) {
        (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks) = hook.getModel(id);
        S.State memory s = hook.getState(id);
        return keccak256(abi.encode(s.controls, bids, asks, s.modelVersion, s.risk, s.maker));
    }

    function _parts(uint128 a, uint128 b) internal view returns (DemoSplitRouter.Part[] memory p) {
        p = new DemoSplitRouter.Part[](2);
        p[0] = DemoSplitRouter.Part(hook.poolKey(POOL_A), a, 0);
        p[1] = DemoSplitRouter.Part(hook.poolKey(POOL_B), b, 0);
    }

    function _preview(DemoSplitRouter.Part[] memory p, bool direction, bool exact)
        internal
        returns (uint256[] memory quoted)
    {
        uint256 snap = vm.snapshotState();
        quoted = demo.preview(p, direction, exact);
        vm.revertToState(snap);
    }

    function testAFreshAddressBuysThenSellsOnTheDeployedPoolsOneCallEach() public {
        if (!forkEnabled) return;
        vm.warp(block.timestamp + 1 hours); // long past any quote's 300 s
        bool baseIs0 = hook.getState(POOL_A).baseIsCurrency0;
        vm.expectRevert(HookstreamCurveHook.StaleModel.selector);
        hook.quote(POOL_A, address(demo), !baseIs0, false, 1e17);
        assertEq(base.balanceOf(visitor) + quoteToken.balanceOf(visitor), 0);
        bytes32 a0 = _published(POOL_A);
        bytes32 b0 = _published(POOL_B);
        uint64[2] memory nonces = [hook.getState(POOL_A).nonce, hook.getState(POOL_B).nonce];

        // Buy 1 WETH: 0.25 from maker A, 0.75 from maker B (exact output).
        DemoSplitRouter.Part[] memory p = _parts(0.25e18, 0.75e18);
        uint256[] memory quoted = _preview(p, !baseIs0, false);
        p[0].limit = uint128(quoted[0]);
        p[1].limit = uint128(quoted[1]);
        vm.prank(visitor);
        (uint256 paid, uint256 received) = demo.tryIt(p, !baseIs0, false);
        assertEq(received, 1e18);
        assertEq(paid, quoted[0] + quoted[1]);
        assertEq(base.balanceOf(visitor), 1e18);
        assertEq(quoteToken.balanceOf(visitor), 0);
        assertEq(hook.getState(POOL_A).nonce, nonces[0] + 1, "re-armed once");
        assertEq(hook.getState(POOL_B).nonce, nonces[1] + 1, "re-armed once");
        // Roughly the demo's 2,600 USDC per WETH: the makers' own prices, not a new one.
        assertGt(paid, 2_500e6);
        assertLt(paid, 2_700e6);

        // Sell 2 WETH a minute later (exact input): no second re-arm inside the quote's life.
        vm.warp(block.timestamp + 60);
        p = _parts(1.5e18, 0.5e18);
        quoted = _preview(p, baseIs0, true);
        p[0].limit = uint128(quoted[0]);
        p[1].limit = uint128(quoted[1]);
        vm.prank(visitor);
        (paid, received) = demo.tryIt(p, baseIs0, true);
        assertEq(paid, 2e18);
        assertEq(received, quoted[0] + quoted[1]);
        assertEq(quoteToken.balanceOf(visitor), received);
        assertEq(base.balanceOf(visitor), 1e18, "the WETH sold was minted, not taken");
        assertEq(hook.getState(POOL_A).nonce, nonces[0] + 1);
        assertEq(hook.getState(POOL_B).nonce, nonces[1] + 1);

        // The open keeper changed nothing the makers published.
        assertEq(_published(POOL_A), a0);
        assertEq(_published(POOL_B), b0);
        assertFalse(keeper.refresh(POOL_A));
    }

    /// The makers stay in charge: either can take the keeper away or stop the pool.
    function testTheMakerCanTakeTheKeeperAwayAgain() public {
        if (!forkEnabled) return;
        address makerA = hook.getState(POOL_A).maker;
        vm.prank(makerA);
        hook.setKeeper(POOL_A, address(0xdead));
        vm.expectRevert(HookstreamCurveHook.Unauthorized.selector);
        keeper.refresh(POOL_A);
    }
}
