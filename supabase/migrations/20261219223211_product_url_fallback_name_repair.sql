-- Repair product names that were incorrectly derived from terminal UUIDs.
-- This migration is intentionally narrow: only explicit URL-only fallback rows
-- with a UUID-shaped name, a terminal UUID path segment, and a simple ASCII
-- descriptive slug immediately before it are eligible.
--
-- Preserve the previous bad value and repair provenance in evidence. Do not
-- modify fetched_at, price, EAN, brand, category, status or global identity.

WITH source_rows AS (
  SELECT
    pe.id,
    pe.name AS legacy_name,
    pe.evidence,
    regexp_replace(
      split_part(split_part(pe.url, '#', 1), '?', 1),
      '^https?://[^/]+',
      '',
      'i'
    ) AS path
  FROM public.product_extractions pe
  WHERE pe.name ~* '^[0-9a-f]{8} [0-9a-f]{4} [0-9a-f]{4} [0-9a-f]{4} [0-9a-f]{12}$'
    AND pe.evidence -> 'name' ->> 'method' = 'product_url_slug'
    AND pe.evidence -> 'page_fetch_failure' ->> 'source' = 'url_only_fallback'
),
path_segments AS (
  SELECT
    id,
    legacy_name,
    evidence,
    array_remove(regexp_split_to_array(trim(both '/' FROM path), '/'), '') AS segments
  FROM source_rows
),
slug_candidates AS (
  SELECT
    id,
    legacy_name,
    evidence,
    segments[array_length(segments, 1) - 1] AS source_slug
  FROM path_segments
  WHERE array_length(segments, 1) >= 2
    AND segments[array_length(segments, 1)] ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
),
cleaned_slugs AS (
  SELECT
    id,
    legacy_name,
    evidence,
    regexp_replace(
      regexp_replace(source_slug, '^\d{3,10}[-_]', ''),
      '\.(html?|php|aspx?)$',
      '',
      'i'
    ) AS clean_slug
  FROM slug_candidates
  -- Keep the repair deliberately conservative. Percent-encoded, dotted,
  -- space-containing and otherwise ambiguous slugs are left untouched.
  WHERE source_slug ~ '^[A-Za-z0-9]+([-_][A-Za-z0-9]+)+$'
),
slug_words AS (
  SELECT
    s.id,
    s.legacy_name,
    s.evidence,
    w.word,
    w.ordinality
  FROM cleaned_slugs s
  CROSS JOIN LATERAL regexp_split_to_table(
    regexp_replace(s.clean_slug, '[-_]+', ' ', 'g'),
    '\s+'
  ) WITH ORDINALITY AS w(word, ordinality)
  WHERE w.word <> ''
),
repair_candidates AS (
  SELECT
    id,
    legacy_name,
    evidence,
    count(*) FILTER (WHERE word ~* '[a-z]') AS meaningful_word_count,
    string_agg(
      CASE
        WHEN word ~ '^[0-9]' THEN word
        ELSE upper(left(word, 1)) || substring(word FROM 2)
      END,
      ' ' ORDER BY ordinality
    ) AS repaired_name
  FROM slug_words
  GROUP BY id, legacy_name, evidence
),
repairable AS (
  SELECT *
  FROM repair_candidates
  WHERE meaningful_word_count >= 2
    AND NULLIF(btrim(repaired_name), '') IS NOT NULL
    AND lower(btrim(repaired_name)) NOT IN ('product', 'producto', 'productos', 'item', 'default', 'index')
)
UPDATE public.product_extractions pe
SET
  name = repairable.repaired_name,
  evidence = jsonb_set(
    jsonb_set(
      COALESCE(pe.evidence, '{}'::jsonb),
      '{name,legacy_value}',
      to_jsonb(repairable.legacy_name),
      true
    ),
    '{name,repair}',
    jsonb_build_object(
      'method', 'terminal_uuid_slug_repair',
      'source', 'previous_url_path_segment',
      'source_slug', regexp_replace(
        split_part(split_part(pe.url, '#', 1), '?', 1),
        '^.*/([^/]+)/[0-9a-f-]+/?$',
        E'\\1',
        'i'
      ),
      'repaired_at', now()
    ),
    true
  ),
  updated_at = now()
FROM repairable
WHERE pe.id = repairable.id
  AND pe.name = repairable.legacy_name;
