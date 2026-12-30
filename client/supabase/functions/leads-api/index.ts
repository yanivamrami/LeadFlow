// Leads API for an automated follow-up assistant. Reads, plus narrow writes.
//
//   GET   /leads                    list, newest update first, paged, filtered
//   GET   /leads/{id}               one lead
//   GET   /leads/{id}/activities    notes, calls, stage changes
//   POST  /leads                    create (write permission)
//   POST  /leads/{id}/notes         add a note (write permission)
//   PATCH /leads/{id}/status        move to another stage (write permission)
//   PATCH /leads/{id}               partial edit, incl. qualification (write permission)
//
// No delete. Like capture-lead this file is thin: auth, rate limit, tenant scoping,
// validation and the public field set live in the RPCs of migrations 20261017100000,
// 20261017120000 and 20261019100000. Here we route, call, log, map errors.
// Contract: documents/API-leads-read.md.
//
// Deploy:  supabase functions deploy leads-api --no-verify-jwt
//          (--no-verify-jwt because the bearer is our API token, not a Supabase JWT.)
//
// Privacy: request and response bodies are never logged. The request log keeps method, path,
// query, status, timing, IP, the token's label and the lead touched.

import { createClient } from 'jsr:@supabase/supabase-js@2';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const SOURCES = new Set(['website', 'referral', 'social_media', 'phone', 'other', 'whatsapp']);
const DATES = ['created_from', 'created_to', 'updated_since'] as const;

function json(body: unknown, status: number): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' },
  });
}

