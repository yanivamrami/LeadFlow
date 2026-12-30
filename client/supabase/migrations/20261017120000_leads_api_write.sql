-- Limited writes on the leads API: create a lead, add a note, move a lead to another stage.
-- No delete, no edit of any other field. documents/API-leads-read.md.
--
-- Same token, separate permission: api_read_tokens.can_write. Turning it off stops writes and
-- leaves reads working; revoking the token stops both. The existing assistant token is
-- granted write below, by label, because the owner asked for no new token.
--
-- Every write runs in one RPC per endpoint, tenant from api_authorize, never from the caller.
-- Stage moves go through the normal `update leads set stage_id`, so the existing triggers
-- write the status_changed activity and run the stage automations exactly as the board does.

-- ---------------------------------------------------------------------------
-- 1. Permission and audit columns
-- ---------------------------------------------------------------------------
alter table public.api_read_tokens add column can_write boolean not null default false;
update public.api_read_tokens set can_write = true
 where label = 'follow-up assistant' and revoked_at is null;

-- actor = token label at the time of the call, so the log still says who after a rotation.
alter table public.api_request_log
  add column actor   text,
  add column lead_id uuid;

-- ---------------------------------------------------------------------------
-- 2. api_authorize gains a scope
-- ---------------------------------------------------------------------------
drop function public.api_authorize(text);

-- Raises 'unauthorized' (→401), 'forbidden' (→403) or 'rate_limited' (→429).
-- Returns {token_id, tenant_id, label}.
create function public.api_authorize(p_token text, p_scope text default 'read')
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
  if p_scope = 'write' and not v_tok.can_write then
    raise exception 'forbidden';
  end if;

  -- 120 per fixed minute per token, reads and writes together.
  if v_tok.window_start < now() - interval '1 minute' then
    update public.api_read_tokens set window_start = now(), window_count = 1 where id = v_tok.id;
  elsif v_tok.window_count >= 120 then
    raise exception 'rate_limited';
  else
    update public.api_read_tokens set window_count = window_count + 1 where id = v_tok.id;
  end if;

  return jsonb_build_object('token_id', v_tok.id, 'tenant_id', v_tok.tenant_id, 'label', v_tok.label);
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. Status name → stage. Live stage name, or a kind (open = first open stage).
-- ---------------------------------------------------------------------------
create function private.api_resolve_stage(p_tenant_id uuid, p_status text)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select id
    from public.pipeline_stages
   where tenant_id = p_tenant_id and archived_at is null
     and (name = btrim(p_status) or kind::text = btrim(p_status))
   order by (name = btrim(p_status)) desc, position
   limit 1;
$$;

-- The allowed values, for the 400 body.
create function public.api_status_values(p_tenant_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(name order by position), '[]'::jsonb) || '["open","won","lost"]'::jsonb
    from public.pipeline_stages
   where tenant_id = p_tenant_id and archived_at is null;
$$;

