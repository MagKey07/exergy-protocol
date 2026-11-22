// Mark = covered charge (Mag 12.11.2026): the mark rises by what a charge covered, not to the reading,
// so notes do not depend on the order of charges. Engine only; puts kita on the rule atomically.
// Usage: npx hardhat run --network arbitrumSepolia scripts/upgrade-covered-mark.ts
import fs from "fs";
import path from "path";
import { ethers, network, upgrades } from "hardhat";

const TRACK = [ethers.id("pilot:darmstadt:kita")];

async function main() {
  const file = path.resolve(__dirname, `../deployments/${network.name}.json`);
  const book = JSON.parse(fs.readFileSync(file, "utf-8"));
  const addr = book.contracts.MintingEngine;
  const e = await ethers.getContractAt("MintingEngine", addr);
  for (const id of TRACK) console.log("mark before", ethers.formatEther(await e.deviceMaxHeld(id)));
  const F = await ethers.getContractFactory("MintingEngine");
  await (await upgrades.upgradeProxy(addr, F, { call: { fn: "trackPeaks", args: [TRACK] } })).waitForDeployment();
  for (const id of TRACK) console.log("mark after", ethers.formatEther(await e.deviceMaxHeld(id)));
  book.implementations.MintingEngine = await upgrades.erc1967.getImplementationAddress(addr);
  book.lastUpgradeAt = new Date().toISOString();
  fs.writeFileSync(file, JSON.stringify(book, null, 2));
  fs.writeFileSync(path.resolve(__dirname, "../deployments/latest.json"), JSON.stringify(book, null, 2));
  console.log("engine impl", book.implementations.MintingEngine);
}
main().catch((err) => { console.error(err); process.exit(1); });
