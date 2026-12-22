-- Extra assertions for the indexed category claim migration.
DO $test$
DECLARE
  pending_index_valid boolean;
  processing_index_valid boolean;
  started_at timestamptz;
  claimed_rows integer;
  elapsed_ms numeric;
BEGIN
  SELECT i.indisvalid INTO pending_index_valid
  FROM pg_index i
  WHERE i.indexrelid = to_regclass('public.site_category_pages_pending_domain_ready_idx');

  SELECT i.indisvalid INTO processing_index_valid
  FROM pg_index i
  WHERE i.indexrelid = to_regclass('public.site_category_pages_processing_domain_lock_idx');

  IF coalesce(pending_index_valid, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'pending domain-ready partial index is missing or invalid';
  END IF;
  IF coalesce(processing_index_valid, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'processing domain-lock partial index is missing or invalid';
  END IF;

  -- The previous test loaded 42,384 rows. Make a second measured claim against
  -- the same scale fixture and keep the ceiling deliberately generous for CI.
  started_at := clock_timestamp();
  SELECT count(*) INTO claimed_rows
  FROM public.claim_site_category_pages(4);
  elapsed_ms := extract(epoch FROM (clock_timestamp() - started_at)) * 1000;

  IF claimed_rows <> 4 THEN
    RAISE EXCEPTION 'expected four additional eligible domains at scale, got %', claimed_rows;
  END IF;
  IF elapsed_ms > 2000 THEN
    RAISE EXCEPTION '42k-row indexed category claim took % ms; limit is 2000 ms', elapsed_ms;
  END IF;
END;
$test$;

SELECT 'indexed category claim indexes, 42k-row latency, and fairness gates passed' AS result;