-- ---------------------------------------------------------------------------
-- 4. POST /leads
-- ---------------------------------------------------------------------------
-- Errors: validation:<field> → 400, duplicate:<lead id> → 409. Returns the lead as GET does.
create function public.api_create_lead(p_tenant_id uuid, p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name     text := nullif(btrim(coalesce(p_payload->>'name', '')), '');
  v_company  text := nullif(btrim(coalesce(p_payload->>'company', '')), '');
  v_phone    text := nullif(btrim(coalesce(p_payload->>'phone', '')), '');
  v_email    text := nullif(lower(btrim(coalesce(p_payload->>'email', ''))), '');
  v_note     text := nullif(btrim(coalesce(p_payload->>'note', '')), '');
  v_source   public.lead_source;
  v_stage_id uuid;
  v_owner_id uuid;
  v_dup      uuid;
  v_id       uuid;
begin
  if v_name is null or length(v_name) > 120 then raise exception 'validation:name'; end if;
  if length(v_company) > 120 then raise exception 'validation:company'; end if;
  if length(v_phone) > 32 or v_phone !~ '^[0-9+(). -]+$' then raise exception 'validation:phone'; end if;
  if length(v_email) > 254 or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'validation:email'; end if;
  if length(v_note) > 4000 then raise exception 'validation:note'; end if;

  begin
    v_source := coalesce(nullif(btrim(coalesce(p_payload->>'source', '')), ''), 'other')::public.lead_source;
  exception when others then
    raise exception 'validation:source';
  end;

  if nullif(btrim(coalesce(p_payload->>'status', '')), '') is null then
    select id into v_stage_id
      from public.pipeline_stages
     where tenant_id = p_tenant_id and kind = 'open' and archived_at is null
     order by position limit 1;
  else
    v_stage_id := private.api_resolve_stage(p_tenant_id, p_payload->>'status');
    if v_stage_id is null then raise exception 'validation:status'; end if;
  end if;

  -- Same phone (digits only, +972 ≡ 0) or same email, demo leads aside.
  -- ponytail: no lock, two simultaneous creates of the same person can both pass. Add a
  -- unique index on a normalised phone column if the assistant ever retries in parallel.
  select id into v_dup
    from public.leads
   where tenant_id = p_tenant_id and not is_demo
     and ((v_phone is not null and length(regexp_replace(v_phone, '\D', '', 'g')) >= 7
           and regexp_replace(regexp_replace(phone, '\D', '', 'g'), '^972', '0')
             = regexp_replace(regexp_replace(v_phone, '\D', '', 'g'), '^972', '0'))
       or (v_email is not null and lower(email) = v_email))
   order by created_at
   limit 1;
  if v_dup is not null then
    raise exception 'duplicate:%', v_dup;
  end if;

  -- Owner the same way capture_lead picks one, so the lead reaches someone's day sheet.
  select user_id into v_owner_id
    from public.memberships
   where tenant_id = p_tenant_id and role = 'owner'
   order by created_at limit 1;

  insert into public.leads (tenant_id, created_by, assigned_to, name, company, email, phone, source, stage_id)
  values (p_tenant_id, null, v_owner_id, v_name, v_company, v_email, v_phone, v_source, v_stage_id)
  returning id into v_id;

  if v_note is not null then
    insert into public.activities (lead_id, tenant_id, created_by, type, body)
    values (v_id, p_tenant_id, null, 'note', v_note);
  end if;

  return public.api_get_lead(p_tenant_id, v_id);
end;
$$;

-- ---------------------------------------------------------------------------
-- 5. POST /leads/{id}/notes
-- ---------------------------------------------------------------------------
-- Null → 404. Returns the note.
create function public.api_add_note(p_tenant_id uuid, p_lead_id uuid, p_body text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_body text := nullif(btrim(coalesce(p_body, '')), '');
  v_note public.activities%rowtype;
begin
  if v_body is null or length(v_body) > 4000 then raise exception 'validation:body'; end if;

  update public.leads set updated_at = now()
   where id = p_lead_id and tenant_id = p_tenant_id and not is_demo;
  if not found then return null; end if;

  insert into public.activities (lead_id, tenant_id, created_by, type, body)
  values (p_lead_id, p_tenant_id, null, 'note', v_body)
  returning * into v_note;

  return jsonb_build_object('id', v_note.id, 'lead_id', p_lead_id, 'type', 'note',
                            'body', v_note.body, 'occurred_at', v_note.occurred_at);
end;
$$;

-- ---------------------------------------------------------------------------
-- 6. PATCH /leads/{id}/status
-- ---------------------------------------------------------------------------
-- Null → 404. validation:status → 400 with the allowed list. Returns the lead.
-- Moving to the stage it is already in changes nothing and writes no event.
create function public.api_set_status(p_tenant_id uuid, p_lead_id uuid, p_status text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_stage_id uuid;
begin
  if not exists (select 1 from public.leads
                  where id = p_lead_id and tenant_id = p_tenant_id and not is_demo) then
    return null;
  end if;

  v_stage_id := private.api_resolve_stage(p_tenant_id, p_status);
  if v_stage_id is null then raise exception 'validation:status'; end if;

  -- lost_reason is cleared off a lost stage, as save_lead does; never set from the API.
  update public.leads
     set stage_id = v_stage_id,
         lost_reason = case when (select kind from public.pipeline_stages where id = v_stage_id) = 'lost'
                            then lost_reason end
   where id = p_lead_id and stage_id is distinct from v_stage_id;

  return public.api_get_lead(p_tenant_id, p_lead_id);
end;
$$;

-- ---------------------------------------------------------------------------
-- 7. Grants — secret-key role only, as the read RPCs
-- ---------------------------------------------------------------------------
revoke execute on function public.api_authorize(text, text)              from public, anon, authenticated;
revoke execute on function public.api_status_values(uuid)                from public, anon, authenticated;
revoke execute on function public.api_create_lead(uuid, jsonb)           from public, anon, authenticated;
revoke execute on function public.api_add_note(uuid, uuid, text)         from public, anon, authenticated;
revoke execute on function public.api_set_status(uuid, uuid, text)       from public, anon, authenticated;
revoke execute on function private.api_resolve_stage(uuid, text)         from public, anon, authenticated;
grant  execute on function public.api_authorize(text, text)              to service_role;
grant  execute on function public.api_status_values(uuid)                to service_role;
grant  execute on function public.api_create_lead(uuid, jsonb)           to service_role;
grant  execute on function public.api_add_note(uuid, uuid, text)         to service_role;
grant  execute on function public.api_set_status(uuid, uuid, text)       to service_role;
