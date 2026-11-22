// Below the charge on connection, a measured recharge mints (Mag 22.11.2026). Engine only; moves the
// three Darmstadt batteries onto the rule in the same transaction as the upgrade.
// initialAtJoin = their charge on connection as the chain holds it; lowestSince = lowest charge they
// reported after connection (hq.pilot_readings, every 15 min), in whole percent as the contract counts.
// Usage: npx hardhat run --network arbitrumSepolia scripts/upgrade-below-start.ts
import fs from "fs";
import path from "path";
import { ethers, network, upgrades } from "hardhat";

const kwh = (x: string) => ethers.parseEther(x);
const DEVICES = [
  { name: "kita", initialAtJoin: kwh("16.6"), lowestSince: kwh("0") },
  { name: "mw14", initialAtJoin: kwh("0.096"), lowestSince: kwh("0") },
  { name: "zendure", initialAtJoin: kwh("4.0608"), lowestSince: kwh("0.864") }, // 10% of 8.64
];

async function main() {
  const file = path.resolve(__dirname, `../deployments/${network.name}.json`);
  const book = JSON.parse(fs.readFileSync(file, "utf-8"));
  const addr = book.contracts.MintingEngine;
  const e = await ethers.getContractAt("MintingEngine", addr);
  const ids = DEVICES.map((d) => ethers.id(`pilot:darmstadt:${d.name}`));
  for (const [i, id] of ids.entries()) console.log(DEVICES[i].name, "mark before", ethers.formatEther(await e.deviceMaxHeld(id)));
  if (process.env.DRY) { await upgrades.validateUpgrade(addr, await ethers.getContractFactory("MintingEngine")); console.log("storage layout: compatible"); return; }
  const F = await ethers.getContractFactory("MintingEngine");
  await (await upgrades.upgradeProxy(addr, F, {
    call: { fn: "setInitialCharges", args: [ids, DEVICES.map((d) => d.initialAtJoin), DEVICES.map((d) => d.lowestSince)] },
  })).waitForDeployment();
  for (const [i, id] of ids.entries()) console.log(DEVICES[i].name, "mark after", ethers.formatEther(await e.deviceMaxHeld(id)), "initial part", ethers.formatEther(await e.deviceInitialUncovered(id)));
  book.implementations.MintingEngine = await upgrades.erc1967.getImplementationAddress(addr);
  book.lastUpgradeAt = new Date().toISOString();
  fs.writeFileSync(file, JSON.stringify(book, null, 2));
  fs.writeFileSync(path.resolve(__dirname, "../deployments/latest.json"), JSON.stringify(book, null, 2));
  console.log("engine impl", book.implementations.MintingEngine);
}
main().catch((err) => { console.error(err); process.exit(1); });
