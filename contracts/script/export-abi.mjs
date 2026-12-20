// Writes the ABI of each contract to abi/ from the output of `forge build`. With --check it only compares.
import { readFileSync, writeFileSync } from "node:fs";

const NAMES = [
  "VeltraVault",
  "VeltraVaultFactory",
  "UniswapV3Adapter",
  "VeltraLPVault",
  "VeltraLPVaultFactory",
  "VeltraTrenchVault",
  "VeltraTrenchFactory",
  "VeltraProbe",
];
const check = process.argv.includes("--check");
let stale = 0;

for (const name of NAMES) {
  const built = JSON.parse(readFileSync(new URL(`../out/${name}.sol/${name}.json`, import.meta.url), "utf8"));
  const text = `${JSON.stringify(built.abi, null, 2)}\n`;
  const file = new URL(`../../abi/${name}.json`, import.meta.url);
  if (!check) {
    writeFileSync(file, text);
    continue;
  }
  let saved = "";
  try {
    saved = readFileSync(file, "utf8").replaceAll("\r\n", "\n");
  } catch {}
  if (saved !== text) {
    console.error(`abi/${name}.json differs from the source. Run: node contracts/script/export-abi.mjs`);
    stale = 1;
  }
}
if (!stale) console.log(`${NAMES.length} ABIs ${check ? "match the source" : "written"}`);
process.exitCode = stale;
