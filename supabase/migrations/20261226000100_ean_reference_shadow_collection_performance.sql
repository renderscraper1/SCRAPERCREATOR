-- Give normalized-URL joins a leading-key index.
-- The reference corpus primary key starts with source_blob_sha, but the
-- read-only shadow benchmark and campaign exclusion join on normalized_url.
-- A dedicated index avoids repeated scans of the composite primary key.

CREATE INDEX IF NOT EXISTS ean_reference_corpus_normalized_url_source_idx
  ON private.ean_reference_corpus (normalized_url, source_blob_sha);

COMMENT ON INDEX private.ean_reference_corpus_normalized_url_source_idx IS
  'Supports exact normalized URL joins from shadow extraction observations and bounded EAN campaign exclusion.';
