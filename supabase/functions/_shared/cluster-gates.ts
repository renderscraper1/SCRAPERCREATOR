export type ClusterDispatchConfig = {
  distributed_enabled?: boolean;
  canary_enabled?: boolean;
  canary_domains?: unknown;
};

export function isClusterDomainEnabled(config: ClusterDispatchConfig, domainInput: string): boolean {
  if (config.distributed_enabled === true) return true;
  if (config.canary_enabled !== true || !Array.isArray(config.canary_domains)) return false;
  const normalize = (value: string): string => {
    const raw = String(value || "").trim();
    if (!raw) throw new Error("domain_required");
    const parsed = raw.includes("://") ? new URL(raw) : new URL("https://" + raw);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      throw new Error("invalid_domain_protocol");
    }
    const hostname = parsed.hostname.toLowerCase().replace(/\.$/, "").replace(/^www\./, "");
    if (!/^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(hostname)) {
      throw new Error("invalid_domain");
    }
    return hostname;
  };
  let target: string;
  try { target = normalize(domainInput); } catch { return false; }
  return config.canary_domains.some((value) => {
    try { return normalize(String(value)) === target; }
    catch { return false; }
  });
}
