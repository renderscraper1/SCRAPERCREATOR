#!/usr/bin/env node
import { readFileSync } from "node:fs";

const file = process.argv[2] || "urls_con_ean_verificado (1).json";
const source = JSON.parse(readFileSync(file, "utf8"));
const rows = source.todas_las_urls_verificadas || [];

function validGtin(value) {
  const code = String(value || "").replace(/\D/g, "");
  if (!/^(?:\d{8}|\d{12}|\d{13}|\d{14})$/.test(code)) return false;
  let sum = 0;
  let weight = 3;
  for (let i = code.length - 2; i >= 0; i--) {
    sum += Number(code[i]) * weight;
    weight = weight === 3 ? 1 : 3;
  }
  return (10 - (sum % 10)) % 10 === Number(code.at(-1));
}

const invalid = rows.filter((row) => !validGtin(row.ean_buscado));
const platforms = Object.fromEntries(
  [...rows.reduce((map, row) => {
    const platform = row.plataforma || "unknown";
    map.set(platform, (map.get(platform) || 0) + 1);
    return map;
  }, new Map())].sort((a,b) => b[1] - a[1])
);

console.log(JSON.stringify({
  checked: rows.length,
  valid: rows.length - invalid.length,
  invalid: invalid.length,
  platforms,
  invalidSamples: invalid.slice(0, 10).map(({url, ean_buscado}) => ({url, ean: ean_buscado}))
}, null, 2));

if (invalid.length) process.exitCode = 1;
