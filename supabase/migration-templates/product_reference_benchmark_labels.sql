-- Private reference corpus, captured-page evidence and independently adjudicated field labels.
-- Additive only: does not modify product_extractions, queues, workers, cron or extraction selection.
-- The EAN identity label is deliberately separate from EAN visibility on the retailer page.

CREATE SCHEMA IF NOT EXISTS private;
GRANT USAGE ON SCHEMA private TO service_role;

CREATE TABLE IF NOT EXISTS private.product_reference_benchmark_manifests (
  manifest_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  manifest_key text NOT NULL UNIQUE
    CHECK (length(btrim(manifest_key)) BETWEEN 1 AND 128),
  source_blob_sha text NOT NULL
    CHECK (source_blob_sha ~ '^[0-9a-f]{40}$'),
  selection_version integer NOT NULL DEFAULT 1
    CHECK (selection_version > 0),
  selection_sha256 text NOT NULL
    CHECK (selection_sha256 ~ '^[0-9a-f]{64}$'),
  status text NOT NULL DEFAULT 'candidate'
    CHECK (status IN ('candidate', 'annotating', 'frozen', 'retired')),
  expected_page_count integer NOT NULL DEFAULT 0
    CHECK (expected_page_count >= 0),
  expected_domain_count integer NOT NULL DEFAULT 0
    CHECK (expected_domain_count >= 0),
  split_manifest jsonb NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(split_manifest) = 'object'),
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(metadata) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS private.product_reference_benchmark_pages (
  page_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  manifest_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_manifests(manifest_id) ON DELETE RESTRICT,
  normalized_url text NOT NULL
    CHECK (normalized_url ~ '^https?://[^[:space:]]+$'),
  reference_url text NOT NULL
    CHECK (reference_url ~ '^https?://[^[:space:]]+$'),
  root_domain text NOT NULL
    CHECK (length(btrim(root_domain)) BETWEEN 1 AND 253),
  platform_hint text,
  partition_name text NOT NULL
    CHECK (partition_name IN ('train', 'validation', 'holdout')),
  reference_gtin text
    CHECK (reference_gtin IS NULL OR reference_gtin ~ '^([0-9]{8}|[0-9]{12}|[0-9]{13}|[0-9]{14})$'),
  product_family_key text,
  variant_key text,
  variant_review_status text NOT NULL DEFAULT 'not_reviewed'
    CHECK (variant_review_status IN ('not_reviewed', 'confirmed', 'same_family_variant', 'ambiguous', 'not_applicable')),
  capture_status text NOT NULL DEFAULT 'pending'
    CHECK (capture_status IN ('pending', 'captured', 'blocked', 'failed', 'indeterminate')),
  final_url text,
  captured_at timestamptz,
  http_status integer
    CHECK (http_status IS NULL OR http_status BETWEEN 100 AND 599),
  page_sha256 text
    CHECK (page_sha256 IS NULL OR page_sha256 ~ '^[0-9a-f]{64}$'),
  robots_status text NOT NULL DEFAULT 'not_checked'
    CHECK (robots_status IN ('allowed', 'disallowed', 'unknown', 'not_checked')),
  capture_metadata jsonb NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(capture_metadata) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (manifest_id, normalized_url),
  CHECK (
    variant_review_status NOT IN ('confirmed', 'same_family_variant')
    OR product_family_key IS NOT NULL
  ),
  CHECK (final_url IS NULL OR final_url ~ '^https?://[^[:space:]]+

CREATE UNIQUE INDEX IF NOT EXISTS product_reference_benchmark_page_domain_gtin_uidx
  ON private.product_reference_benchmark_pages (manifest_id, root_domain, reference_gtin)
  WHERE reference_gtin IS NOT NULL;

CREATE INDEX IF NOT EXISTS product_reference_benchmark_pages_partition_idx
  ON private.product_reference_benchmark_pages (manifest_id, partition_name, root_domain);

CREATE INDEX IF NOT EXISTS product_reference_benchmark_pages_gtin_idx
  ON private.product_reference_benchmark_pages (manifest_id, reference_gtin)
  WHERE reference_gtin IS NOT NULL;

CREATE TABLE IF NOT EXISTS private.product_reference_field_annotations (
  annotation_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  page_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_pages(page_id) ON DELETE RESTRICT,
  field_name text NOT NULL
    CHECK (field_name IN (
      'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image',
      'ean_visible_on_page', 'product_gtin_identity'
    )),
  annotator_id text NOT NULL
    CHECK (length(btrim(annotator_id)) BETWEEN 1 AND 128),
  annotation_round smallint NOT NULL DEFAULT 1
    CHECK (annotation_round > 0),
  availability_status text NOT NULL
    CHECK (availability_status IN (
      'present', 'absent_not_published', 'not_applicable', 'indeterminate'
    )),
  observed_value jsonb,
  normalized_value jsonb,
  source_scope text NOT NULL
    CHECK (source_scope IN (
      'primary_product_page', 'retailer_category_page',
      'manufacturer_reference', 'authoritative_registry',
      'ean_reference_corpus', 'other_authoritative_source'
    )),
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text
    CHECK (evidence_page_sha256 IS NULL OR evidence_page_sha256 ~ '^[0-9a-f]{64}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  UNIQUE (page_id, field_name, annotator_id, annotation_round),
  CHECK (
    (availability_status = 'present' AND observed_value IS NOT NULL)
    OR
    (availability_status <> 'present' AND observed_value IS NULL)
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR source_scope = 'primary_product_page'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR source_scope IN (
      'manufacturer_reference', 'authoritative_registry', 'ean_reference_corpus'
    )
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR availability_status <> 'present'
    OR jsonb_typeof(observed_value) = 'boolean'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR availability_status <> 'present'
    OR (
      jsonb_typeof(observed_value) = 'string'
      AND observed_value #>> '{}' ~ '^([0-9]{8}|[0-9]{12}|[0-9]{13}|[0-9]{14})
  ON private.product_reference_field_annotations (page_id, field_name);

CREATE TABLE IF NOT EXISTS private.product_reference_field_labels (
  page_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_pages(page_id) ON DELETE RESTRICT,
  field_name text NOT NULL
    CHECK (field_name IN (
      'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image',
      'ean_visible_on_page', 'product_gtin_identity'
    )),
  availability_status text NOT NULL
    CHECK (availability_status IN (
      'present', 'absent_not_published', 'not_applicable', 'indeterminate'
    )),
  reference_value jsonb,
  normalized_value jsonb,
  source_scope text NOT NULL
    CHECK (source_scope IN (
      'primary_product_page', 'retailer_category_page',
      'manufacturer_reference', 'authoritative_registry',
      'ean_reference_corpus', 'other_authoritative_source'
    )),
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text
    CHECK (evidence_page_sha256 IS NULL OR evidence_page_sha256 ~ '^[0-9a-f]{64}$'),
  annotation_count smallint NOT NULL
    CHECK (annotation_count > 0),
  adjudication_status text NOT NULL
    CHECK (adjudication_status IN ('single_review', 'dual_agreement', 'adjudicated')),
  adjudicator_id text,
  adjudicated_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (page_id, field_name),
  CHECK (
    (availability_status = 'present' AND reference_value IS NOT NULL)
    OR
    (availability_status <> 'present' AND reference_value IS NULL)
  ),
  CHECK (
    adjudication_status <> 'adjudicated'
    OR nullif(btrim(adjudicator_id), '') IS NOT NULL
  ),
  CHECK (
    (adjudication_status = 'single_review' AND annotation_count = 1)
    OR (adjudication_status = 'dual_agreement' AND annotation_count >= 2)
    OR (adjudication_status = 'adjudicated' AND annotation_count >= 2)
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR source_scope = 'primary_product_page'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR source_scope IN (
      'manufacturer_reference', 'authoritative_registry', 'ean_reference_corpus'
    )
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR availability_status <> 'present'
    OR jsonb_typeof(reference_value) = 'boolean'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR availability_status <> 'present'
    OR (
      jsonb_typeof(reference_value) = 'string'
      AND reference_value #>> '{}' ~ '^([0-9]{8}|[0-9]{12}|[0-9]{13}|[0-9]{14})

CREATE INDEX IF NOT EXISTS product_reference_field_labels_field_status_idx
  ON private.product_reference_field_labels (field_name, availability_status);

-- These private objects are usable only by the trusted service role.
-- RLS remains enabled as defense in depth; service_role has BYPASSRLS.
ALTER TABLE private.product_reference_benchmark_manifests ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_benchmark_pages ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_annotations ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_labels ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
FROM PUBLIC, anon, authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
TO service_role;

COMMENT ON TABLE private.product_reference_benchmark_manifests IS
  'Versioned candidate/frozen benchmark definitions. split_manifest stores deterministic domain/product assignment and source provenance.';
COMMENT ON TABLE private.product_reference_benchmark_pages IS
  'Canonical public product-page sample per manifest. Stores page hash and capture metadata, not full HTML.';
COMMENT ON TABLE private.product_reference_field_annotations IS
  'Blind, individual annotator observations for product fields; one row per page/field/annotator/round.';
COMMENT ON TABLE private.product_reference_field_labels IS
  'Single adjudicated reference label per page/field with explicit present/absent/not-applicable/indeterminate status. EAN visibility and product GTIN identity are separate fields.';
),
  CHECK (
    capture_status <> 'captured'
    OR (
      final_url IS NOT NULL
      AND captured_at IS NOT NULL
      AND page_sha256 IS NOT NULL
      AND robots_status = 'allowed'
    )
  )
);

CREATE UNIQUE INDEX IF NOT EXISTS product_reference_benchmark_page_domain_gtin_uidx
  ON private.product_reference_benchmark_pages (manifest_id, root_domain, reference_gtin)
  WHERE reference_gtin IS NOT NULL;

CREATE INDEX IF NOT EXISTS product_reference_benchmark_pages_partition_idx
  ON private.product_reference_benchmark_pages (manifest_id, partition_name, root_domain);

CREATE INDEX IF NOT EXISTS product_reference_benchmark_pages_gtin_idx
  ON private.product_reference_benchmark_pages (manifest_id, reference_gtin)
  WHERE reference_gtin IS NOT NULL;

CREATE TABLE IF NOT EXISTS private.product_reference_field_annotations (
  annotation_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  page_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_pages(page_id) ON DELETE RESTRICT,
  field_name text NOT NULL
    CHECK (field_name IN (
      'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image',
      'ean_visible_on_page', 'product_gtin_identity'
    )),
  annotator_id text NOT NULL
    CHECK (length(btrim(annotator_id)) BETWEEN 1 AND 128),
  annotation_round smallint NOT NULL DEFAULT 1
    CHECK (annotation_round > 0),
  availability_status text NOT NULL
    CHECK (availability_status IN (
      'present', 'absent_not_published', 'not_applicable', 'indeterminate'
    )),
  observed_value jsonb,
  normalized_value jsonb,
  source_scope text NOT NULL
    CHECK (source_scope IN (
      'primary_product_page', 'retailer_category_page',
      'manufacturer_reference', 'authoritative_registry',
      'ean_reference_corpus', 'other_authoritative_source'
    )),
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text
    CHECK (evidence_page_sha256 IS NULL OR evidence_page_sha256 ~ '^[0-9a-f]{64}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  UNIQUE (page_id, field_name, annotator_id, annotation_round),
  CHECK (
    (availability_status = 'present' AND observed_value IS NOT NULL)
    OR
    (availability_status <> 'present' AND observed_value IS NULL)
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR source_scope = 'primary_product_page'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR source_scope IN (
      'manufacturer_reference', 'authoritative_registry', 'ean_reference_corpus'
    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_annotations_page_idx
  ON private.product_reference_field_annotations (page_id, field_name);

CREATE TABLE IF NOT EXISTS private.product_reference_field_labels (
  page_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_pages(page_id) ON DELETE RESTRICT,
  field_name text NOT NULL
    CHECK (field_name IN (
      'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image',
      'ean_visible_on_page', 'product_gtin_identity'
    )),
  availability_status text NOT NULL
    CHECK (availability_status IN (
      'present', 'absent_not_published', 'not_applicable', 'indeterminate'
    )),
  reference_value jsonb,
  normalized_value jsonb,
  source_scope text NOT NULL
    CHECK (source_scope IN (
      'primary_product_page', 'retailer_category_page',
      'manufacturer_reference', 'authoritative_registry',
      'ean_reference_corpus', 'other_authoritative_source'
    )),
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text
    CHECK (evidence_page_sha256 IS NULL OR evidence_page_sha256 ~ '^[0-9a-f]{64}$'),
  annotation_count smallint NOT NULL
    CHECK (annotation_count > 0),
  adjudication_status text NOT NULL
    CHECK (adjudication_status IN ('single_review', 'dual_agreement', 'adjudicated')),
  adjudicator_id text,
  adjudicated_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (page_id, field_name),
  CHECK (
    (availability_status = 'present' AND reference_value IS NOT NULL)
    OR
    (availability_status <> 'present' AND reference_value IS NULL)
  ),
  CHECK (
    adjudication_status <> 'adjudicated'
    OR nullif(btrim(adjudicator_id), '') IS NOT NULL
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR source_scope = 'primary_product_page'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR source_scope IN (
      'manufacturer_reference', 'authoritative_registry', 'ean_reference_corpus'
    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_labels_field_status_idx
  ON private.product_reference_field_labels (field_name, availability_status);

-- These private objects are usable only by the trusted service role.
-- RLS remains enabled as defense in depth; service_role has BYPASSRLS.
ALTER TABLE private.product_reference_benchmark_manifests ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_benchmark_pages ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_annotations ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_labels ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
FROM PUBLIC, anon, authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
TO service_role;

COMMENT ON TABLE private.product_reference_benchmark_manifests IS
  'Versioned candidate/frozen benchmark definitions. split_manifest stores deterministic domain/product assignment and source provenance.';
COMMENT ON TABLE private.product_reference_benchmark_pages IS
  'Canonical public product-page sample per manifest. Stores page hash and capture metadata, not full HTML.';
COMMENT ON TABLE private.product_reference_field_annotations IS
  'Blind, individual annotator observations for product fields; one row per page/field/annotator/round.';
COMMENT ON TABLE private.product_reference_field_labels IS
  'Single adjudicated reference label per page/field with explicit present/absent/not-applicable/indeterminate status. EAN visibility and product GTIN identity are separate fields.';

    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_annotations_page_idx
  ON private.product_reference_field_annotations (page_id, field_name);

CREATE TABLE IF NOT EXISTS private.product_reference_field_labels (
  page_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_pages(page_id) ON DELETE RESTRICT,
  field_name text NOT NULL
    CHECK (field_name IN (
      'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image',
      'ean_visible_on_page', 'product_gtin_identity'
    )),
  availability_status text NOT NULL
    CHECK (availability_status IN (
      'present', 'absent_not_published', 'not_applicable', 'indeterminate'
    )),
  reference_value jsonb,
  normalized_value jsonb,
  source_scope text NOT NULL
    CHECK (source_scope IN (
      'primary_product_page', 'retailer_category_page',
      'manufacturer_reference', 'authoritative_registry',
      'ean_reference_corpus', 'other_authoritative_source'
    )),
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text
    CHECK (evidence_page_sha256 IS NULL OR evidence_page_sha256 ~ '^[0-9a-f]{64}$'),
  annotation_count smallint NOT NULL
    CHECK (annotation_count > 0),
  adjudication_status text NOT NULL
    CHECK (adjudication_status IN ('single_review', 'dual_agreement', 'adjudicated')),
  adjudicator_id text,
  adjudicated_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (page_id, field_name),
  CHECK (
    (availability_status = 'present' AND reference_value IS NOT NULL)
    OR
    (availability_status <> 'present' AND reference_value IS NULL)
  ),
  CHECK (
    adjudication_status <> 'adjudicated'
    OR nullif(btrim(adjudicator_id), '') IS NOT NULL
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR source_scope = 'primary_product_page'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR source_scope IN (
      'manufacturer_reference', 'authoritative_registry', 'ean_reference_corpus'
    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_labels_field_status_idx
  ON private.product_reference_field_labels (field_name, availability_status);

-- These private objects are usable only by the trusted service role.
-- RLS remains enabled as defense in depth; service_role has BYPASSRLS.
ALTER TABLE private.product_reference_benchmark_manifests ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_benchmark_pages ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_annotations ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_labels ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
FROM PUBLIC, anon, authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
TO service_role;

COMMENT ON TABLE private.product_reference_benchmark_manifests IS
  'Versioned candidate/frozen benchmark definitions. split_manifest stores deterministic domain/product assignment and source provenance.';
COMMENT ON TABLE private.product_reference_benchmark_pages IS
  'Canonical public product-page sample per manifest. Stores page hash and capture metadata, not full HTML.';
COMMENT ON TABLE private.product_reference_field_annotations IS
  'Blind, individual annotator observations for product fields; one row per page/field/annotator/round.';
COMMENT ON TABLE private.product_reference_field_labels IS
  'Single adjudicated reference label per page/field with explicit present/absent/not-applicable/indeterminate status. EAN visibility and product GTIN identity are separate fields.';
),
  CHECK (
    capture_status <> 'captured'
    OR (
      final_url IS NOT NULL
      AND captured_at IS NOT NULL
      AND page_sha256 IS NOT NULL
      AND robots_status = 'allowed'
    )
  )
);

CREATE UNIQUE INDEX IF NOT EXISTS product_reference_benchmark_page_domain_gtin_uidx
  ON private.product_reference_benchmark_pages (manifest_id, root_domain, reference_gtin)
  WHERE reference_gtin IS NOT NULL;

CREATE INDEX IF NOT EXISTS product_reference_benchmark_pages_partition_idx
  ON private.product_reference_benchmark_pages (manifest_id, partition_name, root_domain);

CREATE INDEX IF NOT EXISTS product_reference_benchmark_pages_gtin_idx
  ON private.product_reference_benchmark_pages (manifest_id, reference_gtin)
  WHERE reference_gtin IS NOT NULL;

CREATE TABLE IF NOT EXISTS private.product_reference_field_annotations (
  annotation_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  page_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_pages(page_id) ON DELETE RESTRICT,
  field_name text NOT NULL
    CHECK (field_name IN (
      'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image',
      'ean_visible_on_page', 'product_gtin_identity'
    )),
  annotator_id text NOT NULL
    CHECK (length(btrim(annotator_id)) BETWEEN 1 AND 128),
  annotation_round smallint NOT NULL DEFAULT 1
    CHECK (annotation_round > 0),
  availability_status text NOT NULL
    CHECK (availability_status IN (
      'present', 'absent_not_published', 'not_applicable', 'indeterminate'
    )),
  observed_value jsonb,
  normalized_value jsonb,
  source_scope text NOT NULL
    CHECK (source_scope IN (
      'primary_product_page', 'retailer_category_page',
      'manufacturer_reference', 'authoritative_registry',
      'ean_reference_corpus', 'other_authoritative_source'
    )),
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text
    CHECK (evidence_page_sha256 IS NULL OR evidence_page_sha256 ~ '^[0-9a-f]{64}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  UNIQUE (page_id, field_name, annotator_id, annotation_round),
  CHECK (
    (availability_status = 'present' AND observed_value IS NOT NULL)
    OR
    (availability_status <> 'present' AND observed_value IS NULL)
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR source_scope = 'primary_product_page'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR source_scope IN (
      'manufacturer_reference', 'authoritative_registry', 'ean_reference_corpus'
    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_annotations_page_idx
  ON private.product_reference_field_annotations (page_id, field_name);

CREATE TABLE IF NOT EXISTS private.product_reference_field_labels (
  page_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_pages(page_id) ON DELETE RESTRICT,
  field_name text NOT NULL
    CHECK (field_name IN (
      'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image',
      'ean_visible_on_page', 'product_gtin_identity'
    )),
  availability_status text NOT NULL
    CHECK (availability_status IN (
      'present', 'absent_not_published', 'not_applicable', 'indeterminate'
    )),
  reference_value jsonb,
  normalized_value jsonb,
  source_scope text NOT NULL
    CHECK (source_scope IN (
      'primary_product_page', 'retailer_category_page',
      'manufacturer_reference', 'authoritative_registry',
      'ean_reference_corpus', 'other_authoritative_source'
    )),
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text
    CHECK (evidence_page_sha256 IS NULL OR evidence_page_sha256 ~ '^[0-9a-f]{64}$'),
  annotation_count smallint NOT NULL
    CHECK (annotation_count > 0),
  adjudication_status text NOT NULL
    CHECK (adjudication_status IN ('single_review', 'dual_agreement', 'adjudicated')),
  adjudicator_id text,
  adjudicated_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (page_id, field_name),
  CHECK (
    (availability_status = 'present' AND reference_value IS NOT NULL)
    OR
    (availability_status <> 'present' AND reference_value IS NULL)
  ),
  CHECK (
    adjudication_status <> 'adjudicated'
    OR nullif(btrim(adjudicator_id), '') IS NOT NULL
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR source_scope = 'primary_product_page'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR source_scope IN (
      'manufacturer_reference', 'authoritative_registry', 'ean_reference_corpus'
    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_labels_field_status_idx
  ON private.product_reference_field_labels (field_name, availability_status);

-- These private objects are usable only by the trusted service role.
-- RLS remains enabled as defense in depth; service_role has BYPASSRLS.
ALTER TABLE private.product_reference_benchmark_manifests ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_benchmark_pages ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_annotations ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_labels ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
FROM PUBLIC, anon, authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
TO service_role;

COMMENT ON TABLE private.product_reference_benchmark_manifests IS
  'Versioned candidate/frozen benchmark definitions. split_manifest stores deterministic domain/product assignment and source provenance.';
COMMENT ON TABLE private.product_reference_benchmark_pages IS
  'Canonical public product-page sample per manifest. Stores page hash and capture metadata, not full HTML.';
COMMENT ON TABLE private.product_reference_field_annotations IS
  'Blind, individual annotator observations for product fields; one row per page/field/annotator/round.';
COMMENT ON TABLE private.product_reference_field_labels IS
  'Single adjudicated reference label per page/field with explicit present/absent/not-applicable/indeterminate status. EAN visibility and product GTIN identity are separate fields.';

    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_labels_field_status_idx
  ON private.product_reference_field_labels (field_name, availability_status);

-- These private objects are usable only by the trusted service role.
-- RLS remains enabled as defense in depth; service_role has BYPASSRLS.
ALTER TABLE private.product_reference_benchmark_manifests ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_benchmark_pages ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_annotations ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_labels ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
FROM PUBLIC, anon, authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
TO service_role;

COMMENT ON TABLE private.product_reference_benchmark_manifests IS
  'Versioned candidate/frozen benchmark definitions. split_manifest stores deterministic domain/product assignment and source provenance.';
COMMENT ON TABLE private.product_reference_benchmark_pages IS
  'Canonical public product-page sample per manifest. Stores page hash and capture metadata, not full HTML.';
COMMENT ON TABLE private.product_reference_field_annotations IS
  'Blind, individual annotator observations for product fields; one row per page/field/annotator/round.';
COMMENT ON TABLE private.product_reference_field_labels IS
  'Single adjudicated reference label per page/field with explicit present/absent/not-applicable/indeterminate status. EAN visibility and product GTIN identity are separate fields.';
),
  CHECK (
    capture_status <> 'captured'
    OR (
      final_url IS NOT NULL
      AND captured_at IS NOT NULL
      AND page_sha256 IS NOT NULL
      AND robots_status = 'allowed'
    )
  )
);

CREATE UNIQUE INDEX IF NOT EXISTS product_reference_benchmark_page_domain_gtin_uidx
  ON private.product_reference_benchmark_pages (manifest_id, root_domain, reference_gtin)
  WHERE reference_gtin IS NOT NULL;

CREATE INDEX IF NOT EXISTS product_reference_benchmark_pages_partition_idx
  ON private.product_reference_benchmark_pages (manifest_id, partition_name, root_domain);

CREATE INDEX IF NOT EXISTS product_reference_benchmark_pages_gtin_idx
  ON private.product_reference_benchmark_pages (manifest_id, reference_gtin)
  WHERE reference_gtin IS NOT NULL;

CREATE TABLE IF NOT EXISTS private.product_reference_field_annotations (
  annotation_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  page_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_pages(page_id) ON DELETE RESTRICT,
  field_name text NOT NULL
    CHECK (field_name IN (
      'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image',
      'ean_visible_on_page', 'product_gtin_identity'
    )),
  annotator_id text NOT NULL
    CHECK (length(btrim(annotator_id)) BETWEEN 1 AND 128),
  annotation_round smallint NOT NULL DEFAULT 1
    CHECK (annotation_round > 0),
  availability_status text NOT NULL
    CHECK (availability_status IN (
      'present', 'absent_not_published', 'not_applicable', 'indeterminate'
    )),
  observed_value jsonb,
  normalized_value jsonb,
  source_scope text NOT NULL
    CHECK (source_scope IN (
      'primary_product_page', 'retailer_category_page',
      'manufacturer_reference', 'authoritative_registry',
      'ean_reference_corpus', 'other_authoritative_source'
    )),
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text
    CHECK (evidence_page_sha256 IS NULL OR evidence_page_sha256 ~ '^[0-9a-f]{64}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  UNIQUE (page_id, field_name, annotator_id, annotation_round),
  CHECK (
    (availability_status = 'present' AND observed_value IS NOT NULL)
    OR
    (availability_status <> 'present' AND observed_value IS NULL)
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR source_scope = 'primary_product_page'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR source_scope IN (
      'manufacturer_reference', 'authoritative_registry', 'ean_reference_corpus'
    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_annotations_page_idx
  ON private.product_reference_field_annotations (page_id, field_name);

CREATE TABLE IF NOT EXISTS private.product_reference_field_labels (
  page_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_pages(page_id) ON DELETE RESTRICT,
  field_name text NOT NULL
    CHECK (field_name IN (
      'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image',
      'ean_visible_on_page', 'product_gtin_identity'
    )),
  availability_status text NOT NULL
    CHECK (availability_status IN (
      'present', 'absent_not_published', 'not_applicable', 'indeterminate'
    )),
  reference_value jsonb,
  normalized_value jsonb,
  source_scope text NOT NULL
    CHECK (source_scope IN (
      'primary_product_page', 'retailer_category_page',
      'manufacturer_reference', 'authoritative_registry',
      'ean_reference_corpus', 'other_authoritative_source'
    )),
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text
    CHECK (evidence_page_sha256 IS NULL OR evidence_page_sha256 ~ '^[0-9a-f]{64}$'),
  annotation_count smallint NOT NULL
    CHECK (annotation_count > 0),
  adjudication_status text NOT NULL
    CHECK (adjudication_status IN ('single_review', 'dual_agreement', 'adjudicated')),
  adjudicator_id text,
  adjudicated_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (page_id, field_name),
  CHECK (
    (availability_status = 'present' AND reference_value IS NOT NULL)
    OR
    (availability_status <> 'present' AND reference_value IS NULL)
  ),
  CHECK (
    adjudication_status <> 'adjudicated'
    OR nullif(btrim(adjudicator_id), '') IS NOT NULL
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR source_scope = 'primary_product_page'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR source_scope IN (
      'manufacturer_reference', 'authoritative_registry', 'ean_reference_corpus'
    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_labels_field_status_idx
  ON private.product_reference_field_labels (field_name, availability_status);

-- These private objects are usable only by the trusted service role.
-- RLS remains enabled as defense in depth; service_role has BYPASSRLS.
ALTER TABLE private.product_reference_benchmark_manifests ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_benchmark_pages ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_annotations ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_labels ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
FROM PUBLIC, anon, authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
TO service_role;

COMMENT ON TABLE private.product_reference_benchmark_manifests IS
  'Versioned candidate/frozen benchmark definitions. split_manifest stores deterministic domain/product assignment and source provenance.';
COMMENT ON TABLE private.product_reference_benchmark_pages IS
  'Canonical public product-page sample per manifest. Stores page hash and capture metadata, not full HTML.';
COMMENT ON TABLE private.product_reference_field_annotations IS
  'Blind, individual annotator observations for product fields; one row per page/field/annotator/round.';
COMMENT ON TABLE private.product_reference_field_labels IS
  'Single adjudicated reference label per page/field with explicit present/absent/not-applicable/indeterminate status. EAN visibility and product GTIN identity are separate fields.';

    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_annotations_page_idx
  ON private.product_reference_field_annotations (page_id, field_name);

CREATE TABLE IF NOT EXISTS private.product_reference_field_labels (
  page_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_pages(page_id) ON DELETE RESTRICT,
  field_name text NOT NULL
    CHECK (field_name IN (
      'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image',
      'ean_visible_on_page', 'product_gtin_identity'
    )),
  availability_status text NOT NULL
    CHECK (availability_status IN (
      'present', 'absent_not_published', 'not_applicable', 'indeterminate'
    )),
  reference_value jsonb,
  normalized_value jsonb,
  source_scope text NOT NULL
    CHECK (source_scope IN (
      'primary_product_page', 'retailer_category_page',
      'manufacturer_reference', 'authoritative_registry',
      'ean_reference_corpus', 'other_authoritative_source'
    )),
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text
    CHECK (evidence_page_sha256 IS NULL OR evidence_page_sha256 ~ '^[0-9a-f]{64}$'),
  annotation_count smallint NOT NULL
    CHECK (annotation_count > 0),
  adjudication_status text NOT NULL
    CHECK (adjudication_status IN ('single_review', 'dual_agreement', 'adjudicated')),
  adjudicator_id text,
  adjudicated_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (page_id, field_name),
  CHECK (
    (availability_status = 'present' AND reference_value IS NOT NULL)
    OR
    (availability_status <> 'present' AND reference_value IS NULL)
  ),
  CHECK (
    adjudication_status <> 'adjudicated'
    OR nullif(btrim(adjudicator_id), '') IS NOT NULL
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR source_scope = 'primary_product_page'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR source_scope IN (
      'manufacturer_reference', 'authoritative_registry', 'ean_reference_corpus'
    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_labels_field_status_idx
  ON private.product_reference_field_labels (field_name, availability_status);

-- These private objects are usable only by the trusted service role.
-- RLS remains enabled as defense in depth; service_role has BYPASSRLS.
ALTER TABLE private.product_reference_benchmark_manifests ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_benchmark_pages ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_annotations ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_labels ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
FROM PUBLIC, anon, authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
TO service_role;

COMMENT ON TABLE private.product_reference_benchmark_manifests IS
  'Versioned candidate/frozen benchmark definitions. split_manifest stores deterministic domain/product assignment and source provenance.';
COMMENT ON TABLE private.product_reference_benchmark_pages IS
  'Canonical public product-page sample per manifest. Stores page hash and capture metadata, not full HTML.';
COMMENT ON TABLE private.product_reference_field_annotations IS
  'Blind, individual annotator observations for product fields; one row per page/field/annotator/round.';
COMMENT ON TABLE private.product_reference_field_labels IS
  'Single adjudicated reference label per page/field with explicit present/absent/not-applicable/indeterminate status. EAN visibility and product GTIN identity are separate fields.';
),
  CHECK (
    capture_status <> 'captured'
    OR (
      final_url IS NOT NULL
      AND captured_at IS NOT NULL
      AND page_sha256 IS NOT NULL
      AND robots_status = 'allowed'
    )
  )
);

CREATE UNIQUE INDEX IF NOT EXISTS product_reference_benchmark_page_domain_gtin_uidx
  ON private.product_reference_benchmark_pages (manifest_id, root_domain, reference_gtin)
  WHERE reference_gtin IS NOT NULL;

CREATE INDEX IF NOT EXISTS product_reference_benchmark_pages_partition_idx
  ON private.product_reference_benchmark_pages (manifest_id, partition_name, root_domain);

CREATE INDEX IF NOT EXISTS product_reference_benchmark_pages_gtin_idx
  ON private.product_reference_benchmark_pages (manifest_id, reference_gtin)
  WHERE reference_gtin IS NOT NULL;

CREATE TABLE IF NOT EXISTS private.product_reference_field_annotations (
  annotation_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  page_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_pages(page_id) ON DELETE RESTRICT,
  field_name text NOT NULL
    CHECK (field_name IN (
      'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image',
      'ean_visible_on_page', 'product_gtin_identity'
    )),
  annotator_id text NOT NULL
    CHECK (length(btrim(annotator_id)) BETWEEN 1 AND 128),
  annotation_round smallint NOT NULL DEFAULT 1
    CHECK (annotation_round > 0),
  availability_status text NOT NULL
    CHECK (availability_status IN (
      'present', 'absent_not_published', 'not_applicable', 'indeterminate'
    )),
  observed_value jsonb,
  normalized_value jsonb,
  source_scope text NOT NULL
    CHECK (source_scope IN (
      'primary_product_page', 'retailer_category_page',
      'manufacturer_reference', 'authoritative_registry',
      'ean_reference_corpus', 'other_authoritative_source'
    )),
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text
    CHECK (evidence_page_sha256 IS NULL OR evidence_page_sha256 ~ '^[0-9a-f]{64}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  reviewed_at timestamptz,
  UNIQUE (page_id, field_name, annotator_id, annotation_round),
  CHECK (
    (availability_status = 'present' AND observed_value IS NOT NULL)
    OR
    (availability_status <> 'present' AND observed_value IS NULL)
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR source_scope = 'primary_product_page'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR source_scope IN (
      'manufacturer_reference', 'authoritative_registry', 'ean_reference_corpus'
    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_annotations_page_idx
  ON private.product_reference_field_annotations (page_id, field_name);

CREATE TABLE IF NOT EXISTS private.product_reference_field_labels (
  page_id uuid NOT NULL
    REFERENCES private.product_reference_benchmark_pages(page_id) ON DELETE RESTRICT,
  field_name text NOT NULL
    CHECK (field_name IN (
      'name', 'brand', 'category', 'subcategory',
      'price', 'currency', 'image',
      'ean_visible_on_page', 'product_gtin_identity'
    )),
  availability_status text NOT NULL
    CHECK (availability_status IN (
      'present', 'absent_not_published', 'not_applicable', 'indeterminate'
    )),
  reference_value jsonb,
  normalized_value jsonb,
  source_scope text NOT NULL
    CHECK (source_scope IN (
      'primary_product_page', 'retailer_category_page',
      'manufacturer_reference', 'authoritative_registry',
      'ean_reference_corpus', 'other_authoritative_source'
    )),
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text
    CHECK (evidence_page_sha256 IS NULL OR evidence_page_sha256 ~ '^[0-9a-f]{64}$'),
  annotation_count smallint NOT NULL
    CHECK (annotation_count > 0),
  adjudication_status text NOT NULL
    CHECK (adjudication_status IN ('single_review', 'dual_agreement', 'adjudicated')),
  adjudicator_id text,
  adjudicated_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (page_id, field_name),
  CHECK (
    (availability_status = 'present' AND reference_value IS NOT NULL)
    OR
    (availability_status <> 'present' AND reference_value IS NULL)
  ),
  CHECK (
    adjudication_status <> 'adjudicated'
    OR nullif(btrim(adjudicator_id), '') IS NOT NULL
  ),
  CHECK (
    field_name <> 'ean_visible_on_page'
    OR source_scope = 'primary_product_page'
  ),
  CHECK (
    field_name <> 'product_gtin_identity'
    OR source_scope IN (
      'manufacturer_reference', 'authoritative_registry', 'ean_reference_corpus'
    )
  )
);

CREATE INDEX IF NOT EXISTS product_reference_field_labels_field_status_idx
  ON private.product_reference_field_labels (field_name, availability_status);

-- These private objects are usable only by the trusted service role.
-- RLS remains enabled as defense in depth; service_role has BYPASSRLS.
ALTER TABLE private.product_reference_benchmark_manifests ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_benchmark_pages ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_annotations ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.product_reference_field_labels ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
FROM PUBLIC, anon, authenticated;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  private.product_reference_benchmark_manifests,
  private.product_reference_benchmark_pages,
  private.product_reference_field_annotations,
  private.product_reference_field_labels
TO service_role;

COMMENT ON TABLE private.product_reference_benchmark_manifests IS
  'Versioned candidate/frozen benchmark definitions. split_manifest stores deterministic domain/product assignment and source provenance.';
COMMENT ON TABLE private.product_reference_benchmark_pages IS
  'Canonical public product-page sample per manifest. Stores page hash and capture metadata, not full HTML.';
COMMENT ON TABLE private.product_reference_field_annotations IS
  'Blind, individual annotator observations for product fields; one row per page/field/annotator/round.';
COMMENT ON TABLE private.product_reference_field_labels IS
  'Single adjudicated reference label per page/field with explicit present/absent/not-applicable/indeterminate status. EAN visibility and product GTIN identity are separate fields.';
