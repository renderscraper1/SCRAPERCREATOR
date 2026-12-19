-- Separate deterministic product extraction from delayed AI enrichment.
create table if not exists public.product_enrichment_queue (
  id uuid primary key default gen_random_uuid(),
  url text not null unique references public.product_extractions(url) on update cascade on delete cascade,
  domain text not null,
  page_excerpt text not null default '',
  missing_fields jsonb not null default '[]'::jsonb,
  status text not null default 'pending'
    check (status in ('pending','processing','completed','failed')),
  attempts integer not null default 0,
  max_attempts integer not null default 8,
  next_attempt_at timestamptz not null default now(),
  locked_at timestamptz,
  last_error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists product_enrichment_queue_ready_idx
  on public.product_enrichment_queue(status,next_attempt_at,created_at);

create or replace function public.claim_product_enrichment_jobs(p_limit integer default 1)
returns setof public.product_enrichment_queue
language plpgsql
security definer
set search_path = public
as $$
begin
  return query
  with picked as (
    select q.id
    from public.product_enrichment_queue q
    where (
      (q.status='pending' and q.next_attempt_at<=now())
      or (q.status='processing' and q.locked_at<now()-interval '20 minutes')
    )
    and q.attempts<q.max_attempts
    order by q.next_attempt_at,q.created_at
    for update skip locked
    limit greatest(1,least(coalesce(p_limit,1),3))
  )
  update public.product_enrichment_queue q
  set status='processing',attempts=q.attempts+1,locked_at=now(),updated_at=now()
  from picked where q.id=picked.id
  returning q.*;
end;
$$;

alter table public.product_enrichment_queue enable row level security;
revoke all on public.product_enrichment_queue from anon,authenticated;
grant all on public.product_enrichment_queue to service_role;
revoke all on function public.claim_product_enrichment_jobs(integer) from public,anon,authenticated;
grant execute on function public.claim_product_enrichment_jobs(integer) to service_role;
