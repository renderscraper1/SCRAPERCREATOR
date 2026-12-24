import { expect, test } from "@playwright/test";
import { isClusterDomainEnabled } from "../supabase/functions/_shared/cluster-gates.ts";

test("global distributed mode routes every valid domain", () => {
  expect(isClusterDomainEnabled({ distributed_enabled: true }, "unseen.example")).toBe(true);
});

test("canary mode only permits explicitly allowlisted normalized domains", () => {
  const config = {
    distributed_enabled: false,
    canary_enabled: true,
    canary_domains: ["www.Store.Example.", "second.example"],
  };
  expect(isClusterDomainEnabled(config, "https://store.example/products/a")).toBe(true);
  expect(isClusterDomainEnabled(config, "second.example")).toBe(true);
  expect(isClusterDomainEnabled(config, "third.example")).toBe(false);
});

test("canary mode is fail-closed for malformed domains and disabled config", () => {
  expect(isClusterDomainEnabled({ distributed_enabled: false, canary_enabled: false, canary_domains: ["store.example"] }, "store.example")).toBe(false);
  expect(isClusterDomainEnabled({ distributed_enabled: false, canary_enabled: true, canary_domains: ["store.example"] }, "javascript://store.example")).toBe(false);
  expect(isClusterDomainEnabled({ distributed_enabled: false, canary_enabled: true, canary_domains: ["store.example"] }, "not a domain")).toBe(false);
  expect(isClusterDomainEnabled({ distributed_enabled: false, canary_enabled: true, canary_domains: ["bad domain", null] }, "store.example")).toBe(false);
});
