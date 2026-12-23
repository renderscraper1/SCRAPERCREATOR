-- Cover the inbox.source_shard_id foreign key so shard registry updates/deletes
-- do not require a sequential scan of the inbox event history.
CREATE INDEX IF NOT EXISTS scraper_cluster_inbox_source_shard_idx
  ON public.scraper_cluster_inbox(source_shard_id);
