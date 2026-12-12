// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

/**
 * @title  ToggleableReceiver
 * @notice Backup address that rejects ETH while `rejecting` is true and accepts it otherwise.
 *         Models a contract wallet that is only temporarily unable to receive ETH
 *         (e.g. mid-upgrade or paused).
 */
contract ToggleableReceiver {
    bool public rejecting;

    function setRejecting(bool rejecting_) external {
        rejecting = rejecting_;
    }

    receive() external payable {
        require(!rejecting, "ToggleableReceiver: rejecting");
    }
}
