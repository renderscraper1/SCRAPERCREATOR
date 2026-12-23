import { digestToUuid } from "./deterministic-uuid.ts";

const UUID_V8_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-8[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

Deno.test("digestToUuid emits RFC 9562 UUIDv8 identifiers for every version/variant nibble", () => {
  const hexDigits = "0123456789abcdef";
  for (const versionNibble of hexDigits) {
    for (const variantNibble of hexDigits) {
      const digest = Array.from({ length: 64 }, () => "0");
      digest[12] = versionNibble;
      digest[16] = variantNibble;
      const id = digestToUuid(digest.join(""));
      if (!UUID_V8_PATTERN.test(id)) {
        throw new Error("invalid UUIDv8 for source nibbles " + versionNibble + variantNibble + ": " + id);
      }
      if (id[14] !== "8") throw new Error("UUID version nibble was not normalized");
      const expectedVariant = ((Number.parseInt(variantNibble, 16) & 0x3) | 0x8).toString(16);
      if (id[19] !== expectedVariant) throw new Error("UUID variant bits were not preserved correctly");
    }
  }
});

Deno.test("digestToUuid is deterministic and retains distinct digest identity", () => {
  const first = "0123456789abcdef".repeat(4);
  const second = "fedcba9876543210".repeat(4);
  const firstId = digestToUuid(first);
  if (digestToUuid(first) !== firstId) throw new Error("same digest produced different batch IDs");
  if (digestToUuid(second) === firstId) throw new Error("different digests collided in fixture");
  if (!UUID_V8_PATTERN.test(firstId)) throw new Error("deterministic id is not a valid UUIDv8");
});

Deno.test("digestToUuid rejects malformed SHA-256 inputs", () => {
  for (const invalid of ["", "abc", "g".repeat(64), "a".repeat(63), "a".repeat(65)]) {
    let rejected = false;
    try {
      digestToUuid(invalid);
    } catch (error) {
      rejected = error instanceof Error && error.message === "sha256_hex_required";
    }
    if (!rejected) throw new Error("malformed digest was accepted: " + invalid);
  }
});
