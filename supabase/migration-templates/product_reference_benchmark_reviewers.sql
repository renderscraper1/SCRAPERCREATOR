-- Bind benchmark human annotator identities to authenticated Supabase users.
-- Clients cannot submit reviewer IDs; the annotation Edge Function resolves the
-- caller's identity through auth.uid() and supplies the server-derived key.

CREATE TABLE IF NOT EXISTS private.product_reference_benchmark_reviewers (
  auth_user_id uuid PRIMARY KEY
    REFERENCES auth.users(id) ON DELETE RESTRICT,
  annotator_id text GENERATED ALWAYS AS ('auth:' || auth_user_id::text) STORED UNIQUE,
  reviewer_role text NOT NULL DEFAULT 'annotator'
    CHECK (reviewer_role IN ('annotator','adjudicator','admin')),
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE private.product_reference_benchmark_reviewers ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE private.product_reference_benchmark_reviewers
  FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE private.product_reference_benchmark_reviewers TO service_role;
GRANT INSERT (auth_user_id, reviewer_role, is_active)
  ON TABLE private.product_reference_benchmark_reviewers TO service_role;
GRANT UPDATE (reviewer_role, is_active)
  ON TABLE private.product_reference_benchmark_reviewers TO service_role;

CREATE OR REPLACE FUNCTION public.get_current_product_reference_benchmark_reviewer()
RETURNS TABLE (annotator_id text, reviewer_role text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = 'pg_catalog', 'private'
AS $function$
  SELECT r.annotator_id, r.reviewer_role
  FROM private.product_reference_benchmark_reviewers r
  WHERE r.auth_user_id = auth.uid()
    AND r.is_active = true;
$function$;

REVOKE ALL ON FUNCTION public.get_current_product_reference_benchmark_reviewer()
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_current_product_reference_benchmark_reviewer()
  TO authenticated;


CREATE OR REPLACE FUNCTION public.list_product_reference_field_annotations_for_adjudication(
  p_page_id uuid,
  p_field_name text,
  p_annotation_round smallint DEFAULT 1
)
RETURNS TABLE (
  annotation_id uuid,
  annotation_round smallint,
  availability_status text,
  observed_value jsonb,
  normalized_value jsonb,
  source_scope text,
  source_url text,
  evidence_excerpt text,
  evidence_locator text,
  evidence_page_sha256 text,
  annotator_type text,
  annotator_version text,
  evaluation_only boolean,
  created_at timestamptz
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = 'pg_catalog', 'private'
AS $function$
  SELECT a.annotation_id,a.annotation_round,a.availability_status,
         a.observed_value,a.normalized_value,a.source_scope,a.source_url,
         a.evidence_excerpt,a.evidence_locator,a.evidence_page_sha256,
         a.annotator_type,a.annotator_version,a.evaluation_only,a.created_at
  FROM private.product_reference_field_annotations a
  WHERE a.page_id=p_page_id
    AND a.field_name=p_field_name
    AND a.annotation_round=p_annotation_round
    AND a.annotator_type='human'
    AND (
      SELECT count(DISTINCT reviewers.annotator_id)
      FROM private.product_reference_field_annotations reviewers
      WHERE reviewers.page_id=p_page_id
        AND reviewers.field_name=p_field_name
        AND reviewers.annotation_round=p_annotation_round
        AND reviewers.annotator_type='human'
    ) >= 2
  ORDER BY a.created_at,a.annotation_id;
$function$;

REVOKE ALL ON FUNCTION public.list_product_reference_field_annotations_for_adjudication(uuid,text,smallint)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_product_reference_field_annotations_for_adjudication(uuid,text,smallint)
  TO service_role;

COMMENT ON TABLE private.product_reference_benchmark_reviewers IS
  'Allowlist of authenticated Supabase users authorized to annotate the independent product reference benchmark. Reviewer IDs are generated from auth user UUIDs and cannot be supplied by clients. Deactivate rather than delete identities to preserve auditability.';
COMMENT ON FUNCTION public.get_current_product_reference_benchmark_reviewer() IS
  'Returns only the current authenticated caller''s active benchmark reviewer identity using auth.uid(); no arbitrary user ID can be queried.';
