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
GRANT SELECT, INSERT, UPDATE
  ON TABLE private.product_reference_benchmark_reviewers
  TO service_role;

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

COMMENT ON TABLE private.product_reference_benchmark_reviewers IS
  'Allowlist of authenticated Supabase users authorized to annotate the independent product reference benchmark. Reviewer IDs are generated from auth user UUIDs and cannot be supplied by clients. Deactivate rather than delete identities to preserve auditability.';
COMMENT ON FUNCTION public.get_current_product_reference_benchmark_reviewer() IS
  'Returns only the current authenticated caller''s active benchmark reviewer identity using auth.uid(); no arbitrary user ID can be queried.';
