-- Store coordinator-owned catalog context as JSON metadata on each worker.
-- The coordinator's category UUID is not a worker-local foreign key; keeping
-- it in this separate column avoids requiring a full category catalog import.
SET lock_timeout = '1500ms';
SET statement_timeout = '10s';

ALTER TABLE public.product_extraction_queue
  ADD COLUMN IF NOT EXISTS cluster_category_context jsonb;

COMMENT ON COLUMN public.product_extraction_queue.cluster_category_context IS
  'Bounded coordinator catalog snapshot (category name, canonical URL, breadcrumb path and source); category_id remains a worker-local FK.';

RESET lock_timeout;
RESET statement_timeout;
