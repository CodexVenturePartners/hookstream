// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Demo-only second maker. One owner forwards calls, so a single funded wallet can
/// run two distinct makers (the wallet and this contract) on the same pair.
/// @dev Holds the maker's tokens and is the hook's maker of record for its pool. Not a
/// production wallet: no upgrade, no batching, no signature checks beyond the owner.
contract DemoMakerProxy {
    address public immutable owner;

    error NotOwner();

    constructor(address owner_) {
        owner = owner_;
    }

    function execute(address target, bytes calldata data) external returns (bytes memory result) {
        if (msg.sender != owner) revert NotOwner();
        bool ok;
        (ok, result) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(result, 0x20), mload(result))
            }
        }
    }
}
