// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {PoolManager} from "v4-core/PoolManager.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {HookstreamCurveLens} from "src/HookstreamCurveLens.sol";
import {DemoKit} from "./DemoKit.sol";
import {DemoSplitRouter} from "./DemoSplitRouter.sol";

/// @notice Deploys the shared curve hook at a flag-valid CREATE2 address, plus the lens and
/// the demo router (single swaps, and a split across makers' pools in one transaction).
/// Writes deployments/curve-demo-<chainId>.json.
/// @dev PoolManager: POOL_MANAGER if set; Unichain Sepolia's official v4 PoolManager on
/// chain 1301; a fresh PoolManager on a local Anvil chain (31337). The salted deployment goes
/// through the deterministic deployer at 0x4e59b44847b379578588920cA78FbF26c0B4956C.
contract DeployHookstreamCurve is DemoKit {
    /// Uniswap v4 PoolManager on Unichain Sepolia (docs: v4 deployments, chain 1301).
    address internal constant UNICHAIN_SEPOLIA_POOL_MANAGER =
        0x00B036B58a818B1BC34d502D3fE730Db729e62AC;
    /// beforeInitialize | beforeAddLiquidity | beforeSwap | beforeSwapReturnDelta.
    uint160 internal constant FLAGS = 0x2888;
    uint160 internal constant FLAG_MASK = (1 << 14) - 1;
    uint256 internal constant MAX_SALT_TRIES = 1_000_000;

    error UnsupportedChain(uint256 chainId);
    error ManagerHasNoCode(address manager);
    error SaltNotFound();
    error UnexpectedHookAddress(address expected, address actual);

    function run() external returns (Deployment memory d) {
        address manager = vm.envOr("POOL_MANAGER", address(0));
        if (manager == address(0) && block.chainid == 1301) {
            manager = UNICHAIN_SEPOLIA_POOL_MANAGER;
        }
        if (manager == address(0) && block.chainid != 31337) revert UnsupportedChain(block.chainid);

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        if (manager == address(0)) manager = address(new PoolManager(deployer));
        if (manager.code.length == 0) revert ManagerHasNoCode(manager);

        bytes32 initHash = keccak256(
            abi.encodePacked(type(HookstreamCurveHook).creationCode, abi.encode(manager))
        );
        (bytes32 salt, address predicted) = _mine(initHash);
        HookstreamCurveHook hook = new HookstreamCurveHook{salt: salt}(IPoolManager(manager));
        if (address(hook) != predicted) revert UnexpectedHookAddress(predicted, address(hook));
        HookstreamCurveLens lens = new HookstreamCurveLens();
        DemoSplitRouter router = new DemoSplitRouter(IPoolManager(manager));
        vm.stopBroadcast();

        d.poolManager = manager;
        d.hook = address(hook);
        d.mathEngine = address(hook.mathEngine());
        d.lens = address(lens);
        d.router = address(router);
        _writeDeployment(d);
        console2.log("hook", d.hook);
        console2.log("mathEngine", d.mathEngine);
        console2.log("lens", d.lens);
        console2.log("router", d.router);
        console2.log("salt");
        console2.logBytes32(salt);
    }

    function _mine(bytes32 initHash) internal pure returns (bytes32 salt, address hook) {
        for (uint256 i; i < MAX_SALT_TRIES; ++i) {
            salt = bytes32(i);
            hook = vm.computeCreate2Address(salt, initHash, CREATE2_FACTORY);
            if (uint160(hook) & FLAG_MASK == FLAGS) return (salt, hook);
        }
        revert SaltNotFound();
    }
}
