-- Gaia Search CRM – upgrade 3
-- Fee protection, terms checks, statements and client shortlist links.
-- Safe to run more than once.

-- 1. Extra terms-of-business fields on companies
alter table public.companies add column if not exists terms_fee_window_months integer;
alter table public.companies add column if not exists terms_needs_instruction boolean not null default false;
alter table public.companies add column if not exists terms_countersigned boolean not null default false;
alter table public.companies add column if not exists billing_address text;
alter table public.companies add column if not exists accounts_email text;

-- 2. Client shortlists (shared by private link)
create table if not exists public.shortlists (
  id uuid primary key default gen_random_uuid(),
  token text not null unique default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  title text not null,
  company_name text,
  job_id uuid,
  intro text,
  items jsonb not null default '[]'::jsonb,
  feedback jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  expires_at timestamptz default (now() + interval '60 days'),
  revoked boolean not null default false
);
alter table public.shortlists enable row level security;
drop policy if exists "Signed-in users manage shortlists" on public.shortlists;
create policy "Signed-in users manage shortlists" on public.shortlists
  for all to authenticated using (true) with check (true);

-- Public read: only the anonymised fields, never candidate ids or names
create or replace function public.get_shortlist(p_token text)
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'title', s.title,
    'company_name', s.company_name,
    'intro', s.intro,
    'created_at', s.created_at,
    'items', (select coalesce(json_agg((i - 'candidate_id' - 'name')), '[]'::json)
              from jsonb_array_elements(s.items) i),
    'feedback', s.feedback)
  from public.shortlists s
  where s.token = p_token and not s.revoked
    and (s.expires_at is null or s.expires_at > now());
$$;

-- Public write: one verdict per candidate card, logged on the candidate's record
create or replace function public.shortlist_feedback(
  p_token text, p_key text, p_verdict text, p_comment text default null, p_name text default null)
returns json language plpgsql security definer set search_path = public as $$
declare
  s public.shortlists;
  it jsonb;
  cid uuid;
begin
  if p_verdict not in ('Interview', 'Maybe', 'No') then
    raise exception 'Invalid verdict';
  end if;
  select * into s from public.shortlists
   where token = p_token and not revoked and (expires_at is null or expires_at > now());
  if not found then raise exception 'Shortlist not found'; end if;
  select i into it from jsonb_array_elements(s.items) i where i->>'key' = p_key;
  if it is null then raise exception 'Candidate not on this shortlist'; end if;

  update public.shortlists
     set feedback = feedback || jsonb_build_object(p_key, jsonb_build_object(
           'verdict', p_verdict,
           'comment', left(coalesce(p_comment, ''), 1000),
           'by', left(coalesce(p_name, ''), 120),
           'at', now()))
   where id = s.id;

  begin cid := (it->>'candidate_id')::uuid; exception when others then cid := null; end;
  if cid is not null then
    insert into public.activity_log (entity_type, entity_id, entity_name, activity_type, subject, body)
    values ('candidate', cid, coalesce(it->>'name', ''), 'Note',
            'Client feedback: ' || p_verdict || ' – ' || coalesce(s.company_name, s.title),
            nullif(trim(coalesce(nullif(p_name, ''), 'Client') ||
                   case when coalesce(p_comment, '') <> '' then ': ' || left(p_comment, 1000) else '' end), ''));
  end if;
  return json_build_object('ok', true);
end $$;

revoke all on function public.get_shortlist(text) from public;
revoke all on function public.shortlist_feedback(text, text, text, text, text) from public;
grant execute on function public.get_shortlist(text) to anon, authenticated;
grant execute on function public.shortlist_feedback(text, text, text, text, text) to anon, authenticated;
