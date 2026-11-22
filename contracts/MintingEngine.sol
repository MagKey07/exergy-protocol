// SPDX-License-Identifier: BUSL-1.1
// WARNING: MVP testnet implementation. Production deployment requires security audit by OpenZeppelin or Trail of Bits.
pragma solidity ^0.8.24;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";

import {IMintingEngine} from "./interfaces/IMintingEngine.sol";
import {IXRGYToken} from "./interfaces/IXRGYToken.sol";
import {ISettlement} from "./interfaces/ISettlement.sol";

/**
 * @title MintingEngine
 * @author Exergy Protocol
 * @notice Core minting + halving + epoch + floating index logic.
 *
 * @dev READ CORE_THESIS.md BEFORE EDITING.
 *
 * Mint formula (per Technical_Blueprint §5, growth rule 20.10.2026):
 *   mintKwh          = min(kwhAmount, max(0, chargeNow - highestChargeEver))
 *   tokensMinted_wei = mintKwh * RATE_BASE_WEI / (2 ** era)
 *   where RATE_BASE_WEI = 1e18 (era 0 = 1 token / kWh).
 *   Only energy that grows the stock mints; recharging to a level already reached
 *   mints nothing (daily cycling is paid by settlement, not by issuance).
 *
 * Halving rule (per spec §5):
 *   Era advances when totalSupply >= halvingThreshold * (era + 1).
 *   halvingThreshold = 1_000_000 * 1e18 (1M tokens) by default.
 *   The threshold is checked AFTER each successful mint; if multiple thresholds
 *   are crossed in a single mint, the era advances multiple times. Any tokens
 *   that would be minted at the *new* (post-halving) rate within the same call
 *   are NOT recomputed — to keep the per-call mint deterministic and gas-bounded
 *   we credit the full pre-halving rate for this kWh batch and emit a
 *   HalvingTriggered event so off-chain observers can reconcile.
 *
 * Epoch:
 *   epoch = (block.timestamp - genesisTimestamp) / EPOCH_DURATION
 *   EPOCH_DURATION = 24 hours.
 *   Per-epoch aggregates roll automatically; sealing is optional (admin) and
 *   exists so an off-chain merkle commitment can be published.
 *
 * Floating index (per spec §2.2):
 *   floatingIndex = totalVerifiedEnergyInStorage * 1e18 / totalSupply
 *   When totalSupply == 0 → returns 0 (defensive).
 *
 * NO BURN: when energy is consumed, Settlement calls recordEnergyConsumption
 * to subtract from totalVerifiedEnergyInStorage. Token supply only moves up.
 */
