// Variant A (Mag 12.11.2026): a battery's peak does not rise while its community is too small.
// Upgrades MintingEngine (with the one-time peak restore) and OracleRouter together:
// the call between them gained a parameter.
// Usage: npx hardhat run --network arbitrumSepolia scripts/upgrade-variant-a.ts
import fs from "fs";
import path from "path";
import { ethers, network, upgrades } from "hardhat";

// kita (Darmstadt): InitialChargeRegistered 16.6 kWh at block 326668687; its peak rose to 20 kWh
// on 10.11 while the community had one participant.
const RESTORE: [string, bigint][] = [[ethers.id("pilot:darmstadt:kita"), ethers.parseEther("16.6")]];

async function main() {
  const file = path.resolve(__dirname, `../deployments/${network.name}.json`);
  const book = JSON.parse(fs.readFileSync(file, "utf-8"));
  const engineAddr = book.contracts.MintingEngine;
  const routerAddr = book.contracts.OracleRouter;
  const engine0 = await ethers.getContractAt("MintingEngine", engineAddr);
  for (const [id] of RESTORE) console.log("peak before", id, ethers.formatEther(await engine0.deviceMaxHeld(id)));

  const E = await ethers.getContractFactory("MintingEngine");
  await (await upgrades.upgradeProxy(engineAddr, E, {
    call: { fn: "restorePeaksOutsideCommunity", args: [RESTORE.map((r) => r[0]), RESTORE.map((r) => r[1])] },
  })).waitForDeployment();
  console.log("engine upgraded");
  const R = await ethers.getContractFactory("OracleRouter");
  await (await upgrades.upgradeProxy(routerAddr, R)).waitForDeployment();
  console.log("router upgraded");

  for (const [id] of RESTORE) console.log("peak after", id, ethers.formatEther(await engine0.deviceMaxHeld(id)));
  book.implementations.MintingEngine = await upgrades.erc1967.getImplementationAddress(engineAddr);
  book.implementations.OracleRouter = await upgrades.erc1967.getImplementationAddress(routerAddr);
  book.lastUpgradeAt = new Date().toISOString();
  fs.writeFileSync(file, JSON.stringify(book, null, 2));
  fs.writeFileSync(path.resolve(__dirname, "../deployments/latest.json"), JSON.stringify(book, null, 2));
  console.log(book.implementations);
}
main().catch((e) => { console.error(e); process.exit(1); });
