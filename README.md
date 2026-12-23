# Exergy Protocol

**A unit of account for stored energy, issued only against energy measured into a battery.**

A working test-network implementation. The unit is called a **note**. A note is a share of all the energy measured in every battery on the network, and the number on it (kWh per note) is recalculated from live readings. It goes up when batteries charge and down when they discharge: it is a measurement, not a promise. No pre-mine. No sale. No peg.

Website: [keyenergy.io](https://keyenergy.io) · Rules in plain words: [keyenergy.io/docs](https://keyenergy.io/docs) · Paper: [Real-World Economics Review, issue 115](https://www.paecon.net/PAEReview/issue115/Kiev115.pdf)

---

## The thesis

**One measure for everything distorts everything.** Money that serves every sector at once can show nothing about what stands behind it: everything stands behind it. For a single product that is uniform, measurable and storable, such a number is possible. Energy is the first product that fits. Exergy is a sectoral unit: it settles energy between participants and does not replace national currencies. The full argument is in ["The Economic Theory of Relativity: Why Energy Must Become Money"](https://www.paecon.net/PAEReview/issue115/Kiev115.pdf), Real-World Economics Review, issue 115 (December 2026).

**Notes come from energy, not from a decision.** Genesis supply is zero. The only path to new notes is `MintingEngine.commitVerifiedEnergy`, gated to the OracleRouter, which rejects any measurement packet that lacks both a device signature and a VPP-cloud co-signature. A note is issued only for energy that raises a battery above the level already covered by notes; recharging to an earlier level issues nothing. The amount issued per kWh halves every 1,000,000 notes. On the test network the admin keys exist and they are ours; production strips them (see Security).

**A note is not a claim on energy.** The energy belongs to the owner of the battery. Notes are never burned or redeemed: when energy is used, the number on every note falls at once.

**The company does not sell notes. To anyone, ever.** That includes its own share. Investors buy equity in Key Energy, Inc. (Delaware C-Corp) through a standard SAFE. Of every issue, 89% goes to the participant who stored the energy, 10% to the Key Energy treasury and 1% to an insurance reserve (94 / 5 / 1 from four years after mainnet). Settlements in notes carry a 0.25% fee.

---

## What is in this repo

Phase 0 (testnet foundation) artifacts. Source is public and readable under the Business Source License 1.1 (earlier versions: MIT).

| Component | Files | Lines | Purpose |
|---|---|---|---|
| `contracts/` | 5 contracts + 5 interfaces | ~1,612 | Solidity 0.8.24 + OpenZeppelin 5.0.2. XRGYToken (immutable ERC-20 + permit), MintingEngine (halving + epoch + floating index), OracleRouter (dual-signature trust boundary), Settlement (transfers within and between VPPs, 0.25% fee), ProtocolGovernance (registry + admin) |
| `oracle-simulator/` | 10 TS files | ~1,546 | Node.js + ethers v6. Mocks the BMS → edge → VPP-cloud signing chain end-to-end. Generates dual-signed measurement packets and submits them to the deployed router. Replaces real hardware until Phase 1. |
| `dashboard/` | React app | ~2,954 | Vite + TypeScript strict + wagmi v2 + RainbowKit + Recharts. Live read-only viewer over JSON-RPC: total verified energy, total notes issued, current era, floating index, per-VPP minting, settlement explorer. |
| `test/` | 8 Hardhat suites | ~1,662 | Token, MintingEngine, OracleRouter, Settlement, Governance unit tests + EndToEnd integration. Tests are written against the spec, not the implementation, so red tests are signal not noise. |
| `scripts/` | 5 deployment scripts | ~492 | Deploy, verify, seed mock VPPs and devices, demo helpers. |
| `docs/` | 9 design + audit docs | — | Architecture, security, deployment, investor demo, build logs, and the [concept-fidelity audit](docs/CONCEPT_AUDIT.md). |

---

## Status

**Phase 0: test network. First version May 2026, issuing rules updated November 2026.**

- Since 22 November 2026 the test network has been issuing test notes on live 15-minute readings from the batteries of a German energy cooperative (shadow pilot: data only, nothing changes in how the batteries run). No one has yet paid anyone with a note.
- Deployed on Arbitrum Sepolia (testnet) and a local Hardhat node. **Not on mainnet.**
- **Not security-audited.** A professional audit (OpenZeppelin or Trail of Bits, $120K, line-itemed in the Pre-Seed budget) is mandatory before mainnet. Internal review is not a substitute.
- **No real value at risk.** There are no notes on a main network.
- The `MAINNET_HARDENING.md` checklist in [`docs/MAINNET_HARDENING.md`](docs/MAINNET_HARDENING.md) lists every admin role to revoke, every test hook to strip, and every governance gate to wire before any deployment that touches real money.

---

## Run the demo locally

Prerequisites: Node.js 20.x, npm 10.x.

```bash
# 1. Install three workspaces
npm install
cd oracle-simulator && npm install && cd ..
cd dashboard && npm install && cd ..

# 2. Compile contracts and run the test suite
npx hardhat compile
npx hardhat test

# 3. Start a local Hardhat node (separate terminal, keep running)
npx hardhat node

# 4. Deploy all five contracts to the local node
npx hardhat run --network localhost scripts/deploy.ts

# 5. Seed three mock VPPs (Texas / Berlin / Sydney) with five devices each
npx hardhat run --network localhost scripts/seed-test-data.ts

# 6. Start the oracle simulator (separate terminal)
cd oracle-simulator
cp .env.example .env       # set RPC_URL=http://127.0.0.1:8545, ADDRESS_BOOK=../deployments/localhost.json
npm start

# 7. Start the dashboard (separate terminal)
cd dashboard
cp ../deployments/localhost.json public/deployment.json
npm run dev                # opens http://localhost:5173
```

Within a minute the dashboard "Total verified energy" and "Total notes issued" tickers should advance every 30 seconds as the simulator drives signed kWh through the OracleRouter and into the MintingEngine. The floating index (kWh per note) moves with every charge and discharge. To deploy on Arbitrum Sepolia instead of localhost, follow [`docs/04_DEPLOYMENT.md`](docs/04_DEPLOYMENT.md) — the only difference is funding the deployer wallet and pointing `--network` at `arbitrumSepolia`.

---

## Architecture

```
                                  ┌──────────────────────────┐
                                  │   Dashboard (React+wagmi)│
                                  │   read-only viewer       │
                                  └─────────┬────────────────┘
                                            │ JSON-RPC (Arbitrum / localhost)
                                            ▼
   ┌──────────────────┐     dual-signed     ┌──────────────────┐
   │ Oracle Simulator │ ──────────────────▶│  OracleRouter    │
   │ (Node.js)        │     packets        │  trust boundary  │
   └──────────────────┘                    └─────────┬────────┘
   mock device + cloud                               │ commitVerifiedEnergy()
   signers (testnet only)                            ▼
                                            ┌──────────────────┐
                                            │  MintingEngine   │ ◀── recordEnergyConsumption()
                                            │  halving + index │       (called by Settlement)
                                            └─────┬────────────┘
                                          mint()  │
                                                  ▼
                                            ┌──────────────────┐
                                            │  XRGYToken       │
                                            │  ERC-20 + permit │
                                            │  (IMMUTABLE)     │
                                            └─────┬────────────┘
                                  transfer/permit │
                                                  ▼
                                            ┌──────────────────┐
                                            │  Settlement      │── 0.25% fee ──▶ Key Energy treasury
                                            │  + 0.25% fee     │  (mint split: 10%→5% treasury, 1% reserve)
                                            └─────┬────────────┘
                                                  │ admin (testnet only)
                                                  ▼
                                            ┌──────────────────┐
                                            │ ProtocolGovernance│
                                            │ register / pause  │
                                            └──────────────────┘
```

Single mint cycle:

```
[Battery BMS] → [Edge Pi+HSM] → [VPP Cloud] → [OracleRouter] → [MintingEngine] → [XRGYToken.mint]
   integer kWh    device-signs    VPP co-signs   verifies dual    halving math      ERC-20 transfer
                                                  signatures      + epoch state     to VPP wallet
```

In the local demo the first three boxes are simulated. In the pilot the readings are real, but the signing keys are still held by a relay. Before mainnet, readings must be signed at the source: by the meter with its own key, and by the grid operator.

---

## Reading order for the codebase

1. [The paper, RWER issue 115](https://www.paecon.net/PAEReview/issue115/Kiev115.pdf) — the monetary argument this protocol implements. Read first for the *why*.
2. [`docs/00_ARCHITECTURE.md`](docs/00_ARCHITECTURE.md) — single-page system overview. Read first for the *how*.
3. `contracts/XRGYToken.sol` — the smallest contract; sets the immutability constraints.
4. `contracts/MintingEngine.sol` — halving math, epoch sealing, floating index.
5. `contracts/OracleRouter.sol` — the trust boundary; dual-signature verification.
6. `contracts/Settlement.sol` — fee math and the no-burn invariant.
7. `oracle-simulator/src/index.ts` — drives the demo end-to-end.
8. `test/integration/EndToEnd.t.ts` — what a passing protocol cycle looks like.

---

## Key documents

- [`docs/CONCEPT_AUDIT.md`](docs/CONCEPT_AUDIT.md) — line-by-line audit of the Phase 0 implementation against the monetary thesis. 9 of 13 invariants aligned, 4 drift cases catalogued (admin surface), zero outright violations.
- `docs/PROTOCOL_SPEC.md` — canonical dual-signature dialect for third-party VPP-cloud signers (forthcoming, separate sprint deliverable). Lets a Gmail/Outlook-style ecosystem of independent connectors emerge against one open protocol.
- [`docs/06_INVESTOR_DEMO_SCRIPT.md`](docs/06_INVESTOR_DEMO_SCRIPT.md) — 10-minute live demo walkthrough.
- [`docs/04_DEPLOYMENT.md`](docs/04_DEPLOYMENT.md) — Arbitrum Sepolia deploy guide.
- [`docs/MAINNET_HARDENING.md`](docs/MAINNET_HARDENING.md) — pre-mainnet checklist (admin removal, audit, multi-sig, timelock).

---

## Security

This is a testnet protocol. Audit is pending. Real economic value will not flow through these contracts until every item in [`docs/05_SECURITY.md`](docs/05_SECURITY.md) and [`docs/MAINNET_HARDENING.md`](docs/MAINNET_HARDENING.md) is closed. In particular:

- UUPS upgrade authority is held by the deployer EOA (testnet only — must move to a 48h timelock + multi-sig before mainnet).
- A `TEST_HOOK_ROLE` exists on `MintingEngine` to allow QA epoch overrides — this role MUST be revoked from every address and the underlying functions stripped or chain-id-gated before mainnet.
- Pause functions exist on every module — they must be replaced by the autonomous circuit-breaker described in Technical_Blueprint §3 before mainnet.

To report a vulnerability: email `info@keyenergy.io` with subject "Security:". A bug bounty program (Immunefi, $25-50K initial pool) will go live alongside the audited Phase 1 deployment.

---

## License

Business Source License 1.1 — free for research, audit, testing and testnet use; production or commercial use requires a license from Key Energy, Inc. Converts to GPL-2.0-or-later on 2030-10-02. Versions published before 2026-10-02 remain under MIT. See [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE).

Open-source from day one is a deliberate design constraint, not a marketing posture: the protocol explicitly refuses centralized software gatekeeping (CORE_THESIS §5.5). Multiple independent implementations of the VPP-cloud signer and the dashboard are encouraged — like SMTP, the protocol is the contract, not the client.

---

## Background reading

- **"The Economic Theory of Relativity: Why Energy Must Become Money"**, Real-World Economics Review, issue 115 (December 2026): <https://www.paecon.net/PAEReview/issue115/Kiev115.pdf>. Earlier working paper: [SSRN 6500878](https://papers.ssrn.com/sol3/papers.cfm?abstract_id=6500878).
- Book in progress: *A Loading Dose of Sense* (Magomed Kiev) — the long-form articulation of the monetary thesis.

---

## Contact

Key Energy, Inc. (Delaware C-Corp) — `info@keyenergy.io`.
