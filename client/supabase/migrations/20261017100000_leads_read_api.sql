-- Read-only leads API for an automated follow-up assistant. documents/API-leads-read.md.
--
-- Same shape as capture-lead: an Edge Function (`leads-api`) reads the bearer token and the
-- query string and hands them to the RPCs below, which only the secret-key role may call.
-- Nothing here writes to leads, activities or any business table. The only writes are the
-- token's rate-limit counter and one api_request_log row per call.
--
-- Trust model: a read token is scoped to exactly one tenant and exactly one ability — read
-- that tenant's leads. It is a separate table from capture_tokens on purpose, so a read token
-- can never create a lead and a capture token can never read one. Stored hashed; expires.

-- ---------------------------------------------------------------------------
-- 1. Tables
-- ---------------------------------------------------------------------------

create table public.api_read_tokens (
  id           uuid primary key default gen_random_uuid(),
  tenant_id    uuid not null references public.tenants (id) on delete cascade,
  token_hash   bytea not null unique,
  label        text not null,
  created_at   timestamptz not null default now(),
  -- Null = until revoked. Minted with a date per the runbook; no auto-renewal anywhere.
  expires_at   timestamptz,
  revoked_at   timestamptz,
  -- ponytail: fixed 60s window on the token row, as capture_tokens.
  window_start timestamptz not null default now(),
  window_count int not null default 0
);

create table public.api_request_log (
  id          bigint generated always as identity primary key,
  token_id    uuid references public.api_read_tokens (id) on delete set null,
  tenant_id   uuid,
  method      text not null,
  path        text not null,
  query       text,
  status      int not null,
  duration_ms int,
  ip          text,
  created_at  timestamptz not null default now()
);
create index api_request_log_created_at_idx on public.api_request_log (created_at desc);
create index api_request_log_token_id_idx on public.api_request_log (token_id);

-- RLS on, no policies, no grants: neither table is reachable through PostgREST. The cloud's
-- default privileges hand new tables to anon/authenticated (20260918100200), so take them back.
alter table public.api_read_tokens enable row level security;
alter table public.api_request_log enable row level security;
revoke all on public.api_read_tokens from anon, authenticated;
revoke all on public.api_request_log from anon, authenticated;

-- ---------------------------------------------------------------------------
-- 2. The public shape of a lead — the only columns that ever leave
-- ---------------------------------------------------------------------------
-- Deliberately absent: tenant_id, created_by, assigned_to, estimated_value, lost_reason,
-- external_ref, sort_order, is_demo, qualification answers, files. Demo leads are excluded.
-- "Last contact" = latest call / email / meeting. requested_service has no column in LeadFlow
-- yet; it is in the contract as null so the consumer's schema does not change when it lands.
create view private.api_leads with (security_invoker = true) as
select
  l.id,
  l.tenant_id,
  l.name,
  l.company,
  l.phone,
  l.email,
  l.source::text                       as source,
  s.name                               as status,
  s.kind::text                         as status_kind,
  l.created_at,
  l.updated_at,
  (select max(a.occurred_at)
     from public.activities a
    where a.lead_id = l.id and a.type in ('call', 'email', 'meeting')) as last_contact_at,
  coalesce((select jsonb_agg(jsonb_build_object('body', a.body, 'occurred_at', a.occurred_at)
                             order by a.occurred_at desc)
              from public.activities a
             where a.lead_id = l.id and a.type = 'note'), '[]'::jsonb) as notes,
  null::text                           as requested_service
from public.leads l
join public.pipeline_stages s on s.id = l.stage_id
where not l.is_demo;

