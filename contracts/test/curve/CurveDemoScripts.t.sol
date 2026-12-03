// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {HookstreamCurveLens} from "src/HookstreamCurveLens.sol";
import {DemoKit} from "script/curve/DemoKit.sol";
import {DemoMakerProxy} from "script/curve/DemoMakerProxy.sol";
import {DeployHookstreamCurve} from "script/curve/DeployHookstreamCurve.s.sol";
import {SeedTwoMakerDemoPools} from "script/curve/SeedTwoMakerDemoPools.s.sol";
import {SmokeSwapDemoPools} from "script/curve/SmokeSwapDemoPools.s.sol";
import {RefreshDemoQuotes} from "script/curve/RefreshDemoQuotes.s.sol";

/// @notice End-to-end verification of the public demo deployment, two-maker seeding,
/// smoke swaps, quote refresh, and DemoMakerProxy ownership guard.
contract CurveDemoScriptsTest is Test {
    uint256 internal constant TEST_CHAIN_ID = 31337;

    function _deploymentFile() internal view returns (string memory) {
        return string.concat(
            vm.projectRoot(), "/deployments/curve-demo-", vm.toString(block.chainid), ".json"
        );
    }

    function testDeploySeedSmokeSwapAndRefreshEndToEnd() public {
        vm.chainId(TEST_CHAIN_ID);
        string memory path = _deploymentFile();
        string memory prior = vm.exists(path) ? vm.readFile(path) : "";
        if (bytes(prior).length != 0) vm.removeFile(path);

        // 1. Dry-run deploy deploys flag-valid hook, mathEngine, lens, and demo router
        //    without writing a simulated deployment file.
        DeployHookstreamCurve deploy = new DeployHookstreamCurve();
        DemoKit.Deployment memory d = deploy.run();
        assertFalse(vm.exists(path), "dry run must not write deployment json");
        assertEq(uint160(d.hook) & ((1 << 14) - 1), 0x2888, "hook permission flags");
        assertGt(d.mathEngine.code.length, 0, "mathEngine code");
        assertGt(d.lens.code.length, 0, "lens code");
        assertGt(d.router.code.length, 0, "router code");

        _persistDeployment(path, d, false);

        // 2. Seed two makers on one pair from a single wallet (wallet + DemoMakerProxy).
        SeedTwoMakerDemoPools seed = new SeedTwoMakerDemoPools();
        DemoKit.Deployment memory seeded = seed.run();
        assertTrue(seeded.poolA != bytes32(0) && seeded.poolB != bytes32(0), "pools created");
        assertTrue(seeded.poolA != seeded.poolB, "distinct pools");

        // DemoMakerProxy rejects non-owner calls.
        vm.prank(address(0xBEEF));
        vm.expectRevert(DemoMakerProxy.NotOwner.selector);
        DemoMakerProxy(seeded.makerB).execute(seeded.hook, "");

        _persistDeployment(path, seeded, true);

        // 3. Smoke swap executes exact-out buy on Maker A and exact-in sell on Maker B.
        SmokeSwapDemoPools smoke = new SmokeSwapDemoPools();
        smoke.run();
        HookstreamCurveHook hook = HookstreamCurveHook(seeded.hook);
        assertEq(hook.effectiveZ(seeded.poolA), 1e18, "maker A z after 1 base buy");
        assertEq(hook.effectiveZ(seeded.poolB), -1e18, "maker B z after 1 base sell");

        // Lens reads live snapshots cleanly for both pools.
        HookstreamCurveLens.Snapshot memory snapA =
            HookstreamCurveLens(seeded.lens).read(hook, seeded.poolA, seeded.router);
        assertEq(snapA.state.effectiveZ, 1e18);

        // 4. Warp past the 300s ceiling and refresh quotes with Recenter + preset switch.
        vm.warp(block.timestamp + 400);
        vm.setEnv("PRESET_A", "5");
        vm.setEnv("PRESET_B", "3");
        vm.setEnv("RECENTER", "true");
        RefreshDemoQuotes refresh = new RefreshDemoQuotes();
        refresh.run();
        assertEq(hook.effectiveZ(seeded.poolA), 0, "recentered pool A z");
        assertEq(hook.effectiveZ(seeded.poolB), 0, "recentered pool B z");

        if (bytes(prior).length != 0) {
            vm.writeFile(path, prior);
        } else if (vm.exists(path)) {
            vm.removeFile(path);
        }
    }

    function _persistDeployment(string memory path, DemoKit.Deployment memory d, bool withPools)
        private
    {
        string memory k = withPools ? "seeded" : "base_dep";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeAddress(k, "poolManager", d.poolManager);
        vm.serializeAddress(k, "hook", d.hook);
        vm.serializeAddress(k, "mathEngine", d.mathEngine);
        vm.serializeAddress(k, "lens", d.lens);
        string memory json = vm.serializeAddress(k, "router", d.router);
        if (withPools) {
            vm.serializeAddress(k, "base", d.base);
            vm.serializeAddress(k, "quote", d.quote);
            vm.serializeAddress(k, "makerB", d.makerB);
            vm.serializeBytes32(k, "poolA", d.poolA);
            json = vm.serializeBytes32(k, "poolB", d.poolB);
        }
        vm.writeJson(json, path);
    }
}
