// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {CurveTypes} from "src/libraries/CurveTypes.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {DemoKit} from "./DemoKit.sol";
import {DemoMakerProxy} from "./DemoMakerProxy.sol";
import {DemoOpenKeeper} from "./DemoOpenKeeper.sol";
import {DemoTryItRouter} from "./DemoTryItRouter.sol";

/// @notice Testnet try-it path: deploys the open demo keeper and the try-it router, then
/// names that keeper on both demo pools. Run it from the wallet that is maker A and owns
/// maker B's proxy. After it, anyone can swap against the two demo makers at any time: the
/// swap transaction itself re-arms each maker's last published quote.
/// @dev Both contracts go out with CREATE2 and a fixed salt, so the addresses depend only on
/// this build and the constructor arguments. Naming a keeper invalidates the live quote; the
/// model stays, and the open keeper re-arms it on the next call. Test pools only.
/// Three entry points: `recenter()` first if the pools should start at target, `run()`,
/// and `setKeeper(address)` to put another keeper back.
contract DeployDemoTryIt is DemoKit {
    bytes32 internal constant SALT = keccak256("hookstream.demo.try-it.v1");

    function run() external {
        Deployment memory d = _readDeployment();
        HookstreamCurveHook hook = HookstreamCurveHook(d.hook);
        vm.startBroadcast();
        DemoOpenKeeper keeper = new DemoOpenKeeper{salt: SALT}(hook);
        DemoTryItRouter tryIt =
            new DemoTryItRouter{salt: SALT}(IPoolManager(d.poolManager), keeper);
        _name(hook, d, address(keeper));
        vm.stopBroadcast();
        console2.log("openKeeper", address(keeper));
        console2.log("tryIt", address(tryIt));
    }

    /// @notice Name another keeper on both demo pools, for example to put the previous one
    /// back: `--sig "setKeeper(address)" <keeper>`.
    function setKeeper(address keeper) external {
        Deployment memory d = _readDeployment();
        vm.startBroadcast();
        _name(HookstreamCurveHook(d.hook), d, keeper);
        vm.stopBroadcast();
        console2.log("keeper on both demo pools", keeper);
    }

    /// @notice Put both makers' positions back at target and leave their curves alone:
    /// `--sig "recenter()"`. One `updateReference` each in Recenter mode with the maker's own
    /// controls. Visitors' swaps use up a curve's room in one direction; this gives it back.
    /// @dev RefreshDemoQuotes with RECENTER=true also recentres, but it publishes a preset
    /// shape over whatever the maker had. This does not send a shape at all.
    function recenter() external {
        Deployment memory d = _readDeployment();
        HookstreamCurveHook hook = HookstreamCurveHook(d.hook);
        vm.startBroadcast();
        (, address wallet,) = vm.readCallers();
        _recenter(hook, d.poolA, wallet);
        _recenter(hook, d.poolB, wallet);
        vm.stopBroadcast();
        console2.log("recentred both demo pools; quotes valid until", block.timestamp + hook.getState(d.poolA).risk.maxModelAge);
    }

    /// @dev Straight to the hook when the wallet is the pool's maker, else through the
    /// pool's maker, which must then be a DemoMakerProxy the wallet owns.
    function _recenter(HookstreamCurveHook hook, bytes32 id, address wallet) internal {
        S.State memory s = hook.getState(id);
        S.Envelope memory e;
        e.poolId = id;
        e.nonce = s.nonce + 1;
        e.expectedModelVersion = s.modelVersion;
        e.controlEpoch = s.controlEpoch;
        e.observedAt = uint40(block.timestamp);
        e.validUntil = uint40(block.timestamp + s.risk.maxModelAge);
        e.maxBase = type(uint128).max;
        e.maxQuote = type(uint128).max;
        uint128 target = _baseStock(hook, id); // Recenter at the live base stock: z is zero
        if (wallet == s.maker) {
            hook.updateReference(id, s.controls, target, CurveTypes.PositionMode.Recenter, e);
        } else {
            DemoMakerProxy(s.maker).execute(
                address(hook),
                abi.encodeCall(
                    hook.updateReference,
                    (id, s.controls, target, CurveTypes.PositionMode.Recenter, e)
                )
            );
        }
    }

    /// @dev Maker A is the broadcasting wallet; maker B is the proxy that wallet owns.
    function _name(HookstreamCurveHook hook, Deployment memory d, address keeper) internal {
        hook.setKeeper(d.poolA, keeper);
        DemoMakerProxy(d.makerB)
            .execute(address(hook), abi.encodeCall(hook.setKeeper, (d.poolB, keeper)));
    }
}
