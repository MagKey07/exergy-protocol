// Origin rules — decided by Mag 04.11.2026 (CORE_THESIS, block "РОЗЕТКА ДАЁТ НОТЫ, СОСЕД НЕТ, МИНИМУМ ДВОЕ").
//
//   1. Energy received from another participant mints nothing: it already stands behind
//      that participant's notes. It still lifts the battery's high-water mark.
//   2. Notes mint only in a community of at least two independent participants.
//      Independent = own metering point at the grid operator; batteries behind one point
//      are one participant.
//
// The device signs the physics; the community (VPP cloud) signs where the energy came from.

import { expect } from "chai";
import { ethers } from "hardhat";
import { loadFixture, time } from "@nomicfoundation/hardhat-toolbox/network-helpers";
import { ONE_TOKEN, netOfMintFee, deployFullSystem } from "./helpers/fixtures";
import {
  devicePubKeyHash,
  makePacket,
  makeWallet,
  signDevice,
  signVpp,
  signVppWithOrigin,
} from "./helpers/signatures";

const KWH = ONE_TOKEN;

async function setup() {
  const sys = await loadFixture(deployFullSystem);
  const device = makeWallet("origin-device");
  const vppCloud = makeWallet("origin-vpp");
  const deviceId = ethers.id("origin-device");
  await sys.oracleRouter.connect(sys.governor).registerDevice(deviceId, vppCloud.address, devicePubKeyHash(device));
  await sys.oracleRouter.connect(sys.governor).setDeviceMeteringPoint(deviceId, ethers.id("MaLo-1"));
  return { ...sys, device, vppCloud, deviceId };
}

async function addParticipant(sys: any, name: string, point: string) {
  const id = ethers.id(name);
  await sys.oracleRouter.connect(sys.governor).registerDevice(id, sys.vppCloud.address, ethers.id("key:" + name));
  await sys.oracleRouter.connect(sys.governor).setDeviceMeteringPoint(id, ethers.id(point));
  return id;
}

let cycles = 0;
async function charge(sys: any, kwh: bigint, percent: number, fromMembers?: bigint) {
  const p = makePacket({
    deviceId: sys.deviceId,
    kwhAmount: kwh * KWH,
    storageCapacity: 100n * KWH,
    chargeLevelPercent: percent,
    cumulativeCycles: ++cycles,
    timestamp: await time.latest(),
  });
  const ds = await signDevice(p, sys.device);
  if (fromMembers === undefined) {
    return sys.oracleRouter.submitMeasurement(p, ds, await signVpp(p, ds, sys.vppCloud));
  }
  const vs = await signVppWithOrigin(p, ds, fromMembers * KWH, sys.vppCloud);
  return sys.oracleRouter.submitMeasurementWithOrigin(p, fromMembers * KWH, ds, vs);
}

