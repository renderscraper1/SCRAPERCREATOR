alter table public.product_extraction_queue
  add column if not exists discovered_from text,
  add column if not exists category_id uuid references public.site_categories(id) on delete set null;

create index if not exists product_extraction_queue_category_id_idx
  on public.product_extraction_queue(category_id)
  where category_id is not null;

update public.product_extraction_queue q
set discovered_from = coalesce(q.discovered_from, c.discovered_from),
    category_id = coalesce(q.category_id, p.category_id),
    updated_at = now()
from public.site_crawl_candidates c
left join public.site_category_pages p
  on p.domain = c.domain
 and p.page_url = c.discovered_from
where c.candidate_type = 'product'
  and c.status = 'queued'
  and c.url = q.url
  and (q.discovered_from is null or q.category_id is null);

create or replace function public.admit_site_product_candidates(
  p_limit integer default 100,
  p_backlog_limit integer default 1000
)
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  active_backlog integer := 0;
  capacity integer := 0;
  admitted integer := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('site_product_candidate_admission', 0));

  select count(*)::integer into active_backlog
  from public.product_extraction_queue
  where status in ('pending','processing');

  capacity := greatest(0,least(
    coalesce(p_limit,100),
    greatest(0,coalesce(p_backlog_limit,1000)-active_backlog)
  ));
  if capacity <= 0 then return 0; end if;

  with picked as materialized (
    select c.id,c.url,c.domain,c.discovered_from,p.category_id
    from public.site_crawl_candidates c
    left join public.site_category_pages p
      on p.domain = c.domain
     and p.page_url = c.discovered_from
    where c.candidate_type='product' and c.status='pending'
    order by c.first_seen_at,c.id
    for update of c skip locked
    limit capacity
  ),
  inserted as (
    insert into public.product_extraction_queue(
      url,discovered_from,category_id,status,attempts,max_attempts,
      next_attempt_at,locked_at,last_error,updated_at
    )
    select p.url,p.discovered_from,p.category_id,'pending',0,5,now(),null,null,now()
    from picked p
    on conflict(url) do update
      set discovered_from = coalesce(public.product_extraction_queue.discovered_from, excluded.discovered_from),
          category_id = coalesce(public.product_extraction_queue.category_id, excluded.category_id),
          updated_at = now()
      where public.product_extraction_queue.discovered_from is null
         or (public.product_extraction_queue.category_id is null and excluded.category_id is not null)
    returning url
  ),
  marked as (
    update public.site_crawl_candidates c
    set status='queued',last_seen_at=now()
    where c.id in (select id from picked)
      and (
        c.url in (select url from inserted)
        or exists(select 1 from public.product_extraction_queue q where q.url=c.url)
      )
    returning c.id
  )
  select count(*)::integer into admitted from inserted;

  return admitted;
end;
$function$;