Deno.serve(async (req: Request): Promise<Response> => {
  const started = Date.now();
  const url = new URL(req.url);
  // The platform hands us /leads-api/<rest>; locally it may arrive with /functions/v1 in front.
  const path = url.pathname.replace(/^.*?\/leads-api/, '') || '/';

  const supaUrl = Deno.env.get('SUPABASE_URL');
  const secret = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') ?? '{}')['default'];
  if (!supaUrl || !secret) {
    console.error('leads-api: SUPABASE_URL or SUPABASE_SECRET_KEYS.default is not set');
    return json({ error: 'internal' }, 500);
  }
  const admin = createClient(supaUrl, secret, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  let tokenId: string | null = null;
  let tenantId: string | null = null;
  let actor: string | null = null;
  let leadId: string | null = null;
  const done = async (body: unknown, status: number): Promise<Response> => {
    const ms = Date.now() - started;
    const { error } = await admin.from('api_request_log').insert({
      token_id: tokenId, tenant_id: tenantId, actor, lead_id: leadId, method: req.method, path,
      query: url.search.slice(1) || null, status, duration_ms: ms,
      ip: req.headers.get('x-forwarded-for')?.split(',')[0].trim() ?? null,
    });
    if (error) console.error('leads-api: request log insert failed', error.message);
    console.log(`leads-api ${req.method} ${path} ${status} tenant=${tenantId} actor=${actor} ${ms}ms`);
    return json(body, status);
  };

  // Route before auth so a wrong method is 405 whatever the token, and so we know the scope.
  const parts = path.split('/').filter(Boolean);
  const id = parts[1];
  type Route = 'list' | 'get' | 'activities' | 'create' | 'note' | 'status' | 'update';
  const routes: Record<string, Route> = {
    'GET 1': 'list', 'POST 1': 'create',
    'GET 2': 'get', 'PATCH 2': 'update',
    'GET 3 activities': 'activities', 'POST 3 notes': 'note', 'PATCH 3 status': 'status',
  };
  const known = parts[0] === 'leads' && parts.length <= 3 && (parts.length < 2 || UUID.test(id));
  const key = `${req.method} ${parts.length}${parts.length === 3 ? ' ' + parts[2] : ''}`;
  const route = known ? routes[key] : undefined;
  if (!route) {
    const anyMethod = known && Object.keys(routes).some((k) => k.endsWith(key.slice(key.indexOf(' '))));
    return done(anyMethod ? { error: 'method_not_allowed' } : { error: 'not_found' }, anyMethod ? 405 : 404);
  }
  const write = req.method !== 'GET';
  if (id) leadId = id;

  const token = req.headers.get('Authorization')?.replace(/^Bearer\s+/i, '').trim();
  if (!token) return done({ error: 'unauthorized' }, 401);

  const auth = await admin.rpc('api_authorize', { p_token: token, p_scope: write ? 'write' : 'read' });
  if (auth.error) {
    const msg = auth.error.message;
    if (msg === 'unauthorized') return done({ error: 'unauthorized' }, 401);
    if (msg === 'forbidden') return done({ error: 'forbidden' }, 403);
    if (msg === 'rate_limited') return done({ error: 'rate_limited' }, 429);
    console.error('leads-api: authorize failed', msg);
    return done({ error: 'internal' }, 500);
  }
  ({ token_id: tokenId, tenant_id: tenantId, label: actor } =
    auth.data as { token_id: string; tenant_id: string; label: string });

  let body: Record<string, unknown> = {};
  if (write) {
    try {
      const parsed = await req.json();
      if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed)) throw 0;
      body = parsed;
    } catch {
      return done({ error: 'validation', field: 'body' }, 400);
    }
  }

  // One RPC per route. Writes raise `validation:<field>` / `duplicate:<id>`; null = not ours.
  let call: { fn: string; args: Record<string, unknown> };
  if (route === 'list') {
    const q = url.searchParams;
    const args: Record<string, unknown> = { p_tenant_id: tenantId };
    for (const k of DATES) {
      const v = q.get(k);
      if (v === null) continue;
      if (isNaN(Date.parse(v))) return done({ error: 'validation', field: k }, 400);
      args[`p_${k}`] = v;
    }
    const source = q.get('source');
    if (source !== null && !SOURCES.has(source)) return done({ error: 'validation', field: 'source' }, 400);
    args.p_source = source;
    args.p_status = q.get('status');
    const page = Number(q.get('page') ?? 1);
    const pageSize = Number(q.get('page_size') ?? 50);
    if (!Number.isInteger(page) || page < 1) return done({ error: 'validation', field: 'page' }, 400);
    if (!Number.isInteger(pageSize) || pageSize < 1 || pageSize > 100) {
      return done({ error: 'validation', field: 'page_size' }, 400);
    }
    args.p_limit = pageSize;
    args.p_offset = (page - 1) * pageSize;

    const { data, error } = await admin.rpc('api_list_leads', args);
    if (error) {
      console.error('leads-api: list failed', error.message);
      return done({ error: 'internal' }, 500);
    }
    const r = data as { total: number; data: unknown[] };
    return done({ data: r.data, page, page_size: pageSize, total: r.total }, 200);
  } else if (route === 'get') {
    call = { fn: 'api_get_lead', args: { p_tenant_id: tenantId, p_lead_id: id } };
  } else if (route === 'activities') {
    call = { fn: 'api_lead_activities', args: { p_tenant_id: tenantId, p_lead_id: id } };
  } else if (route === 'create') {
    call = { fn: 'api_create_lead', args: { p_tenant_id: tenantId, p_payload: body } };
  } else if (route === 'note') {
    if (typeof body.body !== 'string') return done({ error: 'validation', field: 'body' }, 400);
    call = { fn: 'api_add_note', args: { p_tenant_id: tenantId, p_lead_id: id, p_body: body.body } };
  } else if (route === 'update') {
    // Field rules (types, phone, duplicates, unknown keys) live in api_update_lead.
    call = { fn: 'api_update_lead', args: { p_tenant_id: tenantId, p_lead_id: id, p_payload: body } };
  } else {
    if (typeof body.status !== 'string') return done({ error: 'validation', field: 'status' }, 400);
    call = { fn: 'api_set_status', args: { p_tenant_id: tenantId, p_lead_id: id, p_status: body.status } };
  }
  if (route === 'create') {
    for (const f of ['name', 'phone', 'email', 'company', 'source', 'status', 'note']) {
      if (body[f] != null && typeof body[f] !== 'string') return done({ error: 'validation', field: f }, 400);
    }
  }

  const { data, error } = await admin.rpc(call.fn, call.args);
  if (error) {
    const msg = error.message ?? '';
    if (msg.startsWith('duplicate:')) {
      leadId = msg.slice('duplicate:'.length);
      return done({ error: 'duplicate', id: leadId }, 409);
    }
    if (msg === 'validation:status') {
      const allowed = await admin.rpc('api_status_values', { p_tenant_id: tenantId });
      return done({ error: 'validation', field: 'status', allowed: allowed.data ?? [] }, 400);
    }
    if (msg.startsWith('validation:')) {
      return done({ error: 'validation', field: msg.slice('validation:'.length) }, 400);
    }
    console.error(`leads-api: ${call.fn} failed`, msg);
    return done({ error: 'internal' }, 500);
  }
  if (data === null) return done({ error: 'not_found' }, 404);
  if (route === 'create') leadId = (data as { id: string }).id;
  if (route === 'activities') return done({ data }, 200);
  return done(data, route === 'create' || route === 'note' ? 201 : 200);
});