describe("Origin rules (04.11.2026)", () => {
  beforeEach(() => {
    cycles = 0;
  });

  describe("minimum two independent participants", () => {
    it("a lone battery stores and reports but mints nothing", async () => {
      const sys = await setup();
      expect(await sys.oracleRouter.independentParticipants(sys.vppCloud.address)).to.equal(1n);
      await expect(charge(sys, 40n, 40))
        .to.emit(sys.oracleRouter, "EnergyNotMinting")
        .withArgs(sys.deviceId, sys.vppCloud.address, 40n * KWH, true);
      expect(await sys.token.totalSupply()).to.equal(0n);
      expect(await sys.mintingEngine.totalVerifiedEnergyInStorage()).to.equal(40n * KWH);
    });

    it("while alone the peak stays put: the charge mints once the second participant joins (variant A, 12.11)", async () => {
      const sys = await setup();
      await charge(sys, 40n, 40); // alone: stored, counted, no notes, peak not raised
      expect(await sys.token.totalSupply()).to.equal(0n);
      expect(await sys.mintingEngine.totalVerifiedEnergyInStorage()).to.equal(40n * KWH);
      await addParticipant(sys, "neighbour", "MaLo-2");
      // Discharge to 10, recharge to 40: above the peak it had when it joined (0), so it mints.
      await charge(sys, 0n, 10);
      await charge(sys, 30n, 40);
      expect(await sys.token.totalSupply()).to.equal(30n * ONE_TOKEN);
      // Again 10 -> 40: the band 30-40 was not yet covered, it mints now (mark rises by what was covered).
      await charge(sys, 0n, 10);
      await charge(sys, 30n, 40);
      expect(await sys.token.totalSupply()).to.equal(40n * ONE_TOKEN);
      // And again: 0-40 is covered, nothing new.
      await charge(sys, 0n, 10);
      await charge(sys, 30n, 40);
      expect(await sys.token.totalSupply()).to.equal(40n * ONE_TOKEN);
    });

    it("the initial charge of a lone battery stays without notes: the peak starts there", async () => {
      const sys = await setup();
      // First packet brings the charge the battery already holds: joins the stock, no notes.
      await charge(sys, 0n, 30);
      expect(await sys.mintingEngine.deviceMaxHeld(sys.deviceId)).to.equal(30n * KWH);
      await charge(sys, 50n, 80); // alone, filled up
      await addParticipant(sys, "neighbour", "MaLo-2");
      await charge(sys, 0n, 20);
      await charge(sys, 60n, 80);
      // It discharged to 20, below the initial 30: from there the recharge is measured (Mag 22.11): 60 kWh.
      expect(await sys.token.totalSupply()).to.equal(60n * ONE_TOKEN);
    });

    it("notes do not depend on the order of charges: the mark rises by what was covered (12.11)", async () => {
      // Order 1: joins at 50, charges 50 -> 70, then 10 -> 70.
      const a = await setup();
      await charge(a, 0n, 20); // connected holding 20
      await charge(a, 30n, 50); // alone
      await addParticipant(a, "neighbour", "MaLo-2");
      await charge(a, 20n, 70);
      expect(await a.token.totalSupply()).to.equal(20n * ONE_TOKEN);
      expect(await a.mintingEngine.deviceMaxHeld(a.deviceId)).to.equal(40n * KWH);
      await charge(a, 0n, 10);
      await charge(a, 60n, 70);
      // 70 minus the lowest charge after connection (10): 60 (Mag 22.11).
      expect(await a.token.totalSupply()).to.equal(60n * ONE_TOKEN);
      // Back to 70 again: nothing new.
      await charge(a, 0n, 10);
      await charge(a, 60n, 70);
      expect(await a.token.totalSupply()).to.equal(60n * ONE_TOKEN);
    });

    it("same battery, other order: discharge first, then 20 -> 70, same 60 notes", async () => {
      const b = await setup();
      await charge(b, 0n, 20);
      await charge(b, 30n, 50);
      await addParticipant(b, "neighbour", "MaLo-2");
      await charge(b, 0n, 20);
      await charge(b, 50n, 70);
      expect(await b.token.totalSupply()).to.equal(50n * ONE_TOKEN);
      await charge(b, 0n, 10);
      await charge(b, 60n, 70);
      expect(await b.token.totalSupply()).to.equal(60n * ONE_TOKEN);
    });

    it("below the charge on connection, a measured recharge mints: lifetime = capacity (Mag 22.11)", async () => {
      // Joins at 83 of 100, discharges to 0, recharges to 100: notes for all 100, never more.
      const d = await setup();
      await addParticipant(d, "neighbour", "MaLo-2");
      await charge(d, 0n, 83);
      expect(await d.mintingEngine.deviceMaxHeld(d.deviceId)).to.equal(83n * KWH);
      await charge(d, 0n, 0);
      expect(await d.mintingEngine.deviceMaxHeld(d.deviceId)).to.equal(0n);
      await charge(d, 100n, 100);
      expect(await d.token.totalSupply()).to.equal(100n * ONE_TOKEN);
      for (let i = 0; i < 3; i++) {
        await charge(d, 0n, 0);
        await charge(d, 100n, 100);
      }
      expect(await d.token.totalSupply()).to.equal(100n * ONE_TOKEN);
    });

    it("the part covered by notes never falls; only the charge on connection does", async () => {
      // Joins at 80, charges to 90 (10 notes), discharges to 5, recharges to 100: 95 = capacity minus lowest (5); after a dip to 0, 100.
      const e = await setup();
      await addParticipant(e, "neighbour", "MaLo-2");
      await charge(e, 0n, 80);
      await charge(e, 10n, 90);
      expect(await e.token.totalSupply()).to.equal(10n * ONE_TOKEN);
      await charge(e, 0n, 5);
      // Mark = 10 covered by notes + 5 left of the charge on connection.
      expect(await e.mintingEngine.deviceMaxHeld(e.deviceId)).to.equal(15n * KWH);
      await charge(e, 95n, 100);
      expect(await e.token.totalSupply()).to.equal(95n * ONE_TOKEN);
      await charge(e, 0n, 0);
      await charge(e, 100n, 100);
      expect(await e.token.totalSupply()).to.equal(95n * ONE_TOKEN + 5n * ONE_TOKEN);
      await charge(e, 0n, 0);
      await charge(e, 100n, 100);
      expect(await e.token.totalSupply()).to.equal(100n * ONE_TOKEN);
    });

    it("lifetime notes never exceed capacity minus the lowest charge after connection", async () => {
      const c = await setup();
      await charge(c, 0n, 20);
      await addParticipant(c, "neighbour", "MaLo-2");
      for (let i = 0; i < 5; i++) {
        await charge(c, 80n, 100);
        await charge(c, 0n, 20);
      }
      expect(await c.token.totalSupply()).to.equal(80n * ONE_TOKEN);
    });

    it("setInitialCharges (22.11 upgrade) refuses a mark it would raise or a device already on the rule", async () => {
      const sys = await setup();
      await addParticipant(sys, "neighbour", "MaLo-2");
      await charge(sys, 0n, 83); // connected under the new rule: its initial part is recorded at once
      const id = sys.deviceId;
      expect(await sys.mintingEngine.deviceInitialUncovered(id)).to.equal(83n * KWH);
      await expect(sys.mintingEngine.setInitialCharges([id], [90n * KWH], [0n])).to.be.reverted; // above the mark
      await expect(sys.mintingEngine.setInitialCharges([id], [83n * KWH], [0n])).to.be.reverted; // already recorded
      await expect(sys.mintingEngine.connect((await ethers.getSigners())[9]).setInitialCharges([], [], [])).to.be.reverted; // not admin
    });

    it("restorePeaksOutsideCommunity only lowers a peak, only once, only the admin", async () => {
      const sys = await setup();
      await charge(sys, 0n, 30);
      const id = sys.deviceId;
      const stranger = (await ethers.getSigners())[9];
      await expect(sys.mintingEngine.connect(stranger).restorePeaksOutsideCommunity([id], [10n * KWH])).to.be.reverted;
      await expect(
        sys.mintingEngine.connect(sys.governor).restorePeaksOutsideCommunity([id], [40n * KWH]),
      ).to.be.revertedWithCustomError(sys.mintingEngine, "PeakRestoreInvalid");
      await sys.mintingEngine.connect(sys.governor).restorePeaksOutsideCommunity([id], [10n * KWH]);
      await expect(sys.mintingEngine.connect(sys.governor).restorePeaksOutsideCommunity([id], [5n * KWH])).to.be.reverted;
    });

    it("two batteries behind one metering point are one participant", async () => {
      const sys = await setup();
      await addParticipant(sys, "same-house-battery", "MaLo-1");
      expect(await sys.oracleRouter.independentParticipants(sys.vppCloud.address)).to.equal(1n);
      await charge(sys, 40n, 40);
      expect(await sys.token.totalSupply()).to.equal(0n);
    });

    it("a device without a metering point does not count", async () => {
      const sys = await setup();
      await sys.oracleRouter.connect(sys.governor).registerDevice(ethers.id("no-point"), sys.vppCloud.address, ethers.id("k"));
      expect(await sys.oracleRouter.independentParticipants(sys.vppCloud.address)).to.equal(1n);
    });

    it("a community of two mints", async () => {
      const sys = await setup();
      await addParticipant(sys, "neighbour", "MaLo-2");
      expect(await sys.oracleRouter.independentParticipants(sys.vppCloud.address)).to.equal(2n);
      await expect(charge(sys, 40n, 40)).to.not.emit(sys.oracleRouter, "EnergyNotMinting");
      expect(await sys.token.balanceOf(sys.vppCloud.address)).to.equal(netOfMintFee(40n * ONE_TOKEN));
    });

    it("deactivating the second participant stops minting again", async () => {
      const sys = await setup();
      const n = await addParticipant(sys, "neighbour", "MaLo-2");
      await sys.oracleRouter.connect(sys.governor).setDeviceActive(n, false);
      expect(await sys.oracleRouter.independentParticipants(sys.vppCloud.address)).to.equal(1n);
      await charge(sys, 40n, 40);
      expect(await sys.token.totalSupply()).to.equal(0n);
      await sys.oracleRouter.connect(sys.governor).setDeviceActive(n, true);
      expect(await sys.oracleRouter.independentParticipants(sys.vppCloud.address)).to.equal(2n);
    });

    it("moving a device to another metering point recounts", async () => {
      const sys = await setup();
      const n = await addParticipant(sys, "neighbour", "MaLo-1"); // same house first
      expect(await sys.oracleRouter.independentParticipants(sys.vppCloud.address)).to.equal(1n);
      await sys.oracleRouter.connect(sys.governor).setDeviceMeteringPoint(n, ethers.id("MaLo-2"));
      expect(await sys.oracleRouter.independentParticipants(sys.vppCloud.address)).to.equal(2n);
      await sys.oracleRouter.connect(sys.governor).setDeviceMeteringPoint(n, ethers.ZeroHash);
      expect(await sys.oracleRouter.independentParticipants(sys.vppCloud.address)).to.equal(1n);
    });

    it("a device not behind a metering point mints nothing, even in a community of two", async () => {
      const sys = await setup();
      await addParticipant(sys, "neighbour", "MaLo-2");
      await sys.oracleRouter.connect(sys.governor).setDeviceMeteringPoint(sys.deviceId, ethers.ZeroHash);
      await addParticipant(sys, "third", "MaLo-3");
      expect(await sys.oracleRouter.independentParticipants(sys.vppCloud.address)).to.equal(2n);
      await expect(charge(sys, 40n, 40))
        .to.emit(sys.oracleRouter, "EnergyNotMinting")
        .withArgs(sys.deviceId, sys.vppCloud.address, 40n * KWH, true);
      expect(await sys.token.totalSupply()).to.equal(0n);
    });

    it("only the registrar sets metering points", async () => {
      const sys = await setup();
      await expect(
        sys.oracleRouter.connect(sys.attacker).setDeviceMeteringPoint(sys.deviceId, ethers.id("x"))
      ).to.be.reverted;
    });
  });

  describe("energy from other participants mints nothing", () => {
    it("mints only the part of the charge that did not come from members", async () => {
      const sys = await setup();
      await addParticipant(sys, "neighbour", "MaLo-2");
      await expect(charge(sys, 50n, 50, 30n))
        .to.emit(sys.oracleRouter, "EnergyNotMinting")
        .withArgs(sys.deviceId, sys.vppCloud.address, 30n * KWH, false);
      expect(await sys.token.totalSupply()).to.equal(20n * ONE_TOKEN);
      expect(await sys.mintingEngine.totalVerifiedEnergyInStorage()).to.equal(50n * KWH);
    });

    it("a charge wholly from a neighbour mints nothing and still lifts the high-water mark", async () => {
      const sys = await setup();
      await addParticipant(sys, "neighbour", "MaLo-2");
      await charge(sys, 50n, 50, 50n);
      expect(await sys.token.totalSupply()).to.equal(0n);
      expect(await sys.mintingEngine.deviceMaxHeld(sys.deviceId)).to.equal(50n * KWH);
      // Discharging and recharging from own panels to the same level is not new stock.
      await charge(sys, 0n, 0);
      await charge(sys, 50n, 50, 0n);
      expect(await sys.token.totalSupply()).to.equal(0n);
    });

    it("received energy below the high-water mark changes nothing", async () => {
      const sys = await setup();
      await addParticipant(sys, "neighbour", "MaLo-2");
      await charge(sys, 60n, 60, 0n); // mints 60
      await charge(sys, 0n, 20);
      await charge(sys, 50n, 70, 40n); // growth 10, new energy 10 → mints 10
      expect(await sys.token.totalSupply()).to.equal(70n * ONE_TOKEN);
    });

    it("rejects a statement of more energy from members than the charge holds", async () => {
      const sys = await setup();
      await addParticipant(sys, "neighbour", "MaLo-2");
      await expect(charge(sys, 10n, 10, 11n)).to.be.revertedWithCustomError(
        sys.oracleRouter,
        "MembersEnergyExceedsCharge"
      );
    });

    it("the community's statement is signed: a relayer cannot lower it", async () => {
      const sys = await setup();
      await addParticipant(sys, "neighbour", "MaLo-2");
      const p = makePacket({
        deviceId: sys.deviceId,
        kwhAmount: 50n * KWH,
        storageCapacity: 100n * KWH,
        chargeLevelPercent: 50,
        cumulativeCycles: 1,
        timestamp: await time.latest(),
      });
      const ds = await signDevice(p, sys.device);
      const vs = await signVppWithOrigin(p, ds, 50n * KWH, sys.vppCloud);
      await expect(sys.oracleRouter.submitMeasurementWithOrigin(p, 0n, ds, vs)).to.be.revertedWithCustomError(
        sys.oracleRouter,
        "InvalidVPPSignature"
      );
    });

    it("one packet cannot be replayed through the other entry point", async () => {
      const sys = await setup();
      await addParticipant(sys, "neighbour", "MaLo-2");
      const p = makePacket({
        deviceId: sys.deviceId,
        kwhAmount: 50n * KWH,
        storageCapacity: 100n * KWH,
        chargeLevelPercent: 50,
        cumulativeCycles: 1,
        timestamp: await time.latest(),
      });
      const ds = await signDevice(p, sys.device);
      await sys.oracleRouter.submitMeasurementWithOrigin(p, 50n * KWH, ds, await signVppWithOrigin(p, ds, 50n * KWH, sys.vppCloud));
      await expect(
        sys.oracleRouter.submitMeasurement(p, ds, await signVpp(p, ds, sys.vppCloud))
      ).to.be.revertedWithCustomError(sys.oracleRouter, "DuplicateMeasurement");
    });
  });
});
