// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {AeternumVault} from "../../src/AeternumVault.sol";
import {IAeternumVault} from "../../src/interfaces/IAeternumVault.sol";

/**
 * @notice Vault user. Echidna can only call the harness, so every vault call that must come from a
 *         user is forwarded through one of these. The vault then sees `msg.sender == address(actor)`.
 */
contract EchidnaActor {
    address internal immutable controller;

    constructor() payable {
        controller = msg.sender;
    }

    function exec(address target, uint256 value, bytes calldata data) external returns (bool ok) {
        require(msg.sender == controller, "controller only");
        (ok,) = target.call{value: value}(data);
    }

    receive() external payable {}
}

/**
 * @notice Backup / recipient that rejects ETH while `rejecting` is true, so the recovery failure,
 *         retry and abandonment paths are reachable.
 */
contract EchidnaBackup {
    address internal immutable controller;
    bool public rejecting;

    constructor(bool rejecting_) {
        controller = msg.sender;
        rejecting = rejecting_;
    }

    function setRejecting(bool rejecting_) external {
        require(msg.sender == controller, "controller only");
        rejecting = rejecting_;
    }

    receive() external payable {
        require(!rejecting, "rejecting");
    }
}

/**
 * @title  AeternumVaultEchidna
 * @author Ndubuisi Ugwuja
 * @notice Echidna property-based fuzz test suite for AeternumVault — Phase 1.
 *
 * @dev    HOW THIS WORKS
 *         ─────────────────────────────────────────────────────────────────────
 *         Echidna calls `action_*` in random order and checks that every `echidna_*`
 *         returns true after each call.
 *
 *         WHAT MAKES IT REACH THE CONTRACT
 *         ─────────────────────────────────────────────────────────────────────
 *         • USERS: three `EchidnaActor` contracts act as vault users. The harness itself is never a
 *           vault user (as msg.sender it would be a single address, and a lookup of fixed constants
 *           would never match it).
 *         • BACKUPS: three `EchidnaBackup` contracts, one of which starts out rejecting ETH and which
 *           the fuzzer can toggle, so failed recovery, retries and abandonment are reachable.
 *         • TIME: recovery needs MIN_INACTIVITY_PERIOD (180 days) to elapse. Set `maxTimeDelay` in
 *           echidna.config.yml to at least that (e.g. 15552000), otherwise recovery is rarely due.
 *
 *         TWO KINDS OF CHECK
 *         ─────────────────────────────────────────────────────────────────────
 *         • State properties: hold after every call, over the three actors.
 *         • Action checks: an action compares the actor's state before and after its own call and
 *           records a violation flag, which a property then reads. Used for rules about a *call*
 *           (an abandoned wallet's deposit must revert; owner activity must reset the counter;
 *           a recovery pays exactly the vault balance or consumes exactly one attempt).
 *
 *         PROPERTIES
 *         ─────────────────────────────────────────────────────────────────────
 *         1.  Contract ETH balance equals the sum of all actor vault balances (active or abandoned)
 *         2.  The registry holds exactly the active actors, once each
 *         3.  A wallet is never both active and abandoned
 *         4.  Abandoned wallets: not active, not in the registry, counter == MAX, backup blacklisted
 *         5.  Active wallets: counter < MAX, period within [MIN, MAX], backup non-zero and not self
 *         6.  Funds are never orphaned: balance > 0 implies active or abandoned
 *         7.  getTriggerableVaultsBatch returns exactly the wallets where isRecoveryDue is true
 *         8.  A zero-balance wallet is never recovery due
 *         9.  No call that must revert on an abandoned wallet succeeds, and none mutates it
 *         10. Successful owner activity on an active wallet leaves the failed-attempt counter at 0
 *         11. Invalid inputs are always rejected: zero, self or blacklisted backup; period outside
 *             [MIN, MAX] (register and the update functions)
 *         12. cancelRecovery fully unregisters: not active, not abandoned, balance 0, out of the
 *             registry, refund received exactly; an owner can always cancel
 *         13. triggerRecovery outcomes are exact: never reverts; not due changes nothing; a successful
 *             recovery pays exactly the vault balance; a failed one keeps the funds and consumes
 *             exactly one attempt (abandonment at MAX_RECOVERY_ATTEMPTS)
 */