revoke all on private.api_leads from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 3. api_authorize — who is calling, and are they over the limit
-- ---------------------------------------------------------------------------
-- Raises 'unauthorized' (→401) or 'rate_limited' (→429). Returns {token_id, tenant_id}.
create function public.api_authorize(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_tok public.api_read_tokens%rowtype;
begin
  select * into v_tok
    from public.api_read_tokens
   where token_hash = extensions.digest(coalesce(p_token, ''), 'sha256')
     and revoked_at is null
     and (expires_at is null or expires_at > now())
   for update;
  if v_tok.id is null then
    raise exception 'unauthorized';
  end if;

  -- 120 per fixed minute per token. Plenty for a polling assistant, stops a runaway loop.
  if v_tok.window_start < now() - interval '1 minute' then
    update public.api_read_tokens set window_start = now(), window_count = 1 where id = v_tok.id;
  elsif v_tok.window_count >= 120 then
    raise exception 'rate_limited';
  else
    update public.api_read_tokens set window_count = window_count + 1 where id = v_tok.id;
  end if;

  return jsonb_build_object('token_id', v_tok.id, 'tenant_id', v_tok.tenant_id);
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. Reads. Each takes the tenant from api_authorize, never from the caller.
-- ---------------------------------------------------------------------------
create function public.api_list_leads(
  p_tenant_id     uuid,
  p_status        text        default null,
  p_source        text        default null,
  p_created_from  timestamptz default null,
  p_created_to    timestamptz default null,
  p_updated_since timestamptz default null,
  p_limit         int         default 50,
  p_offset        int         default 0
)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  with f as (
    select *
      from private.api_leads v
     where v.tenant_id = p_tenant_id
       -- status matches a stage name or a kind (open / won / lost)
       and (p_status is null or v.status = p_status or v.status_kind = p_status)
       and (p_source is null or v.source = p_source)
       and (p_created_from is null or v.created_at >= p_created_from)
       and (p_created_to is null or v.created_at < p_created_to)
       and (p_updated_since is null or v.updated_at >= p_updated_since)
  ), page as (
    select * from f
     order by updated_at desc, id
     limit least(greatest(coalesce(p_limit, 50), 1), 100)
    offset greatest(coalesce(p_offset, 0), 0)
  )
  select jsonb_build_object(
    'total', (select count(*) from f),
    'data',  coalesce((select jsonb_agg(to_jsonb(page) - 'tenant_id' - 'status_kind'
                                        order by page.updated_at desc, page.id) from page),
                      '[]'::jsonb));
$$;

create function public.api_get_lead(p_tenant_id uuid, p_lead_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select to_jsonb(v) - 'tenant_id' - 'status_kind'
    from private.api_leads v
   where v.tenant_id = p_tenant_id and v.id = p_lead_id;
$$;

-- Null when the lead is not this tenant's (or is demo) → 404.
create function public.api_lead_activities(p_tenant_id uuid, p_lead_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select case when not exists (
           select 1 from private.api_leads v where v.tenant_id = p_tenant_id and v.id = p_lead_id)
         then null
         else coalesce((
           select jsonb_agg(jsonb_build_object(
                    'id',          a.id,
                    'type',        a.type,
                    'body',        a.body,
                    'occurred_at', a.occurred_at,
                    'from_status', fs.name,
                    'to_status',   ts.name)
                  order by a.occurred_at desc)
             from public.activities a
             left join public.pipeline_stages fs on fs.id = a.from_stage_id
             left join public.pipeline_stages ts on ts.id = a.to_stage_id
            where a.lead_id = p_lead_id and a.tenant_id = p_tenant_id), '[]'::jsonb)
         end;
$$;

revoke execute on function public.api_authorize(text) from public, anon, authenticated;
revoke execute on function public.api_list_leads(uuid, text, text, timestamptz, timestamptz, timestamptz, int, int) from public, anon, authenticated;
revoke execute on function public.api_get_lead(uuid, uuid) from public, anon, authenticated;
revoke execute on function public.api_lead_activities(uuid, uuid) from public, anon, authenticated;
grant  execute on function public.api_authorize(text) to service_role;
grant  execute on function public.api_list_leads(uuid, text, text, timestamptz, timestamptz, timestamptz, int, int) to service_role;
grant  execute on function public.api_get_lead(uuid, uuid) to service_role;
grant  execute on function public.api_lead_activities(uuid, uuid) to service_role;
grant  insert on public.api_request_log to service_role;
