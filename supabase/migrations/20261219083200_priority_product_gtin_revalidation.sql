-- Prioritize explicitly tagged GTIN repair jobs without changing normal FIFO order.
CREATE OR REPLACE FUNCTION public.claim_product_extraction_jobs(p_limit integer DEFAULT 2)
RETURNS SETOF public.product_extraction_queue
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  UPDATE public.product_extraction_queue
  SET status = 'pending',
      locked_at = NULL,
      updated_at = now(),
      next_attempt_at = now() + interval '1 minute',
      last_error = coalesce(last_error, 'worker_lease_expired')
  WHERE status = 'processing'
    AND locked_at < now() - interval '10 minutes';

  RETURN QUERY
  WITH picked AS (
    SELECT q.id
    FROM public.product_extraction_queue q
    WHERE q.status = 'pending'
      AND q.next_attempt_at <= now()
      AND q.attempts < q.max_attempts
    ORDER BY
      CASE WHEN q.last_error LIKE 'revalidate_gtin_%' THEN 0 ELSE 1 END,
      q.created_at
    FOR UPDATE SKIP LOCKED
    LIMIT greatest(1, least(coalesce(p_limit, 2), 5))
  )
  UPDATE public.product_extraction_queue q
  SET status = 'processing',
      attempts = q.attempts + 1,
      locked_at = now(),
      updated_at = now()
  FROM picked
  WHERE q.id = picked.id
  RETURNING q.*;
END;
$function$;

CREATE INDEX IF NOT EXISTS product_extraction_queue_revalidation_ready_idx
  ON public.product_extraction_queue (created_at)
  WHERE status = 'pending'
    AND last_error LIKE 'revalidate_gtin_%';
