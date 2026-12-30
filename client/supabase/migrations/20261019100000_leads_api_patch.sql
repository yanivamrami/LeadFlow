-- Leads API: PATCH /leads/{id} edits an existing lead, and the qualification checklist is part
-- of the lead. documents/API-leads-read.md.
--
-- Same token, same `can_write` permission as the other writes. Partial update: a key that is
-- not in the body is never touched. One RPC, one transaction — a bad field anywhere rejects the
-- whole call, nothing half-written. Unknown keys are rejected (a typo must not be a silent no-op).
-- Stage moves go through `update leads set stage_id`, so the existing triggers write the
-- status_changed activity and run the stage automations, as PATCH /status does.

-- ---------------------------------------------------------------------------
-- 1. Phone rule, shared by PATCH. Characters as create, plus 7..15 digits (E.164 max 15).
-- ---------------------------------------------------------------------------
create function private.api_valid_phone(p_phone text)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select p_phone is not null
     and length(p_phone) <= 32
     and p_phone ~ '^[0-9+(). -]+$'
     and length(regexp_replace(p_phone, '\D', '', 'g')) between 7 and 15;
$$;

-- ---------------------------------------------------------------------------
-- 2. The checklist as the API shows it: every item, answer or null (= never answered).
-- ---------------------------------------------------------------------------
create function private.api_lead_qualification(p_tenant_id uuid, p_lead_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_object_agg(i.item::text, q.answer::text)
    from unnest(enum_range(null::public.checklist_item)) as i(item)
    left join public.qualification_answers q
      on q.lead_id = p_lead_id and q.tenant_id = p_tenant_id and q.item = i.item;
$$;

-- GET /leads/{id} (and every write that returns the lead) now carries `qualification`.
-- The list endpoint keeps its shape.
create or replace function public.api_get_lead(p_tenant_id uuid, p_lead_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select (to_jsonb(v) - 'tenant_id' - 'status_kind')
         || jsonb_build_object('qualification', private.api_lead_qualification(p_tenant_id, v.id))
    from private.api_leads v
   where v.tenant_id = p_tenant_id and v.id = p_lead_id;
$$;

-- ---------------------------------------------------------------------------
-- 3. PATCH /leads/{id}
-- ---------------------------------------------------------------------------
-- Body: any of name, phone, email, company, source, status, qualification.
--   name            required when sent; cannot be cleared
--   phone/email/company   null or "" clears the field
--   source          lead_source value
--   status          stage name or open/won/lost, as PATCH /status
--   qualification   {"budget":"yes","timeline":null,…} — only the items sent; null removes
--                   that answer; values yes / no / unknown
-- Errors: validation:<field> → 400, duplicate:<lead id> → 409. Null → 404. Returns the lead.
create function public.api_update_lead(p_tenant_id uuid, p_lead_id uuid, p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_lead     public.leads%rowtype;
  v_key      text;
  v_name     text;
  v_company  text;
  v_phone    text;
  v_email    text;
  v_source   public.lead_source;
  v_stage_id uuid;
  v_q        jsonb;
  v_dup      uuid;
begin
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' or p_payload = '{}'::jsonb then
    raise exception 'validation:body';
  end if;
  for v_key in select jsonb_object_keys(p_payload) loop
    if v_key not in ('name', 'phone', 'email', 'company', 'source', 'status', 'qualification') then
      raise exception 'validation:%', v_key;
    end if;
  end loop;

  select * into v_lead
    from public.leads
   where id = p_lead_id and tenant_id = p_tenant_id and not is_demo
   for update;
  if v_lead.id is null then return null; end if;

  -- Start from what is there; overwrite only what was sent.
  v_name := v_lead.name; v_company := v_lead.company; v_phone := v_lead.phone;
  v_email := v_lead.email; v_source := v_lead.source; v_stage_id := v_lead.stage_id;

  if p_payload ? 'name' then
    if jsonb_typeof(p_payload->'name') <> 'string' then raise exception 'validation:name'; end if;
    v_name := nullif(btrim(p_payload->>'name'), '');
    if v_name is null or length(v_name) > 120 then raise exception 'validation:name'; end if;
  end if;

  if p_payload ? 'company' then
    if jsonb_typeof(p_payload->'company') not in ('string', 'null') then raise exception 'validation:company'; end if;
    v_company := nullif(btrim(coalesce(p_payload->>'company', '')), '');
    if length(v_company) > 120 then raise exception 'validation:company'; end if;
  end if;

  if p_payload ? 'phone' then
    if jsonb_typeof(p_payload->'phone') not in ('string', 'null') then raise exception 'validation:phone'; end if;
    v_phone := nullif(btrim(coalesce(p_payload->>'phone', '')), '');
    if v_phone is not null and not private.api_valid_phone(v_phone) then raise exception 'validation:phone'; end if;
  end if;

  if p_payload ? 'email' then
    if jsonb_typeof(p_payload->'email') not in ('string', 'null') then raise exception 'validation:email'; end if;
    v_email := nullif(lower(btrim(coalesce(p_payload->>'email', ''))), '');
    if length(v_email) > 254 or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'validation:email'; end if;
  end if;

  if p_payload ? 'source' then
    if jsonb_typeof(p_payload->'source') <> 'string' then raise exception 'validation:source'; end if;
    begin
      v_source := btrim(p_payload->>'source')::public.lead_source;
    exception when others then
      raise exception 'validation:source';
    end;
  end if;

  if p_payload ? 'status' then
    if jsonb_typeof(p_payload->'status') <> 'string' then raise exception 'validation:status'; end if;
    v_stage_id := private.api_resolve_stage(p_tenant_id, p_payload->>'status');
    if v_stage_id is null then raise exception 'validation:status'; end if;
  end if;

  if p_payload ? 'qualification' then
    v_q := p_payload->'qualification';
    if jsonb_typeof(v_q) <> 'object' or v_q = '{}'::jsonb then raise exception 'validation:qualification'; end if;
    if exists (select 1 from jsonb_each(v_q) e
                where e.key not in (select unnest(enum_range(null::public.checklist_item))::text)
                   or (jsonb_typeof(e.value) <> 'null'
                       and (jsonb_typeof(e.value) <> 'string'
                            or e.value #>> '{}' not in (select unnest(enum_range(null::public.qualification_answer))::text)))) then
      raise exception 'validation:qualification';
    end if;
  end if;

  -- Changing phone/email onto another lead's is the same duplicate as on create.
  if v_phone is distinct from v_lead.phone or v_email is distinct from lower(v_lead.email) then
    select id into v_dup
      from public.leads
     where tenant_id = p_tenant_id and not is_demo and id <> p_lead_id
       and ((v_phone is distinct from v_lead.phone and v_phone is not null
             and regexp_replace(regexp_replace(phone, '\D', '', 'g'), '^972', '0')
               = regexp_replace(regexp_replace(v_phone, '\D', '', 'g'), '^972', '0'))
         or (v_email is distinct from lower(v_lead.email) and v_email is not null
             and lower(email) = v_email))
     order by created_at
     limit 1;
    if v_dup is not null then raise exception 'duplicate:%', v_dup; end if;
  end if;

  -- One update so updated_at moves once. The stage triggers fire on any `set stage_id` but both
  -- guard on `is distinct from`, so an unchanged stage logs nothing and runs no automation.
  update public.leads
     set name       = v_name,
         company    = v_company,
         phone      = v_phone,
         email      = v_email,
         source     = v_source,
         stage_id   = v_stage_id,
         lost_reason = case when v_stage_id is distinct from v_lead.stage_id
                             and (select kind from public.pipeline_stages where id = v_stage_id) <> 'lost'
                            then null else lost_reason end,
         updated_at = now()
   where id = p_lead_id;

  if v_q is not null then
    delete from public.qualification_answers q
     using jsonb_each(v_q) e
     where q.lead_id = p_lead_id and q.tenant_id = p_tenant_id
       and jsonb_typeof(e.value) = 'null' and q.item = e.key::public.checklist_item;

    insert into public.qualification_answers (lead_id, tenant_id, item, answer, answered_by)
    select p_lead_id, p_tenant_id, e.key::public.checklist_item, (e.value #>> '{}')::public.qualification_answer, null
      from jsonb_each(v_q) e
     where jsonb_typeof(e.value) = 'string'
    on conflict (lead_id, item) do update
      set answer = excluded.answer, answered_by = null, answered_at = now()
      where public.qualification_answers.answer is distinct from excluded.answer;
  end if;

  return public.api_get_lead(p_tenant_id, p_lead_id);
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. Grants — secret-key role only
-- ---------------------------------------------------------------------------
revoke execute on function private.api_valid_phone(text)                  from public, anon, authenticated;
revoke execute on function private.api_lead_qualification(uuid, uuid)    from public, anon, authenticated;
revoke execute on function public.api_update_lead(uuid, uuid, jsonb)      from public, anon, authenticated;
grant  execute on function public.api_update_lead(uuid, uuid, jsonb)      to service_role;
