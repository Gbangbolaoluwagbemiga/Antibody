// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title CuratorRegistry
/// @author cripticdev — UHI11, project HK-UHI11-1158
/// @notice Every curated Antibody vault, its track record, and how much capital that record has
///         earned it the right to manage.
///
/// @dev A curator's record here is not written by the curator. Each period, the vault itself
///      measures how far it beat — or trailed — a frozen copy of its own positions, valued from the
///      pools' own fee accounting at the Antibody hook's price record, and reports the result in
///      basis points. Only vaults the factory created from the genuine vault code can report, and
///      each vault can only report about itself.
///
///      The record is kept per vault, not per address. A strategy's history belongs to the strategy:
///      a curator cannot run a toy vault, get lucky, and carry the luck into a large one.
///
///      Capacity follows the record. Every basis point of outperformance on the decayed score adds
///      1% to a vault's base capacity; every basis point of underperformance takes 1% away. The
///      multiplier is held between 0.25x and 10x, and a result counts for half after `DECAY_SCALE`,
///      so a good quarter two years ago stops opening doors.
///
///      The same pattern Antibody uses for a sandwich attacker's memory — earned by behaviour,
///      fading with time, computed by the chain — applied to the people trusted with capital.
contract CuratorRegistry {
    struct Record {
        address curator;
        uint128 baseCapacity; // in the vault's asset
        int128 score; // decayed sum of outperformance, in basis points, as of `updatedAt`
        uint64 updatedAt;
        uint32 periods;
        bool enrolled;
    }

    error OnlyFactory();
    error NotEnrolled();
    error AlreadyEnrolled();

    /// @notice After this long, a reported result counts for half.
    uint256 public constant DECAY_SCALE = 30 days;

    int256 public constant MIN_MULTIPLIER_BPS = 2_500; // 0.25x
    int256 public constant MAX_MULTIPLIER_BPS = 100_000; // 10x

    /// @notice How much one basis point of score moves capacity, in basis points of the base: 1%.
    int256 public constant CAPACITY_PER_SCORE_BPS = 100;

    /// @notice A single period's report is clamped to this many basis points either way, so one
    ///         freak period cannot swing a vault to either bound on its own.
    int256 public constant MAX_REPORT_BPS = 2_000;

    address public immutable factory;

    mapping(address vault => Record) public records;
    address[] private _vaults;

    event Enrolled(address indexed vault, address indexed curator, uint256 baseCapacity);
    event Reported(address indexed vault, int256 excessBps, int256 score, uint256 capacity, uint32 periods);

    constructor() {
        factory = msg.sender;
    }

    function enroll(address vault, address curator, uint128 baseCapacity) external {
        if (msg.sender != factory) revert OnlyFactory();
        if (records[vault].enrolled) revert AlreadyEnrolled();
        records[vault] = Record(curator, baseCapacity, 0, uint64(block.timestamp), 0, true);
        _vaults.push(vault);
        emit Enrolled(vault, curator, baseCapacity);
    }

    /// @notice Called by a vault, about itself, when it closes a fee period.
    function report(int256 excessBps) external {
        Record storage r = records[msg.sender];
        if (!r.enrolled) revert NotEnrolled();

        if (excessBps > MAX_REPORT_BPS) excessBps = MAX_REPORT_BPS;
        if (excessBps < -MAX_REPORT_BPS) excessBps = -MAX_REPORT_BPS;

        int256 score = _decayed(r) + excessBps;
        r.score = int128(score);
        r.updatedAt = uint64(block.timestamp);
        r.periods += 1;
        emit Reported(msg.sender, excessBps, score, capacityOf(msg.sender), r.periods);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Views
    // ─────────────────────────────────────────────────────────────────────────────

    /// @notice The vault's score as of now: every past report, faded by its age.
    function scoreOf(address vault) public view returns (int256) {
        return _decayed(records[vault]);
    }

    /// @notice What the record multiplies the base capacity by, in basis points.
    function multiplierBps(address vault) public view returns (uint256) {
        int256 m = 10_000 + scoreOf(vault) * CAPACITY_PER_SCORE_BPS;
        if (m < MIN_MULTIPLIER_BPS) m = MIN_MULTIPLIER_BPS;
        if (m > MAX_MULTIPLIER_BPS) m = MAX_MULTIPLIER_BPS;
        return uint256(m);
    }

    /// @notice The most this vault may hold, in its asset. Zero for a vault this registry never
    ///         enrolled — the registry vouches for nothing it did not see created.
    function capacityOf(address vault) public view returns (uint256) {
        Record storage r = records[vault];
        if (!r.enrolled) return 0;
        return (uint256(r.baseCapacity) * multiplierBps(vault)) / 10_000;
    }

    function vaultCount() external view returns (uint256) {
        return _vaults.length;
    }

    function vaultAt(uint256 i) external view returns (address) {
        return _vaults[i];
    }

    /// @dev Hyperbolic fade: a result `DECAY_SCALE` old counts half, twice that a third, and so on.
    ///      Chosen over a step function so that no single block is the moment a record expires.
    function _decayed(Record storage r) private view returns (int256) {
        if (r.score == 0) return 0;
        uint256 elapsed = block.timestamp - r.updatedAt;
        return (int256(r.score) * int256(DECAY_SCALE)) / int256(DECAY_SCALE + elapsed);
    }
}