contract MintingEngine is
    IMintingEngine,
    Initializable,
    UUPSUpgradeable,
    AccessControlUpgradeable,
    PausableUpgradeable,
    ReentrancyGuardUpgradeable
{
    // ---------------------------------------------------------------------
    // Roles
    // ---------------------------------------------------------------------

    /// @notice Address allowed to upgrade the implementation.
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");
    /// @notice Address allowed to flip pause state.
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    /// @notice Address allowed to seal epochs / set merkle roots.
    bytes32 public constant EPOCH_SEALER_ROLE = keccak256("EPOCH_SEALER_ROLE");
    /// @notice Testnet-only role for poking epoch state (see TestHooks).
    bytes32 public constant TEST_HOOK_ROLE = keccak256("TEST_HOOK_ROLE");

    // ---------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------

    /// @notice 1 token (18-decimal wei) per kWh at era 0.
    uint256 public constant RATE_BASE_WEI = 1e18;

    /// @notice Epoch length: 24h.
    uint256 public constant EPOCH_DURATION = 1 days;

    /// @notice Hard ceiling on era to avoid pathological infinite halving loops.
    uint256 public constant MAX_ERA = 64;

    /**
     * @notice Per-epoch ceiling on cycle deltas accepted from a single device.
     * @dev THIS IS THE PROOF-OF-WEAR FLOOR. See Technical_Blueprint §5.6 + CORE_THESIS:
     *      Proof-of-Wear is the native Sybil resistance that distinguishes Exergy from
     *      PoW (electricity cost, recoverable) and PoS (capital lockup cost, recoverable).
     *      Cycling a battery costs ~$0.10/kWh in irreversible hardware degradation —
     *      Bitcoin spends electricity, we spend the asset. That is only true if the
     *      contract REJECTS impossible cycle counts. Otherwise an attacker simulates
     *      cycles for free and the entire Sybil-resistance story collapses.
     *
     *      Number rationale: NREL residential lithium-ion data shows ~1 full equivalent
     *      cycle per day under normal solar+load duty. EPOCH_DURATION = 24h. We accept
     *      up to 2 cycles per epoch — one realistic full-cycle plus a margin for partial
     *      cycles, clock skew, and unusual but legitimate dispatch days.
     *
     *      Autonomous by design: there is NO setter for this value. Not by admin, not
     *      by governance. CORE_THESIS §5.5 ("no human reviews, no subjective decisions")
     *      and the CONCEPT_AUDIT D-7 fix both bind this constant to the code.
     */
    uint256 public constant MAX_CYCLES_PER_EPOCH = 2;

    /// @notice Basis-point denominator for the mint shares below.
    uint256 private constant FEE_BPS_DENOMINATOR = 10_000;

    /**
     * @notice Split of every mint (protocol constitution — constants, no setter).
     * @dev Of every newly minted note: Key Energy treasury 10% for the first
     *      EARLY_SHARE_PERIOD after `mintShareStart`, 5% after; the network's
     *      insurance reserve 1%; the rest to the community (VPP) that stored the
     *      energy. Recipient addresses are Settlement.feeRecipients().treasury and
     *      .insurance. Total supply is unchanged: the shares are part of the mint.
     */
    uint256 public constant KEY_SHARE_EARLY_BPS = 1_000; // 10%
    uint256 public constant KEY_SHARE_LATE_BPS = 500; // 5%
    uint256 public constant RESERVE_SHARE_BPS = 100; // 1%
    uint256 public constant EARLY_SHARE_PERIOD = 4 * 365 days;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    IXRGYToken public token;
    address public oracleRouter;
    ISettlement public settlement;

    /// @notice Halving threshold in 18-decimal wei. Default 1_000_000 * 1e18.
    uint256 public halvingThreshold;

    /// @notice Current era (0, 1, 2, …). Updated lazily as totalSupply crosses thresholds.
    uint256 public override currentEra;

    /// @notice kWh currently held in protocol-tracked battery storage.
    uint256 public override totalVerifiedEnergyInStorage;

    /// @notice Cumulative mint counter (mirrors token.totalSupply, kept locally for invariants).
    uint256 public override totalTokensMinted;

    /// @notice Genesis timestamp anchoring epoch 0.
    uint256 public genesisTimestamp;

    /// @notice Per-epoch aggregate state.
    mapping(uint256 => EpochData) private _epochs;

    /**
     * @notice Per-device Proof-of-Wear state.
     * @dev Lazily initialized on a device's first successful packet — see
     *      `_validateAndUpdateProofOfWear`. Once initialized, stores the device's
     *      monotonic cycle counter, the epoch the last accepted packet was minted in,
     *      and the device's storage capacity. Capacity may grow (re-attestation of a
     *      hardware expansion) but never shrink.
     */
    mapping(bytes32 => DeviceCycleState) private _deviceCycleState;

    /// @notice Start of the mint-share schedule (the mainnet launch). Set once; 0 = not set,
    ///         in which case the early share applies.
    uint64 public mintShareStart;

    /// @notice Highest charge (kWh, 18-dec) each device has ever reported. Notes are minted
    ///         only for charge ABOVE this mark: energy that grew the stock. Recharging a
    ///         battery back to a level it already reached mints nothing — daily cycling is
    ///         paid by the market (settlement), not by issuance (decided 20.10.2026).
    mapping(bytes32 => uint256) private _deviceMaxHeld;

    /// @notice Since 12.11.2026 `_deviceMaxHeld` is the level up to which a device's charge is
    ///         covered (by its own notes, by energy from members, or by its charge on connection),
    ///         not simply its highest reading. True once a device is on this rule; older devices
    ///         are moved onto it at their next packet.
    mapping(bytes32 => bool) private _peakTracked;

    /// @notice Part of a device's mark that is still its unmeasured charge on connection (Mag 22.11.2026).
    ///         That charge never mints. But once the battery discharges below it, the owner has used that
    ///         energy, and a measured recharge is new energy: so this part falls with the charge and never
    ///         rises again. The rest of the mark (energy covered by notes or from members) never falls.
    ///         Over its life a battery mints its capacity minus the lowest charge it held after connection.
    mapping(bytes32 => uint256) private _initialUncovered;

    /// @dev Reserved storage gap for upgradeable layout safety.
    /// @dev DECREMENTED 40 → 39 for `_deviceCycleState`, 39 → 38 for `mintShareStart`,
    ///      38 → 37 for `_deviceMaxHeld`, 37 → 36 for `_peakTracked`, 36 → 35 for `_initialUncovered`.
    uint256[35] private __gap;

    // ---------------------------------------------------------------------
    // Initializer
    // ---------------------------------------------------------------------

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @param token_ Deployed XRGYToken address.
     * @param admin Initial holder of DEFAULT_ADMIN_ROLE / UPGRADER_ROLE.
     * @param halvingThresholdTokens Halving threshold in WHOLE tokens (e.g. 1_000_000 → 1M).
     */
    function initialize(
        address token_,
        address admin,
        uint256 halvingThresholdTokens
    ) external initializer {
        if (token_ == address(0) || admin == address(0)) revert ZeroAddress();

        __UUPSUpgradeable_init();
        __AccessControl_init();
        __Pausable_init();
        __ReentrancyGuard_init();

        token = IXRGYToken(token_);
        halvingThreshold = halvingThresholdTokens * 1e18;
        genesisTimestamp = block.timestamp;

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);
        _grantRole(PAUSER_ROLE, admin);
        _grantRole(EPOCH_SEALER_ROLE, admin);
        _grantRole(TEST_HOOK_ROLE, admin);
    }

    // ---------------------------------------------------------------------
    // Wiring (one-shot setters; idempotent guard)
    // ---------------------------------------------------------------------

    /**
     * @notice Bind the OracleRouter that may submit verified energy to this engine.
     * @dev One-shot.
     */
    function setOracleRouter(address router) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (router == address(0)) revert ZeroAddress();
        if (oracleRouter != address(0)) revert AlreadySet();
        oracleRouter = router;
        emit OracleRouterSet(router);
    }

    /**
     * @notice Bind the Settlement contract that may collect minting fees / report consumption.
     * @dev One-shot.
     */
    function setSettlement(address settlement_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (settlement_ == address(0)) revert ZeroAddress();
        if (address(settlement) != address(0)) revert AlreadySet();
        settlement = ISettlement(settlement_);
        emit SettlementSet(settlement_);
    }

    // ---------------------------------------------------------------------
    // Mint flow (called by OracleRouter only)
    // ---------------------------------------------------------------------

    /// @inheritdoc IMintingEngine
    function commitVerifiedEnergy(
        bytes32 deviceId,
        address vppAddress,
        uint256 kwhAmount,
        uint32 cumulativeCycles,
        uint256 storageCapacity,
        uint8 chargeLevelPercent
    ) external override whenNotPaused nonReentrant returns (uint256 tokensMinted) {
        return _commit(deviceId, vppAddress, kwhAmount, 0, cumulativeCycles, storageCapacity, chargeLevelPercent, false);
    }

    /// @inheritdoc IMintingEngine
    function commitVerifiedEnergyWithOrigin(
        bytes32 deviceId,
        address vppAddress,
        uint256 kwhAmount,
        uint256 kwhNotMinting,
        uint32 cumulativeCycles,
        uint256 storageCapacity,
        uint8 chargeLevelPercent,
        bool communityTooSmall
    ) external override whenNotPaused nonReentrant returns (uint256 tokensMinted) {
        return _commit(deviceId, vppAddress, kwhAmount, kwhNotMinting, cumulativeCycles, storageCapacity, chargeLevelPercent, communityTooSmall);
    }

    function _commit(
        bytes32 deviceId,
        address vppAddress,
        uint256 kwhAmount,
        uint256 kwhNotMinting,
        uint32 cumulativeCycles,
        uint256 storageCapacity,
        uint8 chargeLevelPercent,
        bool communityTooSmall
    ) private returns (uint256 tokensMinted) {
        if (msg.sender != oracleRouter) revert NotOracleRouter();
        if (vppAddress == address(0)) revert ZeroAddress();

        uint256 epoch = currentEpoch();
        // Read before Proof-of-Wear marks the device as seen.
        bool firstPacket = !_deviceCycleState[deviceId].initialized;

        // -------- PROOF-OF-WEAR ENFORCEMENT (Blueprint §5.6) --------
        // CORE_THESIS: this is the native Sybil resistance — the on-chain check that
        // turns "device cycled an impossible amount" into a hard revert. Runs BEFORE
        // any state mutation so a rejected packet leaves no trace except the
        // AnomalyRejected event already emitted inside the helper.
        _validateAndUpdateProofOfWear(
            deviceId,
            vppAddress,
            kwhAmount,
            cumulativeCycles,
            storageCapacity,
            epoch
        );

        // -------- STATE-OF-CHARGE REPORT (no new energy) --------
        // A battery that only discharged since its last packet has nothing to mint, but
        // its lower charge must still reach the pool — otherwise the floating index stays
        // overstated until the device next charges. Such a packet may only keep or LOWER
        // the reported charge: raising it without new energy would lift the index with
        // nothing stored behind it.
        if (kwhAmount == 0) {
            if (chargeLevelPercent > 100) revert InvalidChargeLevel(chargeLevelPercent);
            uint256 attestedHeld = (storageCapacity * uint256(chargeLevelPercent)) / 100;
            uint256 previouslyHeld = _deviceCycleState[deviceId].lastReportedEnergy;
            // One exception: the very first packet of a newly connected battery may bring
            // the charge it already holds into the stock — without minting. Notes come only
            // from new charging; the existing charge simply joins the backing.
            bool initialCharge = firstPacket && previouslyHeld == 0 && attestedHeld > 0;
            if (attestedHeld > previouslyHeld && !initialCharge) revert ChargeRiseWithoutEnergy(previouslyHeld, attestedHeld);
            _syncDeviceStoredEnergy(deviceId, storageCapacity, chargeLevelPercent);
            // Only the charge held on connection sets the mark here. A later report that keeps
            // or lowers the charge must not lift it: the mark counts covered charge, not readings.
            if (initialCharge && attestedHeld > _deviceMaxHeld[deviceId]) {
                _initialUncovered[deviceId] += attestedHeld - _deviceMaxHeld[deviceId];
                _deviceMaxHeld[deviceId] = attestedHeld;
            } else {
                _lowerInitialCharge(deviceId, attestedHeld);
            }
            if (firstPacket) _peakTracked[deviceId] = true;
            if (initialCharge) emit InitialChargeRegistered(deviceId, vppAddress, attestedHeld, totalVerifiedEnergyInStorage);
            else emit StateOfChargeReported(deviceId, vppAddress, attestedHeld, totalVerifiedEnergyInStorage);
            return 0;
        }

        // -------- MINT ONLY FOR GROWTH OF THE STOCK (decided 20.10.2026) --------
        // Notes are minted only for the part of this charge that lifts the device above
        // the highest charge it has ever held. Recharging back to a level already reached
        // adds nothing to the stock, so it mints nothing: otherwise notes would multiply
        // with every daily cycle while the stock stays the same, and the energy behind
        // every note would fall. Never more than the new energy in this packet.
        if (chargeLevelPercent > 100) revert InvalidChargeLevel(chargeLevelPercent);
        uint256 nowHeld = (storageCapacity * uint256(chargeLevelPercent)) / 100;
        // The mark is the level up to which this battery's charge is already covered: by the
        // charge it held on connection, by its own notes, or by energy from other participants.
        // It rises by exactly the part of a charge it covers, never jumps to the reading, so
        // the notes a battery gets do not depend on the order of its charges and discharges
        // (Mag 12.11.2026). Lifetime notes stay at most its capacity minus its charge on connection.
        uint256 startLevel = nowHeld > kwhAmount ? nowHeld - kwhAmount : 0;
        if (!_peakTracked[deviceId]) {
            // First packet: the charge it held before this packet joins without notes.
            // Devices from before this rule: their last reading is where they stood.
            uint256 before = firstPacket ? startLevel : _deviceCycleState[deviceId].lastReportedEnergy;
            uint256 m = _deviceMaxHeld[deviceId];
            if (before > m) {
                if (firstPacket) _initialUncovered[deviceId] += before - m;
                _deviceMaxHeld[deviceId] = before;
            }
            _peakTracked[deviceId] = true;
        }
        // The charge started from `startLevel`: any charge on connection above it has been used.
        _lowerInitialCharge(deviceId, startLevel);
        uint256 highWater = _deviceMaxHeld[deviceId];
        uint256 growthKwh = nowHeld > highWater ? nowHeld - highWater : 0;
        // Only the new energy of this charge may mint: what came from another participant
        // already stands behind their notes (decided 04.11.2026). It still lifts the
        // high-water mark below, so the same kWh can never mint later either.
        uint256 newKwh = kwhNotMinting < kwhAmount ? kwhAmount - kwhNotMinting : 0;
        uint256 mintKwh = growthKwh < newKwh ? growthKwh : newKwh;

        uint256 era = currentEra;
        uint256 rate = _rateForEra(era);
        // SCALING: mintKwh is 18-decimal (1 kWh = 1e18), rate is 18-decimal (1 token/kWh = 1e18).
        // Naive multiplication produces 36-decimal output. Divide by 1e18 to keep token supply
        // in canonical 18-decimal ERC-20 wei units.
        tokensMinted = (mintKwh * rate) / 1e18;
        // Outside a community (fewer than two independent participants) the mark stays put:
        // the battery's notes are counted from when it has someone to hand energy to, so a
        // battery that filled up while alone still mints once the second participant joins
        // (Mag 12.11.2026, variant A). Inside one, the mark rises by the covered part of this
        // charge: its own minted energy plus energy from members (which never mints).
        if (!communityTooSmall) {
            uint256 covered = growthKwh < kwhAmount ? growthKwh : kwhAmount;
            if (covered > 0) _deviceMaxHeld[deviceId] = highWater + covered;
        }
        if (tokensMinted == 0) {
            // No growth: the charge still reaches the pool, nothing is minted.
            _syncDeviceStoredEnergy(deviceId, storageCapacity, chargeLevelPercent);
            emit StateOfChargeReported(deviceId, vppAddress, nowHeld, totalVerifiedEnergyInStorage);
            return 0;
        }

        // Apply state.
        EpochData storage e = _epochs[epoch];
        if (e.sealed_) revert EpochAlreadySealed(epoch);
        e.totalVerifiedKwh += mintKwh;
        e.totalTokensMinted += tokensMinted;

        // POOL ACCOUNTING (see docs/TECH_DEBT_pool_accounting.md).
        // The pool is NOT a running tally of mints minus settlements — that only ever
        // subtracted energy that left via Settlement, and so ignored self-consumption,
        // self-discharge, capacity fade and devices that simply went silent. It is the
        // sum of what devices currently report holding. `chargeLevelPercent` is part of
        // the packet already signed by the device AND co-signed by the VPP cloud, so
        // reading it introduces no new trust assumption.
        _syncDeviceStoredEnergy(deviceId, storageCapacity, chargeLevelPercent);
        totalTokensMinted += tokensMinted;

        // Split the mint (constitution): Key Energy treasury share + insurance
        // reserve share, the rest to the VPP. Taken inside the mint, so no
        // approval is needed and nothing can be skipped. Total supply is the
        // same either way.
        address treasury;
        address reserve;
        uint256 toTreasury;
        uint256 toReserve;
        if (address(settlement) != address(0)) {
            ISettlement.FeeRecipients memory r = settlement.feeRecipients();
            treasury = r.treasury;
            reserve = r.insurance;
            toTreasury = (tokensMinted * keyShareBps()) / FEE_BPS_DENOMINATOR;
            toReserve = (tokensMinted * RESERVE_SHARE_BPS) / FEE_BPS_DENOMINATOR;
        }
        token.mint(vppAddress, tokensMinted - toTreasury - toReserve);

        emit EnergyMinted(deviceId, vppAddress, mintKwh, tokensMinted, epoch, era);

        // Lazy halving check after mint. May advance multiple eras at once.
        _checkAndAdvanceHalving();

        if (toTreasury > 0) token.mint(treasury, toTreasury);
        if (toReserve > 0) token.mint(reserve, toReserve);
        if (toTreasury + toReserve > 0) {
            emit MintSharesDistributed(treasury, toTreasury, reserve, toReserve);
        }
    }

    /// @notice One-time repair after variant A (Mag 12.11.2026): batteries that charged while
    ///         their community was too small had their peak raised by that charge. Puts the peak
    ///         back to where it stood when they joined. Can only LOWER a peak, never raise it,
    ///         and runs once, inside the upgrade.
    function restorePeaksOutsideCommunity(bytes32[] calldata deviceIds, uint256[] calldata peaks)
        external
        reinitializer(2)
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        if (deviceIds.length != peaks.length) revert PeakRestoreInvalid();
        for (uint256 i = 0; i < deviceIds.length; i++) {
            if (peaks[i] > _deviceMaxHeld[deviceIds[i]]) revert PeakRestoreInvalid();
            _deviceMaxHeld[deviceIds[i]] = peaks[i];
        }
    }

    /// @notice One-time step of the 12.11.2026 upgrade: puts listed devices on the covered-charge
    ///         mark as it stands now (their mark was just restored), so their last reading does
    ///         not lift it at the next packet.
    function trackPeaks(bytes32[] calldata deviceIds) external reinitializer(3) onlyRole(DEFAULT_ADMIN_ROLE) {
        for (uint256 i = 0; i < deviceIds.length; i++) _peakTracked[deviceIds[i]] = true;
    }

    /// @dev Lowers the unmeasured charge-on-connection part of the mark to `level`, never raises it.
    function _lowerInitialCharge(bytes32 deviceId, uint256 level) internal {
        uint256 initial = _initialUncovered[deviceId];
        if (initial <= level) return;
        uint256 drop = initial - level;
        _initialUncovered[deviceId] = level;
        _deviceMaxHeld[deviceId] -= drop;
    }

    /// @notice One-time step of the 22.11.2026 upgrade: for devices connected before it, records the
    ///         part of their mark that was their charge on connection, already lowered to the lowest
    ///         charge they reported since (`initialAtJoin` minus what was used). Can only LOWER a mark.
    function setInitialCharges(bytes32[] calldata deviceIds, uint256[] calldata initialAtJoin, uint256[] calldata lowestSince)
        external
        reinitializer(4)
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        if (deviceIds.length != initialAtJoin.length || deviceIds.length != lowestSince.length) revert PeakRestoreInvalid();
        for (uint256 i = 0; i < deviceIds.length; i++) {
            bytes32 id = deviceIds[i];
            if (initialAtJoin[i] > _deviceMaxHeld[id] || _initialUncovered[id] != 0) revert PeakRestoreInvalid();
            uint256 keep = lowestSince[i] < initialAtJoin[i] ? lowestSince[i] : initialAtJoin[i];
            _initialUncovered[id] = keep;
            _deviceMaxHeld[id] -= initialAtJoin[i] - keep;
        }
    }

    /// @notice Part of a device's mark that is still its unmeasured charge on connection.
    function deviceInitialUncovered(bytes32 deviceId) external view returns (uint256) {
        return _initialUncovered[deviceId];
    }

    /// @notice Level up to which a device's charge is covered; notes mint only above it.
    function deviceMaxHeld(bytes32 deviceId) external view returns (uint256) {
        uint256 m = _deviceMaxHeld[deviceId];
        if (_peakTracked[deviceId]) return m;
        uint256 last = _deviceCycleState[deviceId].lastReportedEnergy;
        return last > m ? last : m;
    }

    /// @notice Key Energy's share of a mint right now, in bps of the minted amount.
    function keyShareBps() public view returns (uint256) {
        if (mintShareStart == 0 || block.timestamp < uint256(mintShareStart) + EARLY_SHARE_PERIOD) {
            return KEY_SHARE_EARLY_BPS;
        }
        return KEY_SHARE_LATE_BPS;
    }

    /// @notice Set the start of the mint-share schedule (the mainnet launch). Once only.
    function setMintShareStart(uint64 start) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (start == 0) revert InvalidMintShareStart();
        if (mintShareStart != 0) revert AlreadySet();
        mintShareStart = start;
        emit MintShareStartSet(start);
    }

    // ---------------------------------------------------------------------
    // Consumption flow (called by Settlement only) — NO BURN
    // ---------------------------------------------------------------------

    /// @inheritdoc IMintingEngine
    function recordEnergyConsumption(uint256 kwhConsumed) external override whenNotPaused {
        if (msg.sender != address(settlement)) revert NotSettlement();
        if (kwhConsumed == 0) return;

        // NO LONGER ADJUSTS THE POOL — deliberately. See docs/TECH_DEBT_pool_accounting.md.
        //
        // The pool is now the sum of what devices currently report holding. Energy
        // delivered under a settlement leaves a physical battery, and that battery's very
        // next signed packet reports the lower state of charge — which moves the pool via
        // _syncDeviceStoredEnergy. Subtracting here as well would double-count the same
        // kWh: once against the settlement, once against the device's own report.
        //
        // The trade is deliberate: a brief overstatement between settlement and the next
        // packet, versus a permanent double-subtraction. Transient error converges;
        // double-counting does not.
        //
        // Kept as a live entry point (rather than removed) so ISettlement and the deployed
        // Settlement contract need no coordinated change, and so consumption stays
        // observable on-chain for analytics and reconciliation.
        emit EnergyConsumptionReported(kwhConsumed, totalVerifiedEnergyInStorage);
    }

    // ---------------------------------------------------------------------
    // Epoch sealing / merkle (off-chain commitment)
    // ---------------------------------------------------------------------

    /// @notice Publish a merkle root committing to the epoch's verified measurement set.
    function setEpochMerkleRoot(uint256 epoch, bytes32 root) external onlyRole(EPOCH_SEALER_ROLE) {
        EpochData storage e = _epochs[epoch];
        if (e.sealed_) revert EpochAlreadySealed(epoch);
        e.merkleRoot = root;
        emit EpochMerkleRootSet(epoch, root);
    }

    /// @notice Seal an epoch. After sealing, no more writes accepted for that epoch.
    function sealEpoch(uint256 epoch) external onlyRole(EPOCH_SEALER_ROLE) {
        EpochData storage e = _epochs[epoch];
        if (e.sealed_) revert EpochAlreadySealed(epoch);
        e.sealed_ = true;
        emit EpochSealed(epoch);
    }

    // ---------------------------------------------------------------------
    // Pause
    // ---------------------------------------------------------------------

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(PAUSER_ROLE) {
        _unpause();
    }

    // ---------------------------------------------------------------------
    // Test hooks (testnet only — gated by TEST_HOOK_ROLE)
    // ---------------------------------------------------------------------

    /**
     * @notice Override total verified energy in storage (TESTNET ONLY).
     * @dev TEST_HOOK_ROLE only. Lets QA simulate consumption / charge without going through
     *      Settlement. MUST NOT exist in production deployment — strip TEST_HOOK_ROLE before
     *      mainnet.
     */
    function adminSetTotalVerifiedEnergy(uint256 newTotal) external onlyRole(TEST_HOOK_ROLE) {
        emit AdminEpochStateOverridden(currentEpoch(), "totalVerifiedEnergyInStorage", totalVerifiedEnergyInStorage, newTotal);
        totalVerifiedEnergyInStorage = newTotal;
    }

    /**
     * @notice Override the current era (TESTNET ONLY) to fast-forward halving.
     */
    function adminSetEra(uint256 newEra) external onlyRole(TEST_HOOK_ROLE) {
        if (newEra > MAX_ERA) newEra = MAX_ERA;
        emit AdminEpochStateOverridden(currentEpoch(), "currentEra", currentEra, newEra);
        currentEra = newEra;
        emit HalvingTriggered(newEra, _rateForEra(newEra), totalTokensMinted);
    }

    /**
     * @notice Override the halving threshold (TESTNET ONLY).
     */
    function adminSetHalvingThreshold(uint256 newThresholdWei) external onlyRole(TEST_HOOK_ROLE) {
        emit AdminEpochStateOverridden(currentEpoch(), "halvingThreshold", halvingThreshold, newThresholdWei);
        halvingThreshold = newThresholdWei;
    }

    /**
     * @notice Override the genesis timestamp (TESTNET ONLY) to fast-forward epoch boundaries.
     */
    function adminSetGenesisTimestamp(uint256 newGenesis) external onlyRole(TEST_HOOK_ROLE) {
        emit AdminEpochStateOverridden(0, "genesisTimestamp", genesisTimestamp, newGenesis);
        genesisTimestamp = newGenesis;
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @inheritdoc IMintingEngine
    function currentMintRateWeiPerKwh() external view override returns (uint256) {
        return _rateForEra(currentEra);
    }

    /// @inheritdoc IMintingEngine
    function getFloatingIndex() external view override returns (uint256) {
        uint256 supply = token.totalSupply();
        if (supply == 0) return 0;
        return (totalVerifiedEnergyInStorage * 1e18) / supply;
    }

    /// @inheritdoc IMintingEngine
    function currentEpoch() public view override returns (uint256) {
        if (block.timestamp < genesisTimestamp) return 0;
        return (block.timestamp - genesisTimestamp) / EPOCH_DURATION;
    }

    /// @inheritdoc IMintingEngine
    function getEpochData(uint256 epoch) external view override returns (EpochData memory) {
        return _epochs[epoch];
    }

    /// @inheritdoc IMintingEngine
    function getDeviceCycleState(bytes32 deviceId)
        external
        view
        override
        returns (DeviceCycleState memory)
    {
        return _deviceCycleState[deviceId];
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    /**
     * @dev Autonomous Proof-of-Wear + capacity enforcement.
     *
     *      CORE_THESIS / Blueprint §5.6 contract: every charge/discharge cycle costs the
     *      operator real, irreversible hardware degradation (~$0.10/kWh, NREL). That cost
     *      is what makes wash-trading uneconomical and Sybil-resistant. But the cost only
     *      bites if the contract REFUSES to accept impossible cycle counts — otherwise an
     *      attacker can claim 1000 cycles in a day on a simulated battery and never pay
     *      the wear. So this function is the load-bearing implementation of that thesis.
     *
     *      Three checks, in order, all autonomous (no admin override, no setter, no
     *      governance vote):
     *
     *      1. **Capacity-shrink rejection.** First packet locks in `storageCapacity` for
     *         the device. Later packets may attest equal-or-greater capacity but never
     *         less. (Physical batteries don't grow back. An attacker shrinking capacity
     *         lets them slip a smaller kWh through the §3 check — we close that door.)
     *
     *      2. **Cycle-monotonicity + cap.** `cumulativeCycles` is a lifetime counter from
     *         the device firmware. It MUST be ≥ the last accepted value (regression
     *         rejected). The delta from last packet MUST be ≤
     *         `MAX_CYCLES_PER_EPOCH * (epochsDelta + 1)` — i.e. at most 2 cycles per
     *         24h epoch since last submission. The `+1` is intentional: a packet within
     *         the same epoch as the previous one still gets one full epoch of cycle
     *         budget (a battery that legitimately cycled twice in one day produces two
     *         packets in the same epoch).
     *
     *      3. **Energy-vs-capacity sanity.** `kwhAmount` for THIS packet must be
     *         ≤ `storageCapacity * cyclesDelta`. (You cannot have moved more energy
     *         through the battery than `capacity × number_of_cycles_since_last_packet`.)
     *         When `cyclesDelta == 0` the packet is reporting energy without any wear,
     *         which is a cleaner Sybil pattern than impossible-high cycles — we treat it
     *         the same as cyclesDelta=0 → max=0, so any non-zero kWh is rejected.
     *
     *      On the first packet for a device, all three checks degrade gracefully: there
     *      is no prior state, so monotonicity and the cycle-cap are skipped (we cannot
     *      compute a delta), but the energy-vs-capacity check still runs against
     *      `cumulativeCycles` itself (lifetime cycles bound the lifetime energy ever
     *      stored). This keeps a freshly-registered Sybil device from claiming 10 GWh on
     *      its first packet just because it has no history.
     *
     *      All rejections emit `AnomalyRejected(deviceId, vppAddress, kwhAmount,
     *      cumulativeCycles, reason)` BEFORE the revert so off-chain monitors can index
     *      Sybil patterns without re-executing.
     */
    /**
     * @dev Bring `totalVerifiedEnergyInStorage` in line with what this device now reports
     *      holding, by applying only the delta against its own previous report.
     *
     *      O(1) — no iteration over devices, so gas does not grow with network size.
     *
     *      Why a delta and not a re-sum: the pool must stay a single storage word that
     *      any reader (SDK, dashboard) can fetch in one call. Each device owns its slice;
     *      changing that slice moves the total by exactly the difference.
     */
    function _syncDeviceStoredEnergy(
        bytes32 deviceId,
        uint256 storageCapacity,
        uint8 chargeLevelPercent
    ) internal {
        if (chargeLevelPercent > 100) revert InvalidChargeLevel(chargeLevelPercent);

        DeviceCycleState storage state = _deviceCycleState[deviceId];

        uint256 nowHeld = (storageCapacity * uint256(chargeLevelPercent)) / 100;
        uint256 previouslyHeld = state.lastReportedEnergy;
        state.lastReportedEnergy = nowHeld;

        if (nowHeld == previouslyHeld) return;

        int256 delta;
        if (nowHeld > previouslyHeld) {
            totalVerifiedEnergyInStorage += (nowHeld - previouslyHeld);
            delta = int256(nowHeld - previouslyHeld);
        } else {
            uint256 drop = previouslyHeld - nowHeld;
            // Defensive: an upgraded contract may hold pre-migration entries whose
            // lastReportedEnergy is 0 while the legacy running total is not yet resynced.
            // Never revert inside the mint path over an accounting artefact — clamp.
            if (drop > totalVerifiedEnergyInStorage) drop = totalVerifiedEnergyInStorage;
            totalVerifiedEnergyInStorage -= drop;
            delta = -int256(drop);
        }

        emit TotalVerifiedEnergyChanged(delta, totalVerifiedEnergyInStorage);
    }

    function _validateAndUpdateProofOfWear(
        bytes32 deviceId,
        address vppAddress,
        uint256 kwhAmount,
        uint32 cumulativeCycles,
        uint256 storageCapacity,
        uint256 epoch
    ) internal {
        DeviceCycleState storage state = _deviceCycleState[deviceId];

        if (!state.initialized) {
            // -------- First packet for this device --------
            // We cannot check monotonicity / cycle-delta cap (no prior state). But the
            // energy-vs-capacity invariant still applies: `kwhAmount ≤ capacity ×
            // lifetimeCycles`. A device that has cycled 0 times cannot have stored any
            // energy regardless of capacity — reject.
            uint256 firstPacketMaxEnergy = storageCapacity * uint256(cumulativeCycles);
            if (kwhAmount > firstPacketMaxEnergy) {
                emit AnomalyRejected(
                    deviceId,
                    vppAddress,
                    kwhAmount,
                    cumulativeCycles,
                    bytes32("ENERGY_EXCEEDS_CAPACITY")
                );
                revert EnergyExceedsCapacity(kwhAmount, firstPacketMaxEnergy);
            }

            state.lastCumulativeCycles = cumulativeCycles;
            state.lastEpoch = uint64(epoch);
            state.storageCapacity = storageCapacity;
            state.initialized = true;
            emit DeviceCycleStateInitialized(deviceId, cumulativeCycles, uint64(epoch), storageCapacity);
            return;
        }

        // -------- Subsequent packet for an initialized device --------

        // (1) Capacity must not shrink. Equal-or-grow is OK (hardware expansion event;
        //     the larger capacity becomes the new lock).
        if (storageCapacity < state.storageCapacity) {
            emit AnomalyRejected(
                deviceId,
                vppAddress,
                kwhAmount,
                cumulativeCycles,
                bytes32("CAPACITY_SHRINK")
            );
            revert CapacityShrinkRejected(state.storageCapacity, storageCapacity);
        }

        // (2) Cycle counter must be monotonically non-decreasing.
        if (cumulativeCycles < state.lastCumulativeCycles) {
            emit AnomalyRejected(
                deviceId,
                vppAddress,
                kwhAmount,
                cumulativeCycles,
                bytes32("CYCLE_REGRESSION")
            );
            revert CycleCounterRegression(state.lastCumulativeCycles, cumulativeCycles);
        }

        // (3) Cycle delta must fit inside the per-epoch cap.
        //     `epochsDelta + 1` budget reflects: even a same-epoch resubmission gets a
        //     full epoch's worth of cycles (a battery that legitimately cycled twice in
        //     one day will emit two packets within the same epoch).
        uint256 cyclesDelta;
        unchecked {
            cyclesDelta = uint256(cumulativeCycles - state.lastCumulativeCycles);
        }
        uint256 epochsDelta = epoch - uint256(state.lastEpoch); // epoch >= state.lastEpoch (currentEpoch is monotonic; same-epoch packets give 0 here)
        uint256 maxCyclesAllowed = MAX_CYCLES_PER_EPOCH * (epochsDelta + 1);
        if (cyclesDelta > maxCyclesAllowed) {
            emit AnomalyRejected(
                deviceId,
                vppAddress,
                kwhAmount,
                cumulativeCycles,
                bytes32("PROOF_OF_WEAR")
            );
            revert ProofOfWearViolation(cyclesDelta, maxCyclesAllowed);
        }

        // (4) Energy claimed in this packet must be physically possible given
        //     declared capacity and cycles since last packet.
        uint256 maxEnergy = storageCapacity * cyclesDelta;
        if (kwhAmount > maxEnergy) {
            emit AnomalyRejected(
                deviceId,
                vppAddress,
                kwhAmount,
                cumulativeCycles,
                bytes32("ENERGY_EXCEEDS_CAPACITY")
            );
            revert EnergyExceedsCapacity(kwhAmount, maxEnergy);
        }

        // All checks passed — update device state.
        state.lastCumulativeCycles = cumulativeCycles;
        state.lastEpoch = uint64(epoch);
        // Capacity may grow over time (hardware expansion). Lock in the new larger value.
        if (storageCapacity > state.storageCapacity) {
            state.storageCapacity = storageCapacity;
        }
    }

    /**
     * @dev Mint rate at era N = RATE_BASE_WEI >> N (integer division by 2^N).
     *      At era >= 60 the rate underflows to zero, which is the practical
     *      protocol ceiling. Era is hard-capped at MAX_ERA.
     */
    function _rateForEra(uint256 era) internal pure returns (uint256) {
        if (era >= MAX_ERA) return 0;
        return RATE_BASE_WEI >> era;
    }

    /**
     * @dev Advance era while the halving threshold for the *next* era is crossed.
     *      Threshold for era N → N+1 is: halvingThreshold * (N + 1).
     *      i.e. era 0 → 1 at 1M, era 1 → 2 at 2M cumulative, era 2 → 3 at 3M, …
     *      This matches Technical_Blueprint §5: each era's supply range is
     *      [N*1M, (N+1)*1M].
     */
    function _checkAndAdvanceHalving() internal {
        uint256 era = currentEra;
        uint256 supply = totalTokensMinted;
        while (era < MAX_ERA && supply >= halvingThreshold * (era + 1)) {
            unchecked {
                era += 1;
            }
            emit HalvingTriggered(era, _rateForEra(era), supply);
        }
        if (era != currentEra) {
            currentEra = era;
        }
    }

    // ---------------------------------------------------------------------
    // UUPS
    // ---------------------------------------------------------------------

    function _authorizeUpgrade(address newImplementation) internal override onlyRole(UPGRADER_ROLE) {}
}
