import { isClusterDomainEnabled } from "./cluster-gates.ts";

function assert(condition: boolean, message: string): void {
  if (!condition) throw new Error(message);
}

Deno.test("global distributed mode enables valid domains", () => {
  assert(
    isClusterDomainEnabled({ distributed_enabled: true }, "unseen.example"),
    "global mode should enable any valid domain",
  );
});

Deno.test("canary mode normalizes and restricts its allowlist", () => {
  const config = {
    distributed_enabled: false,
    canary_enabled: true,
    canary_domains: ["www.Store.Example.", "second.example"],
  };
  assert(
    isClusterDomainEnabled(config, "https://store.example/products/a"),
    "www/case/path aliases should map to the allowlisted domain",
  );
  assert(isClusterDomainEnabled(config, "second.example"), "second canary domain should be enabled");
  assert(!isClusterDomainEnabled(config, "third.example"), "unlisted domain must be rejected");
});

Deno.test("canary mode fails closed for malformed domains and disabled mode", () => {
  assert(
    !isClusterDomainEnabled({ distributed_enabled: false, canary_enabled: false, canary_domains: ["store.example"] }, "store.example"),
    "disabled canary should reject",
  );
  assert(
    !isClusterDomainEnabled({ distributed_enabled: false, canary_enabled: true, canary_domains: ["store.example"] }, "javascript://store.example"),
    "non-http protocols should be rejected",
  );
  assert(
    !isClusterDomainEnabled({ distributed_enabled: false, canary_enabled: true, canary_domains: ["store.example"] }, "not a domain"),
    "malformed domains should be rejected",
  );
  assert(
    !isClusterDomainEnabled({ distributed_enabled: false, canary_enabled: true, canary_domains: ["bad domain", null] }, "store.example"),
    "malformed allowlist entries should not enable any domain",
  );
});
