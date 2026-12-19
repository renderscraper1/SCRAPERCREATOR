-- Backpressure admission: the catalog crawler stages products, extraction workers
-- admit only while the active URL queue is below a bounded high-water mark.
create or replace function public.admit_site_product_candidates(
  p_limit integer default 100,
  p_backlog_limit integer default 1000
) returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  active_backlog integer := 0;
  capacity integer := 0;
  admitted integer := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('site_product_candidate_admission', 0));

  select count(*)::integer
    into active_backlog
  from public.product_extraction_queue
  where status in ('pending','processing');

  capacity := greatest(0, least(
    coalesce(p_limit,100),
    greatest(0, coalesce(p_backlog_limit,1000) - active_backlog)
  ));

  if capacity <= 0 then
    return 0;
  end if;

  with picked as materialized (
    select c.id, c.url, c.domain
    from public.site_crawl_candidates c
    where c.candidate_type = 'product'
      and c.status = 'pending'
    order by c.first_seen_at, c.id
    for update skip locked
    limit capacity
  ),
  inserted as (
    insert into public.product_extraction_queue(
      url, status, attempts, max_attempts, next_attempt_at, locked_at, last_error, updated_at
    )
    select p.url, 'pending', 0, 5, now(), null, null, now()
    from picked p
    on conflict(url) do nothing
    returning url
  ),
  marked as (
    update public.site_crawl_candidates c
    set status = 'queued', last_seen_at = now()
    where c.id in (select id from picked)
      and exists (
        select 1 from public.product_extraction_queue q where q.url = c.url
      )
    returning c.id
  )
  select count(*)::integer into admitted from inserted;

  return admitted;
end;
$$;

revoke all on function public.admit_site_product_candidates(integer,integer) from public, anon, authenticated;
grant execute on function public.admit_site_product_candidates(integer,integer) to service_role;