contract AeternumVaultEchidna {
    /// --- STATE ---
    AeternumVault internal vault;
    EchidnaActor[3] internal actors;
    EchidnaBackup[3] internal backups;

    address internal constant SINK = address(0xDEAD);

    uint8 internal immutable MAX_ATTEMPTS;
    uint256 internal immutable MIN_PERIOD;
    uint256 internal immutable MAX_PERIOD;

    /// @dev Violation flags set by the action checks and read by properties 9 and 10.
    bool internal abandonedCallSucceeded;
    bool internal abandonedWalletMutated;
    bool internal counterNotReset;

    /// @dev Violation flags read by properties 11, 12 and 13.
    bool internal invalidInputAccepted;
    bool internal cancelOutcomeWrong;
    bool internal recoveryOutcomeWrong;

    /// --- CONSTRUCTOR ---
    constructor() payable {
        vault = new AeternumVault(180 days, 3650 days, 3);
        MAX_ATTEMPTS = vault.MAX_RECOVERY_ATTEMPTS();
        MIN_PERIOD = vault.MIN_INACTIVITY_PERIOD();
        MAX_PERIOD = vault.MAX_INACTIVITY_PERIOD();

        for (uint256 i = 0; i < 3; i++) {
            actors[i] = new EchidnaActor{value: 100 ether}();
        }
        backups[0] = new EchidnaBackup(false);
        backups[1] = new EchidnaBackup(false);
        backups[2] = new EchidnaBackup(true); // rejects ETH until the fuzzer toggles it
    }

    /// --- HELPERS ---
    function _actor(uint8 seed) internal view returns (EchidnaActor) {
        return actors[seed % 3];
    }

    function _backup(uint8 seed) internal view returns (address) {
        return address(backups[seed % 3]);
    }

    /// @dev Maps a random seed into [min, max] by wrapping. Clamping would send almost every random
    ///      uint256 to `max`, so every deposit would be the maximum and every period the longest.
    function _bound(uint256 value, uint256 min, uint256 max) internal pure returns (uint256) {
        return min + (value % (max - min + 1));
    }

    /// @dev Half of all periods are exactly MIN_INACTIVITY_PERIOD so recovery becomes due within
    ///      a handful of time delays; the rest span the full allowed range.
    function _period(uint256 seed) internal view returns (uint256) {
        return seed % 2 == 0 ? MIN_PERIOD : _bound(seed / 2, MIN_PERIOD, MAX_PERIOD);
    }

    function _cfg(address wallet) internal view returns (IAeternumVault.RecoveryConfig memory) {
        return vault.getRecoveryConfig(wallet);
    }

    function _inRegistry(address wallet) internal view returns (bool) {
        address[] memory wallets = vault.getRegisteredWallets(0, vault.getTotalRegistered());
        for (uint256 i = 0; i < wallets.length; i++) {
            if (wallets[i] == wallet) return true;
        }
        return false;
    }

    /**
     * @dev Checks run after an owner-activity call (deposit, ping, updates, withdrawAll, send).
     *      `mustRevertIfAbandoned` is true for calls that cannot restore monitoring.
     */
    function _checkOwnerCall(
        address actor,
        IAeternumVault.RecoveryConfig memory pre,
        bool ok,
        bool mustRevertIfAbandoned
    ) internal {
        if (!ok) return;
        IAeternumVault.RecoveryConfig memory post = _cfg(actor);

        if (pre.isAbandoned) {
            if (mustRevertIfAbandoned) abandonedCallSucceeded = true;
            // Even the calls that are allowed (withdrawAll, send) must leave the abandoned state alone.
            if (!post.isAbandoned || post.isActive) abandonedWalletMutated = true;
            if (post.backupAddress != pre.backupAddress) abandonedWalletMutated = true;
            if (post.failedRecoveryAttempts != pre.failedRecoveryAttempts) abandonedWalletMutated = true;
            if (post.lastActivity != pre.lastActivity && mustRevertIfAbandoned) abandonedWalletMutated = true;
        }

        if (pre.isActive && post.failedRecoveryAttempts != 0) counterNotReset = true;
    }

    /// --- FUZZED ACTIONS ---

    /// @notice An actor registers with a fuzzed backup, period and initial deposit (0 to 2 ETH).
    function action_register(uint8 actorSeed, uint8 backupSeed, uint256 periodSeed, uint256 valueSeed) external {
        EchidnaActor a = _actor(actorSeed);
        uint256 period = _period(periodSeed);
        uint256 value = valueSeed % 2 ether;
        a.exec(address(vault), value, abi.encodeCall(IAeternumVault.register, (_backup(backupSeed), period)));
    }

    function action_deposit(uint8 actorSeed, uint256 amountSeed) external {
        EchidnaActor a = _actor(actorSeed);
        IAeternumVault.RecoveryConfig memory pre = _cfg(address(a));
        bool ok = a.exec(address(vault), _bound(amountSeed, 1, 5 ether), abi.encodeCall(IAeternumVault.deposit, ()));
        _checkOwnerCall(address(a), pre, ok, true);
    }

    function action_send(uint8 actorSeed, uint256 amountSeed, uint8 recipientSeed) external {
        EchidnaActor a = _actor(actorSeed);
        IAeternumVault.RecoveryConfig memory pre = _cfg(address(a));
        uint256 amount = pre.balance == 0 ? 1 : _bound(amountSeed, 1, pre.balance);
        // Recipient: a sink, another actor, or a backup contract that may reject ETH.
        address to = recipientSeed % 3 == 0
            ? SINK
            : recipientSeed % 3 == 1 ? address(_actor(recipientSeed)) : _backup(recipientSeed);
        bool ok = a.exec(address(vault), 0, abi.encodeCall(IAeternumVault.send, (to, amount)));
        _checkOwnerCall(address(a), pre, ok, false);
    }

    function action_withdrawAll(uint8 actorSeed) external {
        EchidnaActor a = _actor(actorSeed);
        IAeternumVault.RecoveryConfig memory pre = _cfg(address(a));
        bool ok = a.exec(address(vault), 0, abi.encodeCall(IAeternumVault.withdrawAll, ()));
        _checkOwnerCall(address(a), pre, ok, false);
    }

    function action_ping(uint8 actorSeed) external {
        EchidnaActor a = _actor(actorSeed);
        IAeternumVault.RecoveryConfig memory pre = _cfg(address(a));
        bool ok = a.exec(address(vault), 0, abi.encodeCall(IAeternumVault.ping, ()));
        _checkOwnerCall(address(a), pre, ok, true);
    }

    function action_updateBackupAddress(uint8 actorSeed, uint8 backupSeed) external {
        EchidnaActor a = _actor(actorSeed);
        IAeternumVault.RecoveryConfig memory pre = _cfg(address(a));
        bool ok = a.exec(address(vault), 0, abi.encodeCall(IAeternumVault.updateBackupAddress, (_backup(backupSeed))));
        _checkOwnerCall(address(a), pre, ok, true);
    }

    function action_updateInactivityPeriod(uint8 actorSeed, uint256 periodSeed) external {
        EchidnaActor a = _actor(actorSeed);
        IAeternumVault.RecoveryConfig memory pre = _cfg(address(a));
        uint256 period = _period(periodSeed);
        bool ok = a.exec(address(vault), 0, abi.encodeCall(IAeternumVault.updateInactivityPeriod, (period)));
        _checkOwnerCall(address(a), pre, ok, true);
    }

    function action_cancelRecovery(uint8 actorSeed) external {
        EchidnaActor a = _actor(actorSeed);
        address w = address(a);
        IAeternumVault.RecoveryConfig memory pre = _cfg(w);
        uint256 ownerBefore = w.balance;

        bool ok = a.exec(address(vault), 0, abi.encodeCall(IAeternumVault.cancelRecovery, ()));

        // An active or abandoned owner can always exit (the actor accepts ETH).
        if ((pre.isActive || pre.isAbandoned) && !ok) cancelOutcomeWrong = true;
        if (!ok) return;

        IAeternumVault.RecoveryConfig memory post = _cfg(w);
        if (post.isActive || post.isAbandoned || post.balance != 0 || _inRegistry(w)) cancelOutcomeWrong = true;
        if (w.balance != ownerBefore + pre.balance) cancelOutcomeWrong = true;
    }

    /// @notice Permissionless: called by the harness, which is not a vault user.
    function action_triggerRecovery(uint8 actorSeed) external {
        _triggerAndCheck(address(_actor(actorSeed)));
    }

    /// @notice Permissionless keeper (or griefer) triggering the same wallet several times in a row.
    ///         Against a rejecting backup this walks the wallet through retries to abandonment.
    function action_triggerRecoveryBatch(uint8 actorSeed, uint8 times) external {
        address wallet = address(_actor(actorSeed));
        uint256 n = uint256(times) % (uint256(MAX_ATTEMPTS) + 1);
        for (uint256 i = 0; i < n; i++) {
            _triggerAndCheck(wallet);
        }
    }

    /**
     * @dev Calls triggerRecovery and checks the outcome against the state read just before it.
     *
     *      • never reverts (permissionless keeper entry point)
     *      • not due: nothing changes, no retry slot is consumed, nothing is paid
     *      • due and the backup accepts: the backup receives exactly the old vault balance, the vault's
     *        ETH falls by the same amount, and the wallet ends inactive, not abandoned, balance 0
     *      • due and the backup rejects: nothing is paid, the balance is kept, the counter rises by
     *        exactly 1, and the wallet is abandoned (out of the registry, backup blacklisted) if that
     *        reaches MAX_RECOVERY_ATTEMPTS, otherwise still active and in the registry
     *
     *      The counter is deliberately not checked on success: the contract increments it before the
     *      transfer and does not undo that when the transfer succeeds, so a recovered wallet shows
     *      failedRecoveryAttempts == previous + 1. register() resets it.
     */
    function _triggerAndCheck(address wallet) internal {
        IAeternumVault.RecoveryConfig memory pre = _cfg(wallet);
        bool wasDue = vault.isRecoveryDue(wallet);
        address backup = pre.backupAddress;
        uint256 backupBefore = backup.balance;
        uint256 vaultBefore = address(vault).balance;

        try vault.triggerRecovery(wallet) {}
        catch {
            recoveryOutcomeWrong = true; // triggerRecovery never reverts
            return;
        }

        IAeternumVault.RecoveryConfig memory post = _cfg(wallet);
        if (backup.balance < backupBefore) {
            recoveryOutcomeWrong = true;
            return;
        }
        uint256 paid = backup.balance - backupBefore;

        if (!wasDue) {
            if (
                paid != 0 || address(vault).balance != vaultBefore || post.balance != pre.balance
                    || post.isActive != pre.isActive || post.isAbandoned != pre.isAbandoned
                    || post.failedRecoveryAttempts != pre.failedRecoveryAttempts
            ) recoveryOutcomeWrong = true;
            return;
        }

        if (paid != 0) {
            // Recovered: exactly the vault balance moved to the backup.
            if (
                paid != pre.balance || address(vault).balance + pre.balance != vaultBefore || post.balance != 0
                    || post.isActive || post.isAbandoned || _inRegistry(wallet)
            ) recoveryOutcomeWrong = true;
            return;
        }

        // The backup rejected: funds kept, exactly one attempt consumed.
        uint256 expectedAttempts = uint256(pre.failedRecoveryAttempts) + 1;
        if (
            address(vault).balance != vaultBefore || post.balance != pre.balance
                || uint256(post.failedRecoveryAttempts) != expectedAttempts
        ) {
            recoveryOutcomeWrong = true;
            return;
        }
        if (expectedAttempts >= MAX_ATTEMPTS) {
            if (!post.isAbandoned || post.isActive || _inRegistry(wallet) || !vault.isBackupAbandoned(backup)) {
                recoveryOutcomeWrong = true;
            }
        } else if (post.isAbandoned || !post.isActive || !_inRegistry(wallet)) {
            recoveryOutcomeWrong = true;
        }
    }

    /// @dev A backup the vault must reject: zero, the actor itself, or one it has blacklisted.
    ///      `found` is false when a blacklisted backup was asked for but none exists yet.
    function _invalidBackup(address actor, uint8 kind, uint8 seed) internal view returns (bool found, address bad) {
        if (kind % 3 == 0) return (true, address(0));
        if (kind % 3 == 1) return (true, actor);
        for (uint256 i = 0; i < 3; i++) {
            address b = address(backups[(uint256(seed) + i) % 3]);
            if (vault.isBackupAbandoned(b)) return (true, b);
        }
        return (false, address(0));
    }

    /// @notice register / updateBackupAddress with a backup the vault must reject.
    function action_invalidBackup(uint8 actorSeed, uint8 kind, uint8 seed, bool viaRegister) external {
        EchidnaActor a = _actor(actorSeed);
        (bool found, address bad) = _invalidBackup(address(a), kind, seed);
        if (!found) return;

        bytes memory data = viaRegister
            ? abi.encodeCall(IAeternumVault.register, (bad, MIN_PERIOD))
            : abi.encodeCall(IAeternumVault.updateBackupAddress, (bad));
        if (a.exec(address(vault), 0, data)) invalidInputAccepted = true;
    }

    /// @notice register / updateInactivityPeriod with a period just outside [MIN, MAX].
    function action_invalidPeriod(uint8 actorSeed, uint8 kind, bool viaRegister) external {
        EchidnaActor a = _actor(actorSeed);
        uint256 bad = kind % 2 == 0 ? MIN_PERIOD - 1 : MAX_PERIOD + 1;

        bytes memory data = viaRegister
            ? abi.encodeCall(IAeternumVault.register, (_backup(kind), bad))
            : abi.encodeCall(IAeternumVault.updateInactivityPeriod, (bad));
        if (a.exec(address(vault), 0, data)) invalidInputAccepted = true;
    }

    /// @notice Flip a backup between accepting and rejecting ETH.
    function action_toggleBackup(uint8 backupSeed, bool rejecting) external {
        backups[backupSeed % 3].setRejecting(rejecting);
    }

    /// --- ECHIDNA PROPERTIES ---

    /// @notice PROPERTY 1: contract ETH == sum of every actor's vault balance, abandoned wallets included.
    /// @dev    Nothing else can fund the vault (receive() reverts, the harness never self-destructs into it),
    ///         so equality holds. A violation is lost or stuck funds, or double-counting.
    function echidna_contractBalanceEqualsSumOfVaultBalances() external view returns (bool) {
        uint256 sum = 0;
        for (uint256 i = 0; i < 3; i++) {
            sum += _cfg(address(actors[i])).balance;
        }
        return address(vault).balance == sum;
    }

    /// @notice PROPERTY 2: the registry holds exactly the active actors, once each.
    /// @dev    Counting active actors independently of the registry makes this a real cross-check
    ///         (comparing getTotalRegistered() with the length of the same array cannot fail).
    function echidna_registryMatchesActiveWallets() external view returns (bool) {
        uint256 activeCount = 0;
        for (uint256 i = 0; i < 3; i++) {
            address w = address(actors[i]);
            bool active = _cfg(w).isActive;
            if (active) {
                activeCount++;
                if (!_inRegistry(w)) return false;
            }
        }
        return vault.getTotalRegistered() == activeCount;
    }

    /// @notice PROPERTY 3: a wallet is never both active and abandoned.
    function echidna_activeAndAbandonedAreMutuallyExclusive() external view returns (bool) {
        for (uint256 i = 0; i < 3; i++) {
            IAeternumVault.RecoveryConfig memory c = _cfg(address(actors[i]));
            if (c.isActive && c.isAbandoned) return false;
        }
        return true;
    }

    /// @notice PROPERTY 4: an abandoned wallet is out of monitoring and keeps its final state.
    function echidna_abandonedWalletsAreConsistent() external view returns (bool) {
        for (uint256 i = 0; i < 3; i++) {
            address w = address(actors[i]);
            IAeternumVault.RecoveryConfig memory c = _cfg(w);
            if (!c.isAbandoned) continue;
            if (c.isActive) return false;
            if (_inRegistry(w)) return false;
            if (c.failedRecoveryAttempts != MAX_ATTEMPTS) return false;
            if (!vault.isBackupAbandoned(c.backupAddress)) return false;
        }
        return true;
    }

    /// @notice PROPERTY 5: active wallets are well formed.
    function echidna_activeWalletsAreWellFormed() external view returns (bool) {
        for (uint256 i = 0; i < 3; i++) {
            address w = address(actors[i]);
            IAeternumVault.RecoveryConfig memory c = _cfg(w);
            if (!c.isActive) continue;
            if (c.failedRecoveryAttempts >= MAX_ATTEMPTS) return false;
            if (c.inactivityPeriod < MIN_PERIOD || c.inactivityPeriod > MAX_PERIOD) return false;
            if (c.backupAddress == address(0) || c.backupAddress == w) return false;
        }
        return true;
    }

    /// @notice PROPERTY 6: funds are never orphaned. A wallet holding ETH can always reach it
    ///         (onlyRegistered admits active and abandoned wallets).
    function echidna_fundsAreNeverOrphaned() external view returns (bool) {
        for (uint256 i = 0; i < 3; i++) {
            IAeternumVault.RecoveryConfig memory c = _cfg(address(actors[i]));
            if (c.balance > 0 && !c.isActive && !c.isAbandoned) return false;
        }
        return true;
    }

    /// @notice PROPERTY 7: getTriggerableVaultsBatch returns exactly the wallets that isRecoveryDue accepts.
    /// @dev    Both directions: nothing returned that is not due, and nothing due that is missing.
    function echidna_batchMatchesIsRecoveryDue() external view returns (bool) {
        uint256 total = vault.getTotalRegistered();
        address[] memory batch = vault.getTriggerableVaultsBatch(0, total);

        for (uint256 i = 0; i < batch.length; i++) {
            if (!vault.isRecoveryDue(batch[i])) return false;
        }
        for (uint256 i = 0; i < 3; i++) {
            address w = address(actors[i]);
            bool inBatch = false;
            for (uint256 j = 0; j < batch.length; j++) {
                if (batch[j] == w) inBatch = true;
            }
            if (vault.isRecoveryDue(w) != inBatch) return false;
        }
        return true;
    }

    /// @notice PROPERTY 8: a zero-balance wallet is never recovery due.
    function echidna_zeroBalanceNeverRecoveryDue() external view returns (bool) {
        for (uint256 i = 0; i < 3; i++) {
            address w = address(actors[i]);
            if (_cfg(w).balance == 0 && vault.isRecoveryDue(w)) return false;
        }
        return true;
    }

    /// @notice PROPERTY 9: deposit, ping and config updates revert on an abandoned wallet, and no call mutates it.
    function echidna_abandonedWalletsAreNeverOperated() external view returns (bool) {
        return !abandonedCallSucceeded && !abandonedWalletMutated;
    }

    /// @notice PROPERTY 10: successful owner activity on an active wallet leaves the failed-attempt counter at 0.
    function echidna_ownerActivityResetsFailedAttempts() external view returns (bool) {
        return !counterNotReset;
    }

    /// @notice PROPERTY 11: zero, self and blacklisted backups and out-of-range periods are always rejected.
    function echidna_invalidInputsAlwaysRejected() external view returns (bool) {
        return !invalidInputAccepted;
    }

    /// @notice PROPERTY 12: cancelRecovery fully unregisters the wallet (abandoned flag included) and
    ///         refunds exactly the vault balance; an active or abandoned owner can always cancel.
    function echidna_cancelRecoveryFullyUnregisters() external view returns (bool) {
        return !cancelOutcomeWrong;
    }

    /// @notice PROPERTY 13: triggerRecovery outcomes are exact (see `_triggerAndCheck`).
    function echidna_recoveryOutcomesAreExact() external view returns (bool) {
        return !recoveryOutcomeWrong;
    }

    /// @dev Lets the contract receive ETH.
    receive() external payable {}
}
