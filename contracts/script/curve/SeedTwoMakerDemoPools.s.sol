// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {MockERC20Decimals} from "test/mocks/MockERC20Decimals.sol";
import {DemoCurvePresets as P} from "./DemoCurvePresets.sol";
import {DemoMakerProxy} from "./DemoMakerProxy.sol";
import {DemoKit} from "./DemoKit.sol";

/// @notice Seeds two makers on one demo pair from a single wallet.
/// Maker A is the broadcasting wallet. Maker B is a DemoMakerProxy owned by that wallet,
/// with the wallet as its keeper, so one `--account` can seed and refresh both pools.
/// @dev Mock dWETH (18 decimals) and dUSDC (6) with open mint: test tokens only.
contract SeedTwoMakerDemoPools is DemoKit {
    uint128 internal constant BASE_FUNDING = 100e18;
    uint128 internal constant QUOTE_FUNDING = 260_000e6;
    uint256 internal constant TAKER_BASE = 100e18;
    uint256 internal constant TAKER_QUOTE = 300_000e6;

    function run() external returns (Deployment memory d) {
        d = _readDeployment();
        HookstreamCurveHook hook = HookstreamCurveHook(d.hook);
        uint8 presetA = uint8(vm.envOr("PRESET_A", uint256(P.REFERENCE)));
        uint8 presetB = uint8(vm.envOr("PRESET_B", uint256(P.TIGHT)));

        vm.startBroadcast();
        (, address wallet,) = vm.readCallers();
        MockERC20Decimals base = new MockERC20Decimals("Demo Wrapped Ether", "dWETH", 18);
        MockERC20Decimals quote = new MockERC20Decimals("Demo USD Coin", "dUSDC", 6);
        DemoMakerProxy makerB = new DemoMakerProxy(wallet);
        d.base = address(base);
        d.quote = address(quote);
        d.makerB = address(makerB);
        PoolKey memory keyA = _key(d, FEE_A, SPACING_A);
        PoolKey memory keyB = _key(d, FEE_B, SPACING_B);
        bool base0 = Currency.unwrap(keyA.currency0) == d.base;
        uint160 sqrtPrice = _sqrtPrice(base0);
        (uint128 a0, uint128 a1) = base0 ? (BASE_FUNDING, QUOTE_FUNDING) : (QUOTE_FUNDING, BASE_FUNDING);

        // Maker A: the wallet.
        base.mint(wallet, BASE_FUNDING + TAKER_BASE);
        quote.mint(wallet, QUOTE_FUNDING + TAKER_QUOTE);
        base.approve(d.hook, type(uint256).max);
        quote.approve(d.hook, type(uint256).max);
        d.poolA = hook.createPool(keyA, base0, sqrtPrice);
        hook.configureRisk(d.poolA, P.risk());
        hook.fundPool(d.poolA, a0, a1);
        hook.resumePool(d.poolA);
        _publish(hook, d.poolA, presetA, CurveTypes.PositionMode.Recenter, BASE_FUNDING);

        // Maker B: the proxy owns the pool and its inventory; the wallet is its keeper.
        base.mint(d.makerB, BASE_FUNDING);
        quote.mint(d.makerB, QUOTE_FUNDING);
        makerB.execute(d.base, abi.encodeCall(IERC20.approve, (d.hook, type(uint256).max)));
        makerB.execute(d.quote, abi.encodeCall(IERC20.approve, (d.hook, type(uint256).max)));
        d.poolB = abi.decode(
            makerB.execute(d.hook, abi.encodeCall(hook.createPool, (keyB, base0, sqrtPrice))),
            (bytes32)
        );
        makerB.execute(d.hook, abi.encodeCall(hook.configureRisk, (d.poolB, P.risk())));
        makerB.execute(d.hook, abi.encodeCall(hook.fundPool, (d.poolB, a0, a1)));
        makerB.execute(d.hook, abi.encodeCall(hook.setKeeper, (d.poolB, wallet)));
        makerB.execute(d.hook, abi.encodeCall(hook.resumePool, (d.poolB)));
        _publish(hook, d.poolB, presetB, CurveTypes.PositionMode.Recenter, BASE_FUNDING);

        // The wallet also trades through the demo router.
        base.approve(d.router, type(uint256).max);
        quote.approve(d.router, type(uint256).max);
        vm.stopBroadcast();

        _writeDeployment(d);
        console2.log("makerA (wallet)", wallet);
        console2.log("makerB (proxy) ", d.makerB);
        console2.log("dWETH", d.base);
        console2.log("dUSDC", d.quote);
        console2.log("poolA");
        console2.logBytes32(d.poolA);
        console2.log("poolB");
        console2.logBytes32(d.poolB);
    }

    /// @dev Initial pool price at the 2,600 demo reference (base 18, quote 6 decimals).
    function _sqrtPrice(bool base0) internal pure returns (uint160) {
        uint256 ratio = base0
            ? Math.mulDiv(2600e6, uint256(1) << 192, 1e18)
            : Math.mulDiv(1e18, uint256(1) << 192, 2600e6);
        return uint160(Math.sqrt(ratio));
    }
}
