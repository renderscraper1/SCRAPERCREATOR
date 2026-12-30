const encoder = new TextEncoder();

function concatBytes(...parts: Uint8Array[]): Uint8Array {
  const total = parts.reduce((sum, part) => sum + part.length, 0);
  const result = new Uint8Array(total);
  let offset = 0;
  for (const part of parts) {
    result.set(part, offset);
    offset += part.length;
  }
  return result;
}

function equalBytes(left: Uint8Array, right: Uint8Array): boolean {
  return left.length === right.length &&
    left.every((value, index) => value === right[index]);
}

Deno.serve(async () => {
  try {
    const subtle = crypto.subtle;
    const generated = await subtle.generateKey(
      { name: "Ed25519" },
      true,
      ["sign", "verify"],
    ) as CryptoKeyPair;

    const privatePkcs8 = await subtle.exportKey("pkcs8", generated.privateKey);
    const publicSpki = await subtle.exportKey("spki", generated.publicKey);

    const privateKey = await subtle.importKey(
      "pkcs8",
      privatePkcs8,
      { name: "Ed25519" },
      false,
      ["sign"],
    );
    const publicKey = await subtle.importKey(
      "spki",
      publicSpki,
      { name: "Ed25519" },
      false,
      ["verify"],
    );

    const domainV1 = encoder.encode("SCRAPERCREATOR:BRIDGE-RECEIPT:v1\\0");
    const domainV2 = encoder.encode("SCRAPERCREATOR:BRIDGE-RECEIPT:v2\\0");
    const message = encoder.encode(JSON.stringify({
      receipt_id: "poc-only",
      bridge_project_ref: "isolated-runtime-test",
      task_id: "SC-P2-ED25519-EDGE-POC",
      decision: "accept",
    }));
    const signedBytes = concatBytes(domainV1, message);
    const signature = new Uint8Array(
      await subtle.sign("Ed25519", privateKey, signedBytes),
    );
    const signatureAgain = new Uint8Array(
      await subtle.sign("Ed25519", privateKey, signedBytes),
    );

    const validSignature = await subtle.verify(
      "Ed25519",
      publicKey,
      signature,
      signedBytes,
    );
    const tamperedBytes = signedBytes.slice();
    tamperedBytes[tamperedBytes.length - 1] ^= 0x01;
    const tamperedPayloadRejected = !(await subtle.verify(
      "Ed25519",
      publicKey,
      signature,
      tamperedBytes,
    ));
    const wrongDomainRejected = !(await subtle.verify(
      "Ed25519",
      publicKey,
      signature,
      concatBytes(domainV2, message),
    ));

    const wrongPair = await subtle.generateKey(
      { name: "Ed25519" },
      true,
      ["sign", "verify"],
    ) as CryptoKeyPair;
    const wrongPublicKey = await subtle.importKey(
      "spki",
      await subtle.exportKey("spki", wrongPair.publicKey),
      { name: "Ed25519" },
      false,
      ["verify"],
    );
    const wrongPublicKeyRejected = !(await subtle.verify(
      "Ed25519",
      wrongPublicKey,
      signature,
      signedBytes,
    ));

    const checks = {
      private_key_imported_non_extractable: privateKey.extractable === false,
      private_key_sign_only: privateKey.usages.length === 1 &&
        privateKey.usages[0] === "sign",
      public_key_imported_non_extractable: publicKey.extractable === false,
      public_key_verify_only: publicKey.usages.length === 1 &&
        publicKey.usages[0] === "verify",
      signature_is_64_bytes: signature.byteLength === 64,
      valid_signature: validSignature,
      tampered_payload_rejected: tamperedPayloadRejected,
      wrong_domain_rejected: wrongDomainRejected,
      wrong_public_key_rejected: wrongPublicKeyRejected,
      deterministic_signature: equalBytes(signature, signatureAgain),
    };

    const failedChecks = Object.entries(checks)
      .filter(([, passed]) => passed !== true)
      .map(([name]) => name);

    return Response.json({
      status: failedChecks.length === 0 ? "PASS" : "FAIL",
      runtime: Deno.version,
      algorithm: "Ed25519",
      private_pkcs8_bytes: privatePkcs8.byteLength,
      public_spki_bytes: publicSpki.byteLength,
      signature_bytes: signature.byteLength,
      checks,
      failed_checks: failedChecks,
      keys_persisted: false,
      external_network_calls: 0,
    }, { status: failedChecks.length === 0 ? 200 : 500 });
  } catch (error) {
    console.error("Ed25519 runtime POC failed:", error);
    return Response.json({
      status: "FAIL",
      error: error instanceof Error ? error.message : String(error),
    }, { status: 500 });
  }
});
