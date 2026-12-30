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

function toHex(bytes: Uint8Array): string {
  return Array.from(bytes, (value) => value.toString(16).padStart(2, "0")).join("");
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

    // Construct the protocol domain separator as bytes, not as an escaped text suffix.
    const domainV1Prefix = encoder.encode("SCRAPERCREATOR:BRIDGE_RECEIPT_ENVELOPE_V1");
    const domainV1 = concatBytes(domainV1Prefix, Uint8Array.of(0));
    const domainV2 = concatBytes(
      encoder.encode("SCRAPERCREATOR:BRIDGE_RECEIPT_ENVELOPE_V2"),
      Uint8Array.of(0),
    );
    const literalBackslashZero = encoder.encode(
      "SCRAPERCREATOR:BRIDGE_RECEIPT_ENVELOPE_V1" +
      String.fromCharCode(0x5c) + "0",
    );
    const domainV1Hex = toHex(domainV1);
    const domainSeparatorTerminalByteIsNul = domainV1[domainV1.length - 1] === 0;
    const domainSeparatorHexMatchesContract =
      domainV1Hex === "5343524150455243524541544f523a4252494447455f524543454950545f454e56454c4f50455f563100";
    const literalBackslashZeroRejected =
      !equalBytes(domainV1, literalBackslashZero) &&
      literalBackslashZero[literalBackslashZero.length - 2] === 0x5c &&
      literalBackslashZero[literalBackslashZero.length - 1] === 0x30;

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
      domain_separator_terminal_byte_is_nul: domainSeparatorTerminalByteIsNul,
      domain_separator_hex_matches_contract: domainSeparatorHexMatchesContract,
      literal_backslash_zero_rejected: literalBackslashZeroRejected,
    };

    const failedChecks = Object.entries(checks)
      .filter(([, passed]) => passed !== true)
      .map(([name]) => name);

    return Response.json({
      status: failedChecks.length === 0 ? "PASS" : "FAIL",
      runtime: Deno.version,
      algorithm: "Ed25519",
      domain_separator_hex: domainV1Hex,
      private_pkcs8_bytes: privatePkcs8.byteLength,
      public_spki_bytes: publicSpki.byteLength,
      signature_bytes: signature.byteLength,
      checks,
      failed_checks: failedChecks,
      keys_persisted: false,
      external_network_calls: 0,
      jcs_tested: false,
      strict_json_parser_tested: false,
      cross_project_transport_tested: false,
    }, { status: failedChecks.length === 0 ? 200 : 500 });
  } catch (error) {
    console.error("Ed25519 runtime POC failed:", error);
    return Response.json({
      status: "FAIL",
      error: error instanceof Error ? error.message : String(error),
    }, { status: 500 });
  }
});
