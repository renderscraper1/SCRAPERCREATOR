// Format a SHA-256 digest as an RFC 9562 UUIDv8 for idempotent batch identity.
// UUIDv8 reserves the version and variant bits; the remaining 122 bits retain
// deterministic digest material. This is not a security token.
export function digestToUuid(hex: string): string {
  if (!/^[0-9a-f]{64}$/i.test(hex)) {
    throw new Error("sha256_hex_required");
  }

  const chars = hex.slice(0, 32).toLowerCase().split("");
  chars[12] = "8";
  chars[16] = ((Number.parseInt(chars[16], 16) & 0x3) | 0x8).toString(16);

  const value = chars.join("");
  return value.slice(0, 8) + "-" +
    value.slice(8, 12) + "-" +
    value.slice(12, 16) + "-" +
    value.slice(16, 20) + "-" +
    value.slice(20, 32);
}
