-- RUNNER 360 — Paso 1 de 3: estructura, seguridad y configuración inicial
-- GENERADO por scripts/build-cloud-setup.mjs. No editar a mano.
-- Pegar completo en Supabase → SQL Editor → New query → Run, en un proyecto NUEVO (vacío).

-- ===== supabase/migrations/20261002000100_core.sql =====
-- RUNNER 360 — Núcleo: tipos, utilidades, perfiles, roles, consentimientos y auditoría.
-- Convenciones: distancias en metros (integer), duraciones en segundos (integer),
-- dinero en unidades menores (bigint). Todas las tablas privadas con RLS habilitado.

-- ---------------------------------------------------------------------------
-- Tipos
-- ---------------------------------------------------------------------------
create type public.app_role as enum ('user', 'coach', 'admin');
create type public.distance_code as enum ('5K', '10K', '15K', '21K', '42K');
create type public.runner_level as enum ('beginner', 'intermediate', 'advanced');
create type public.running_experience as enum ('none', 'lt_6m', '6_12m', '1_3y', 'gt_3y');
create type public.training_goal as enum ('complete', 'improve', 'race');
create type public.consent_type as enum ('terms', 'privacy', 'health_data', 'location', 'marketing');
create type public.readiness_status as enum ('ok', 'introductory_phase', 'professional_review');

-- ---------------------------------------------------------------------------
-- Utilidades
-- ---------------------------------------------------------------------------
create or replace function public.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Perfiles
-- ---------------------------------------------------------------------------
create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  display_name text check (char_length(display_name) between 1 and 60),
  birth_date date check (birth_date > date '1900-01-01'),
  role public.app_role not null default 'user',
  can_validate_plans boolean not null default false,
  locale text not null default 'es-AR',
  timezone text not null default 'America/Argentina/Buenos_Aires',
  onboarding_completed_at timestamptz,
  deletion_requested_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
comment on table public.profiles is 'Datos básicos de cuenta. 1:1 con auth.users. El rol solo lo modifica un administrador.';

create index profiles_role_idx on public.profiles (role);

create trigger profiles_set_updated_at
before update on public.profiles
for each row execute function public.set_updated_at();

-- Helpers de autorización. SECURITY DEFINER para evitar recursión de RLS al consultar profiles.
create or replace function public.current_role_name()
returns public.app_role
language sql
stable
security definer
set search_path = ''
as $$
  select p.role from public.profiles p where p.id = (select auth.uid());
$$;

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.profiles p where p.id = (select auth.uid()) and p.role = 'admin');
$$;

create or replace function public.is_staff()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.profiles p where p.id = (select auth.uid()) and p.role in ('admin', 'coach'));
$$;

-- Alta automática del perfil al registrarse.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, display_name)
  values (
    new.id,
    nullif(left(coalesce(new.raw_user_meta_data ->> 'display_name', ''), 60), '')
  );
  return new;
end;
$$;

create trigger on_auth_user_created
after insert on auth.users
for each row execute function public.handle_new_user();

-- Ningún usuario puede elevar su propio rol ni otorgarse permisos de validación.
create or replace function public.guard_profile_privileges()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if (new.role is distinct from old.role or new.can_validate_plans is distinct from old.can_validate_plans) then
    -- Las llamadas con service_role (servidor) no tienen auth.uid().
    if (select auth.uid()) is not null and not public.is_admin() then
      raise exception 'No autorizado para modificar roles o permisos' using errcode = '42501';
    end if;
    if new.id = (select auth.uid()) and new.role <> 'admin' and old.role = 'admin' then
      raise exception 'Un administrador no puede quitarse su propio rol' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;

create trigger profiles_guard_privileges
before update on public.profiles
for each row execute function public.guard_profile_privileges();

alter table public.profiles enable row level security;

create policy profiles_select_own_or_staff on public.profiles
  for select to authenticated
  using (id = (select auth.uid()) or public.is_staff());

create policy profiles_update_own on public.profiles
  for update to authenticated
  using (id = (select auth.uid()))
  with check (id = (select auth.uid()));

create policy profiles_update_admin on public.profiles
  for update to authenticated
  using (public.is_admin())
  with check (public.is_admin());

-- ---------------------------------------------------------------------------
-- Consentimientos (registro inmutable: se agregan filas, no se editan)
-- ---------------------------------------------------------------------------
create table public.user_consents (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  consent_type public.consent_type not null,
  document_version text not null check (char_length(document_version) between 1 and 40),
  granted boolean not null,
  created_at timestamptz not null default now()
);
comment on table public.user_consents is 'Historial de consentimientos otorgados/revocados. El último registro por tipo es el vigente.';
create index user_consents_user_type_idx on public.user_consents (user_id, consent_type, created_at desc);

alter table public.user_consents enable row level security;
create policy consents_select_own on public.user_consents
  for select to authenticated using (user_id = (select auth.uid()));
create policy consents_insert_own on public.user_consents
  for insert to authenticated with check (user_id = (select auth.uid()));

create or replace function public.has_consent(p_user uuid, p_type public.consent_type)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select c.granted from public.user_consents c
    where c.user_id = p_user and c.consent_type = p_type
    order by c.created_at desc limit 1
  ), false);
$$;

-- ---------------------------------------------------------------------------
-- Auditoría
-- ---------------------------------------------------------------------------
create table public.audit_logs (
  id bigint generated always as identity primary key,
  actor_id uuid references public.profiles (id) on delete set null,
  action text not null check (char_length(action) between 1 and 80),
  entity_type text not null check (char_length(entity_type) between 1 and 60),
  entity_id text,
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
comment on table public.audit_logs is 'Registro de acciones administrativas. Sin datos personales sensibles en metadata.';
create index audit_logs_created_idx on public.audit_logs (created_at desc);
create index audit_logs_entity_idx on public.audit_logs (entity_type, entity_id);

alter table public.audit_logs enable row level security;
create policy audit_select_admin on public.audit_logs
  for select to authenticated using (public.is_admin());
-- Sin políticas de insert/update/delete: solo se escribe mediante write_audit_log().

create or replace function public.write_audit_log(
  p_action text, p_entity_type text, p_entity_id text, p_metadata jsonb default '{}'::jsonb
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.audit_logs (actor_id, action, entity_type, entity_id, metadata)
  values ((select auth.uid()), p_action, p_entity_type, p_entity_id, coalesce(p_metadata, '{}'::jsonb));
end;
$$;
revoke execute on function public.write_audit_log(text, text, text, jsonb) from public, anon;

create or replace function public.audit_profile_privileges()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.role is distinct from old.role or new.can_validate_plans is distinct from old.can_validate_plans then
    perform public.write_audit_log('profile.privileges_changed', 'profile', new.id::text,
      jsonb_build_object('from_role', old.role, 'to_role', new.role,
                         'can_validate_plans', new.can_validate_plans));
  end if;
  return new;
end;
$$;

create trigger profiles_audit_privileges
after update on public.profiles
for each row execute function public.audit_profile_privileges();


-- ===== supabase/migrations/20261002000200_runner_profile_and_billing.sql =====
-- RUNNER 360 — Perfil deportivo, datos de salud (sensibles) y suscripciones.

-- ---------------------------------------------------------------------------
-- Perfil deportivo
-- ---------------------------------------------------------------------------
create table public.training_profiles (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  target_distance public.distance_code not null,
  level public.runner_level not null,
  experience public.running_experience not null,
  weekly_km numeric(5, 1) not null check (weekly_km between 0 and 300),
  available_weekdays smallint[] not null
    check (cardinality(available_weekdays) between 1 and 7 and available_weekdays <@ array[1,2,3,4,5,6,7]::smallint[]),
  recent_mark_distance_m integer check (recent_mark_distance_m between 400 and 100000),
  recent_mark_time_s integer check (recent_mark_time_s between 60 and 86400),
  recent_mark_date date,
  goal public.training_goal not null,
  race_date date,
  preferences jsonb not null default '{}'::jsonb,
  readiness public.readiness_status not null default 'ok',
  readiness_reasons text[] not null default '{}',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint training_profiles_mark_pair check ((recent_mark_distance_m is null) = (recent_mark_time_s is null))
);
comment on table public.training_profiles is 'Cuestionario deportivo del onboarding. Solo lo ve el titular y el staff.';

create trigger training_profiles_set_updated_at
before update on public.training_profiles
for each row execute function public.set_updated_at();

alter table public.training_profiles enable row level security;
create policy tp_select on public.training_profiles
  for select to authenticated using (user_id = (select auth.uid()) or public.is_staff());
create policy tp_insert_own on public.training_profiles
  for insert to authenticated with check (user_id = (select auth.uid()));
create policy tp_update_own on public.training_profiles
  for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- ---------------------------------------------------------------------------
-- Antecedentes de salud declarados (dato sensible: Ley 25.326, art. 2 y 7)
-- Acceso exclusivo del titular. Requiere consentimiento 'health_data' vigente.
-- ---------------------------------------------------------------------------
create table public.health_screenings (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  flags text[] not null default '{}'
    check (flags <@ array['medical_restriction','cardiovascular_or_respiratory_condition',
                          'chest_pain_or_fainting','recent_injury','pregnancy_or_postpartum','other']::text[]),
  notes text check (char_length(notes) <= 500),
  updated_at timestamptz not null default now()
);
comment on table public.health_screenings is 'Antecedentes autodeclarados. No se usan para diagnóstico. Solo el titular accede.';

create trigger health_screenings_set_updated_at
before update on public.health_screenings
for each row execute function public.set_updated_at();

alter table public.health_screenings enable row level security;
create policy hs_select_own on public.health_screenings
  for select to authenticated using (user_id = (select auth.uid()));
create policy hs_insert_own on public.health_screenings
  for insert to authenticated
  with check (user_id = (select auth.uid()) and public.has_consent((select auth.uid()), 'health_data'));
create policy hs_update_own on public.health_screenings
  for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and public.has_consent((select auth.uid()), 'health_data'));
create policy hs_delete_own on public.health_screenings
  for delete to authenticated using (user_id = (select auth.uid()));

-- ---------------------------------------------------------------------------
-- Productos, precios y suscripciones
-- ---------------------------------------------------------------------------
create type public.subscription_tier as enum ('free', 'premium');
create type public.billing_interval as enum ('month', 'year');
create type public.payment_provider as enum ('mercadopago', 'stripe', 'apple', 'google', 'manual');
create type public.subscription_status as enum ('pending', 'trialing', 'active', 'past_due', 'cancelled', 'expired');

create table public.subscription_products (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[a-z0-9_]{2,40}$'),
  name text not null check (char_length(name) between 1 and 80),
  description text not null default '',
  tier public.subscription_tier not null,
  billing_interval public.billing_interval,
  features text[] not null default '{}',
  active boolean not null default true,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint products_interval_for_paid check (tier = 'free' or billing_interval is not null)
);

create trigger subscription_products_set_updated_at
before update on public.subscription_products
for each row execute function public.set_updated_at();

create table public.product_prices (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.subscription_products (id) on delete restrict,
  currency char(3) not null check (currency ~ '^[A-Z]{3}$'),
  amount_minor bigint not null check (amount_minor >= 0),
  provider public.payment_provider,
  provider_price_id text,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
comment on column public.product_prices.amount_minor is 'Importe en unidades menores (centavos). Nunca usar float para dinero.';
-- Un único precio activo por producto, moneda y proveedor (NULL = precio de lista general). Requiere PostgreSQL 15+.
create unique index product_prices_one_active
  on public.product_prices (product_id, currency, provider) nulls not distinct where active;

create trigger product_prices_set_updated_at
before update on public.product_prices
for each row execute function public.set_updated_at();

create table public.subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  product_id uuid not null references public.subscription_products (id) on delete restrict,
  price_id uuid references public.product_prices (id) on delete set null,
  provider public.payment_provider not null,
  provider_subscription_id text,
  status public.subscription_status not null default 'pending',
  started_at timestamptz,
  current_period_start timestamptz,
  current_period_end timestamptz,
  cancel_at_period_end boolean not null default false,
  cancelled_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint subscriptions_provider_ref unique (provider, provider_subscription_id),
  constraint subscriptions_period check (current_period_end is null or current_period_start is null or current_period_end > current_period_start)
);
create index subscriptions_user_idx on public.subscriptions (user_id, status);

create trigger subscriptions_set_updated_at
before update on public.subscriptions
for each row execute function public.set_updated_at();

create table public.subscription_events (
  id bigint generated always as identity primary key,
  subscription_id uuid not null references public.subscriptions (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  from_status public.subscription_status,
  to_status public.subscription_status not null,
  source text not null default 'system',
  created_at timestamptz not null default now()
);
create index subscription_events_sub_idx on public.subscription_events (subscription_id, created_at);

create or replace function public.log_subscription_event()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' or new.status is distinct from old.status then
    insert into public.subscription_events (subscription_id, user_id, from_status, to_status, source)
    values (new.id, new.user_id, case when tg_op = 'UPDATE' then old.status end, new.status,
            coalesce(current_setting('app.subscription_event_source', true), new.provider::text));
  end if;
  return new;
end;
$$;

create trigger subscriptions_log_event
after insert or update on public.subscriptions
for each row execute function public.log_subscription_event();

-- Eventos crudos de proveedores de pago. Idempotencia por (provider, provider_event_id).
create table public.payment_events (
  id uuid primary key default gen_random_uuid(),
  provider public.payment_provider not null,
  provider_event_id text not null,
  event_type text not null,
  signature_valid boolean not null,
  payload jsonb not null,
  received_at timestamptz not null default now(),
  processed_at timestamptz,
  processing_error text,
  constraint payment_events_idempotency unique (provider, provider_event_id)
);
comment on table public.payment_events is 'Webhooks recibidos. Nunca contiene datos completos de tarjetas. Solo escribe el servidor (service_role).';

-- Acceso Premium vigente: activo, en prueba o cancelado pero dentro del período pago.
create or replace function public.has_premium(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.subscriptions s
    join public.subscription_products p on p.id = s.product_id
    where s.user_id = p_user
      and p.tier = 'premium'
      and (
        (s.status in ('active', 'trialing', 'past_due') and (s.current_period_end is null or s.current_period_end > now()))
        or (s.status = 'cancelled' and s.current_period_end > now())
      )
  );
$$;

alter table public.subscription_products enable row level security;
alter table public.product_prices enable row level security;
alter table public.subscriptions enable row level security;
alter table public.subscription_events enable row level security;
alter table public.payment_events enable row level security;

create policy products_public_read on public.subscription_products
  for select to anon, authenticated using (active or public.is_admin());
create policy products_admin_write on public.subscription_products
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

create policy prices_public_read on public.product_prices
  for select to anon, authenticated using (active or public.is_admin());
create policy prices_admin_write on public.product_prices
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

create policy subscriptions_select on public.subscriptions
  for select to authenticated using (user_id = (select auth.uid()) or public.is_admin());
create policy subscriptions_admin_write on public.subscriptions
  for all to authenticated using (public.is_admin()) with check (public.is_admin() and provider = 'manual');

create policy sub_events_select on public.subscription_events
  for select to authenticated using (user_id = (select auth.uid()) or public.is_admin());

create policy payment_events_admin_read on public.payment_events
  for select to authenticated using (public.is_admin());

create or replace function public.audit_price_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.write_audit_log('price.' || lower(tg_op), 'product_price',
    coalesce(new.id, old.id)::text,
    jsonb_build_object('currency', coalesce(new.currency, old.currency),
                       'amount_minor', coalesce(new.amount_minor, old.amount_minor),
                       'active', coalesce(new.active, old.active)));
  return coalesce(new, old);
end;
$$;

create trigger product_prices_audit
after insert or update or delete on public.product_prices
for each row execute function public.audit_price_change();


-- ===== supabase/migrations/20261002000300_training_plans.sql =====
-- RUNNER 360 — Planes de entrenamiento versionados, inscripciones y calendario individual.
-- Una versión publicada o archivada es inmutable: los cambios se hacen clonando una nueva versión.

create type public.plan_version_status as enum ('draft', 'in_review', 'published', 'archived');
create type public.session_type as enum ('easy_run', 'long_run', 'intervals', 'tempo', 'recovery', 'rest', 'strength', 'test');
create type public.intensity_level as enum ('very_low', 'low', 'moderate', 'high', 'very_high');
create type public.user_plan_status as enum ('active', 'completed', 'cancelled');
create type public.calendar_status as enum ('pending', 'completed', 'modified', 'skipped');

-- ---------------------------------------------------------------------------
-- Catálogo
-- ---------------------------------------------------------------------------
create table public.training_plans (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique check (slug ~ '^[a-z0-9-]{3,80}$'),
  distance public.distance_code not null,
  level public.runner_level not null,
  name text not null check (char_length(name) between 1 and 120),
  description text not null default '',
  is_premium boolean not null default true,
  archived_at timestamptz,
  created_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index training_plans_distance_level_idx on public.training_plans (distance, level);
create trigger training_plans_set_updated_at before update on public.training_plans
for each row execute function public.set_updated_at();

create table public.training_plan_versions (
  id uuid primary key default gen_random_uuid(),
  plan_id uuid not null references public.training_plans (id) on delete restrict,
  version_number integer not null check (version_number >= 1),
  status public.plan_version_status not null default 'draft',
  is_demo boolean not null default false,
  name text not null check (char_length(name) between 1 and 120),
  objective text not null default '',
  duration_weeks smallint not null check (duration_weeks between 1 and 24),
  sessions_per_week smallint not null check (sessions_per_week between 1 and 7),
  entry_requirements jsonb not null default '{}'::jsonb,
  progression_rules jsonb not null default '{}'::jsonb,
  start_week_rules jsonb not null default '[]'::jsonb,
  change_notes text not null default '',
  validated_by uuid references public.profiles (id) on delete set null,
  validated_at timestamptz,
  validation_notes text not null default '',
  published_by uuid references public.profiles (id) on delete set null,
  published_at timestamptz,
  archived_at timestamptz,
  created_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint plan_versions_number_unique unique (plan_id, version_number),
  constraint plan_versions_validation_pair check ((validated_by is null) = (validated_at is null))
);
create unique index plan_versions_one_published on public.training_plan_versions (plan_id) where status = 'published';
create index plan_versions_status_idx on public.training_plan_versions (status);
create trigger training_plan_versions_set_updated_at before update on public.training_plan_versions
for each row execute function public.set_updated_at();

create table public.training_plan_weeks (
  id uuid primary key default gen_random_uuid(),
  version_id uuid not null references public.training_plan_versions (id) on delete cascade,
  week_number smallint not null check (week_number between 1 and 24),
  focus text not null default '',
  notes text not null default '',
  constraint plan_weeks_unique unique (version_id, week_number)
);

create table public.training_sessions (
  id uuid primary key default gen_random_uuid(),
  version_id uuid not null references public.training_plan_versions (id) on delete cascade,
  week_id uuid not null references public.training_plan_weeks (id) on delete cascade,
  week_number smallint not null check (week_number between 1 and 24),
  session_number smallint not null check (session_number between 1 and 7),
  session_type public.session_type not null,
  title text not null check (char_length(title) between 1 and 120),
  objective text not null default '',
  distance_m integer check (distance_m > 0 and distance_m <= 100000),
  duration_s integer check (duration_s > 0 and duration_s <= 21600),
  intensity public.intensity_level not null,
  rpe_min smallint check (rpe_min between 1 and 10),
  rpe_max smallint check (rpe_max between 1 and 10),
  warmup text not null default '',
  main_set text not null default '',
  cooldown text not null default '',
  notes text not null default '',
  progression_criteria text not null default '',
  stop_criteria text not null default '',
  constraint sessions_unique unique (version_id, week_number, session_number),
  constraint sessions_volume check (session_type = 'rest' or distance_m is not null or duration_s is not null),
  constraint sessions_rpe_order check (rpe_min is null or rpe_max is null or rpe_min <= rpe_max)
);
create index training_sessions_week_idx on public.training_sessions (week_id);

create table public.training_session_exercises (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.training_sessions (id) on delete cascade,
  position smallint not null check (position >= 1),
  name text not null check (char_length(name) between 1 and 120),
  sets smallint check (sets between 1 and 20),
  reps smallint check (reps between 1 and 200),
  duration_s integer check (duration_s between 1 and 3600),
  rest_s integer check (rest_s between 0 and 1800),
  notes text not null default '',
  constraint exercises_position_unique unique (session_id, position)
);

create table public.training_plan_schedule_variants (
  id uuid primary key default gen_random_uuid(),
  version_id uuid not null references public.training_plan_versions (id) on delete cascade,
  code text not null check (char_length(code) between 1 and 40),
  label text not null check (char_length(label) between 1 and 120),
  weekdays smallint[] not null
    check (cardinality(weekdays) between 1 and 7 and weekdays <@ array[1,2,3,4,5,6,7]::smallint[]),
  priority smallint not null default 0,
  constraint variants_code_unique unique (version_id, code)
);
comment on table public.training_plan_schedule_variants is 'Distribuciones semanales aprobadas: weekdays[i] es el día ISO de la sesión i+1.';

-- ---------------------------------------------------------------------------
-- Inscripciones y calendario individual
-- ---------------------------------------------------------------------------
create table public.user_training_plans (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  plan_version_id uuid not null references public.training_plan_versions (id) on delete restrict,
  variant_id uuid not null references public.training_plan_schedule_variants (id) on delete restrict,
  start_date date not null check (extract(isodow from start_date) = 1),
  start_week smallint not null check (start_week >= 1),
  race_date date,
  status public.user_plan_status not null default 'active',
  ended_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index user_training_plans_one_active on public.user_training_plans (user_id) where status = 'active';
create index user_training_plans_version_idx on public.user_training_plans (plan_version_id);
create trigger user_training_plans_set_updated_at before update on public.user_training_plans
for each row execute function public.set_updated_at();

create table public.user_training_calendar (
  id uuid primary key default gen_random_uuid(),
  user_plan_id uuid not null references public.user_training_plans (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  session_id uuid not null references public.training_sessions (id) on delete restrict,
  week_number smallint not null,
  session_number smallint not null,
  scheduled_date date not null,
  status public.calendar_status not null default 'pending',
  updated_at timestamptz not null default now(),
  constraint calendar_unique unique (user_plan_id, week_number, session_number)
);
create index user_training_calendar_user_date_idx on public.user_training_calendar (user_id, scheduled_date);
create trigger user_training_calendar_set_updated_at before update on public.user_training_calendar
for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------------
-- Funciones de acceso
-- ---------------------------------------------------------------------------
create or replace function public.can_read_plan_content(p_version uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.is_staff()
    or exists (
      select 1
      from public.training_plan_versions v
      join public.training_plans p on p.id = v.plan_id
      where v.id = p_version
        and v.status = 'published'
        and (not p.is_premium or public.has_premium((select auth.uid())))
    )
    or exists (
      select 1 from public.user_training_plans up
      where up.plan_version_id = p_version and up.user_id = (select auth.uid())
    );
$$;

-- ---------------------------------------------------------------------------
-- Inmutabilidad y ciclo de vida
-- ---------------------------------------------------------------------------
create or replace function public.guard_plan_child()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_version uuid;
  v_status public.plan_version_status;
begin
  if tg_table_name = 'training_session_exercises' then
    select s.version_id into v_version from public.training_sessions s
    where s.id = coalesce(new.session_id, old.session_id);
  else
    v_version := coalesce(new.version_id, old.version_id);
  end if;
  select v.status into v_status from public.training_plan_versions v where v.id = v_version;
  -- v_status nulo: la versión se está borrando en cascada (solo posible en borradores).
  if v_status is not null and v_status <> 'draft' then
    raise exception 'La versión del plan no es editable (estado: %). Creá una nueva versión.', v_status
      using errcode = '55000';
  end if;
  return coalesce(new, old);
end;
$$;

create trigger guard_weeks before insert or update or delete on public.training_plan_weeks
for each row execute function public.guard_plan_child();
create trigger guard_sessions before insert or update or delete on public.training_sessions
for each row execute function public.guard_plan_child();
create trigger guard_exercises before insert or update or delete on public.training_session_exercises
for each row execute function public.guard_plan_child();
create trigger guard_variants before insert or update or delete on public.training_plan_schedule_variants
for each row execute function public.guard_plan_child();

create or replace function public.guard_plan_version()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_weeks integer;
  v_sessions integer;
  v_incomplete integer;
  v_variants integer;
  v_validator_ok boolean;
begin
  if tg_op = 'DELETE' then
    if old.status <> 'draft' then
      raise exception 'Solo se pueden eliminar versiones en borrador' using errcode = '55000';
    end if;
    return old;
  end if;

  if tg_op = 'INSERT' then
    if new.status not in ('draft') and (select auth.uid()) is not null then
      raise exception 'Las versiones nuevas se crean como borrador' using errcode = '55000';
    end if;
    return new;
  end if;

  -- UPDATE
  if old.status in ('published', 'archived') then
    if (to_jsonb(new) - array['status', 'archived_at', 'updated_at'])
       <> (to_jsonb(old) - array['status', 'archived_at', 'updated_at']) then
      raise exception 'Una versión publicada o archivada es inmutable. Creá una nueva versión.' using errcode = '55000';
    end if;
  end if;

  if new.status is distinct from old.status then
    if not (
      (old.status = 'draft' and new.status = 'in_review') or
      (old.status = 'in_review' and new.status in ('draft', 'published')) or
      (old.status = 'published' and new.status = 'archived')
    ) then
      raise exception 'Transición de estado no permitida: % -> %', old.status, new.status using errcode = '55000';
    end if;

    if new.status = 'draft' then
      new.validated_by := null;
      new.validated_at := null;
    end if;

    if new.status = 'archived' then
      new.archived_at := now();
    end if;

    if new.status = 'published' then
      if (select auth.uid()) is not null and not public.is_admin() then
        raise exception 'Solo un administrador puede publicar planes' using errcode = '42501';
      end if;
      if not new.is_demo then
        select coalesce(p.can_validate_plans, false) into v_validator_ok
        from public.profiles p where p.id = new.validated_by;
        if new.validated_by is null or not coalesce(v_validator_ok, false) then
          raise exception 'Falta la validación profesional registrada' using errcode = '55000';
        end if;
      end if;
      if new.duration_weeks < 8 or new.duration_weeks > 24 then
        raise exception 'La duración debe estar entre 8 y 24 semanas' using errcode = '55000';
      end if;
      select count(*) into v_weeks from public.training_plan_weeks w where w.version_id = new.id;
      select count(*) into v_sessions from public.training_sessions s where s.version_id = new.id;
      select count(*) into v_incomplete from public.training_sessions s
        where s.version_id = new.id and s.session_type <> 'rest'
          and (btrim(s.main_set) = '' or btrim(s.stop_criteria) = '');
      select count(*) into v_variants from public.training_plan_schedule_variants sv
        where sv.version_id = new.id and cardinality(sv.weekdays) = new.sessions_per_week;
      if v_weeks <> new.duration_weeks
         or v_sessions <> new.duration_weeks * new.sessions_per_week
         or v_incomplete > 0
         or v_variants = 0 then
        raise exception 'La versión no cumple los criterios mínimos de publicación (semanas %, sesiones %, incompletas %, variantes %)',
          v_weeks, v_sessions, v_incomplete, v_variants using errcode = '55000';
      end if;
      new.published_at := now();
      new.published_by := (select auth.uid());
    end if;
  end if;
  return new;
end;
$$;

create trigger guard_plan_versions before insert or update or delete on public.training_plan_versions
for each row execute function public.guard_plan_version();

create or replace function public.audit_plan_version_status()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.status is distinct from old.status then
    perform public.write_audit_log('plan_version.' || new.status::text, 'training_plan_version', new.id::text,
      jsonb_build_object('from', old.status, 'to', new.status, 'version_number', new.version_number));
  end if;
  return new;
end;
$$;
create trigger audit_plan_versions after update on public.training_plan_versions
for each row execute function public.audit_plan_version_status();

-- Firma de validación profesional (admin o entrenador habilitado). Solo en revisión.
create or replace function public.sign_off_plan_version(p_version uuid, p_notes text default '')
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
begin
  if not exists (select 1 from public.profiles where id = v_uid and can_validate_plans and role in ('admin', 'coach')) then
    raise exception 'No tenés permiso para validar planes' using errcode = '42501';
  end if;
  update public.training_plan_versions
     set validated_by = v_uid, validated_at = now(), validation_notes = coalesce(p_notes, '')
   where id = p_version and status = 'in_review';
  if not found then
    raise exception 'La versión debe estar en revisión para validarse' using errcode = '55000';
  end if;
  perform public.write_audit_log('plan_version.signed_off', 'training_plan_version', p_version::text, '{}'::jsonb);
end;
$$;

-- Publica una versión y archiva la publicada anterior del mismo plan, en una transacción.
create or replace function public.publish_plan_version(p_version uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_plan uuid;
begin
  if not public.is_admin() then
    raise exception 'Solo un administrador puede publicar planes' using errcode = '42501';
  end if;
  select plan_id into v_plan from public.training_plan_versions where id = p_version and status = 'in_review';
  if v_plan is null then
    raise exception 'Solo se publican versiones en revisión' using errcode = '55000';
  end if;
  update public.training_plan_versions set status = 'archived'
   where plan_id = v_plan and status = 'published';
  update public.training_plan_versions set status = 'published' where id = p_version;
end;
$$;

-- Crea un nuevo borrador copiando por completo una versión existente.
create or replace function public.clone_plan_version(p_version uuid, p_change_notes text default '')
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_new uuid;
  v_src public.training_plan_versions%rowtype;
begin
  if not public.is_admin() then
    raise exception 'Solo un administrador puede crear versiones' using errcode = '42501';
  end if;
  select * into v_src from public.training_plan_versions where id = p_version;
  if not found then raise exception 'Versión inexistente' using errcode = 'P0002'; end if;

  insert into public.training_plan_versions (
    plan_id, version_number, status, is_demo, name, objective, duration_weeks, sessions_per_week,
    entry_requirements, progression_rules, start_week_rules, change_notes, created_by)
  select v_src.plan_id, max(version_number) + 1, 'draft', v_src.is_demo, v_src.name, v_src.objective,
         v_src.duration_weeks, v_src.sessions_per_week, v_src.entry_requirements, v_src.progression_rules,
         v_src.start_week_rules, coalesce(p_change_notes, ''), (select auth.uid())
  from public.training_plan_versions where plan_id = v_src.plan_id
  returning id into v_new;

  insert into public.training_plan_weeks (version_id, week_number, focus, notes)
  select v_new, week_number, focus, notes from public.training_plan_weeks where version_id = p_version;

  insert into public.training_sessions (
    version_id, week_id, week_number, session_number, session_type, title, objective, distance_m, duration_s,
    intensity, rpe_min, rpe_max, warmup, main_set, cooldown, notes, progression_criteria, stop_criteria)
  select v_new, nw.id, s.week_number, s.session_number, s.session_type, s.title, s.objective, s.distance_m,
         s.duration_s, s.intensity, s.rpe_min, s.rpe_max, s.warmup, s.main_set, s.cooldown, s.notes,
         s.progression_criteria, s.stop_criteria
  from public.training_sessions s
  join public.training_plan_weeks nw on nw.version_id = v_new and nw.week_number = s.week_number
  where s.version_id = p_version;

  insert into public.training_session_exercises (session_id, position, name, sets, reps, duration_s, rest_s, notes)
  select ns.id, e.position, e.name, e.sets, e.reps, e.duration_s, e.rest_s, e.notes
  from public.training_session_exercises e
  join public.training_sessions os on os.id = e.session_id and os.version_id = p_version
  join public.training_sessions ns on ns.version_id = v_new
       and ns.week_number = os.week_number and ns.session_number = os.session_number;

  insert into public.training_plan_schedule_variants (version_id, code, label, weekdays, priority)
  select v_new, code, label, weekdays, priority from public.training_plan_schedule_variants where version_id = p_version;

  perform public.write_audit_log('plan_version.cloned', 'training_plan_version', v_new::text,
    jsonb_build_object('source', p_version));
  return v_new;
end;
$$;

revoke execute on function public.sign_off_plan_version(uuid, text) from public, anon;
revoke execute on function public.publish_plan_version(uuid) from public, anon;
revoke execute on function public.clone_plan_version(uuid, text) from public, anon;

-- Integridad de inscripciones y calendario.
create or replace function public.guard_user_plan()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if not exists (select 1 from public.training_plan_versions v where v.id = new.plan_version_id and v.status = 'published') then
      raise exception 'Solo podés inscribirte en planes publicados' using errcode = '55000';
    end if;
    if not exists (select 1 from public.training_plan_schedule_variants sv
                   where sv.id = new.variant_id and sv.version_id = new.plan_version_id) then
      raise exception 'La variante no pertenece a la versión del plan' using errcode = '55000';
    end if;
    return new;
  end if;
  -- UPDATE por el titular: solo puede cambiar el estado.
  if (select auth.uid()) is not null and not public.is_admin() then
    if (to_jsonb(new) - array['status', 'ended_at', 'updated_at']) <> (to_jsonb(old) - array['status', 'ended_at', 'updated_at']) then
      raise exception 'Solo se puede modificar el estado de la inscripción' using errcode = '42501';
    end if;
    if old.status <> 'active' then
      raise exception 'La inscripción ya está cerrada' using errcode = '55000';
    end if;
  end if;
  if new.status <> 'active' and old.status = 'active' then
    new.ended_at := now();
  end if;
  return new;
end;
$$;
create trigger guard_user_training_plans before insert or update on public.user_training_plans
for each row execute function public.guard_user_plan();

create or replace function public.guard_calendar_entry()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if not exists (
      select 1 from public.user_training_plans up
      join public.training_sessions s on s.version_id = up.plan_version_id
      where up.id = new.user_plan_id and up.user_id = new.user_id
        and s.id = new.session_id and s.week_number = new.week_number and s.session_number = new.session_number
    ) then
      raise exception 'La sesión no corresponde a la inscripción' using errcode = '55000';
    end if;
    return new;
  end if;
  if (select auth.uid()) is not null and not public.is_admin() then
    if (to_jsonb(new) - array['status', 'updated_at']) <> (to_jsonb(old) - array['status', 'updated_at']) then
      raise exception 'Solo se puede modificar el estado de la sesión del calendario' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;
create trigger guard_user_training_calendar before insert or update on public.user_training_calendar
for each row execute function public.guard_calendar_entry();

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table public.training_plans enable row level security;
alter table public.training_plan_versions enable row level security;
alter table public.training_plan_weeks enable row level security;
alter table public.training_sessions enable row level security;
alter table public.training_session_exercises enable row level security;
alter table public.training_plan_schedule_variants enable row level security;
alter table public.user_training_plans enable row level security;
alter table public.user_training_calendar enable row level security;

-- Catálogo: metadatos visibles para usuarios autenticados cuando hay una versión publicada.
create policy plans_read on public.training_plans for select to authenticated
  using (public.is_staff() or exists (
    select 1 from public.training_plan_versions v where v.plan_id = training_plans.id and v.status = 'published'));
create policy plans_admin_write on public.training_plans for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

create policy versions_read on public.training_plan_versions for select to authenticated
  using (status = 'published' or public.is_staff() or exists (
    select 1 from public.user_training_plans up
    where up.plan_version_id = training_plan_versions.id and up.user_id = (select auth.uid())));
create policy versions_admin_write on public.training_plan_versions for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- Contenido: requiere acceso (plan gratuito, Premium vigente o inscripción previa).
create policy weeks_read on public.training_plan_weeks for select to authenticated
  using (public.can_read_plan_content(version_id));
create policy weeks_admin_write on public.training_plan_weeks for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

create policy sessions_read on public.training_sessions for select to authenticated
  using (public.can_read_plan_content(version_id));
create policy sessions_admin_write on public.training_sessions for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

create policy exercises_read on public.training_session_exercises for select to authenticated
  using (exists (select 1 from public.training_sessions s where s.id = training_session_exercises.session_id and public.can_read_plan_content(s.version_id)));
create policy exercises_admin_write on public.training_session_exercises for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

create policy variants_read on public.training_plan_schedule_variants for select to authenticated
  using (public.can_read_plan_content(version_id));
create policy variants_admin_write on public.training_plan_schedule_variants for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

create policy user_plans_select on public.user_training_plans for select to authenticated
  using (user_id = (select auth.uid()) or public.is_staff());
create policy user_plans_insert_own on public.user_training_plans for insert to authenticated
  with check (user_id = (select auth.uid()) and public.can_read_plan_content(plan_version_id));
create policy user_plans_update_own on public.user_training_plans for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

create policy calendar_select on public.user_training_calendar for select to authenticated
  using (user_id = (select auth.uid()) or public.is_staff());
create policy calendar_insert_own on public.user_training_calendar for insert to authenticated
  with check (user_id = (select auth.uid()));
create policy calendar_update_own on public.user_training_calendar for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));


-- ===== supabase/migrations/20261002000400_activity_and_content.sql =====
-- RUNNER 360 — Registros de entrenamiento, hidratación, competencias, contenidos e incidencias.

create type public.workout_status as enum ('completed', 'modified', 'skipped');
create type public.beverage_type as enum ('water', 'sports_drink', 'electrolytes', 'gel', 'other');
create type public.hydration_context as enum ('daily', 'training', 'competition');
create type public.competition_status as enum ('planned', 'completed', 'dns', 'dnf');
create type public.content_category as enum ('hydration', 'training', 'injury_prevention', 'nutrition', 'general');
create type public.content_status as enum ('draft', 'published', 'archived');
create type public.incident_status as enum ('open', 'in_progress', 'resolved');

-- ---------------------------------------------------------------------------
-- Entrenamientos
-- ---------------------------------------------------------------------------
create table public.workout_logs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  calendar_entry_id uuid references public.user_training_calendar (id) on delete set null,
  workout_date date not null,
  started_at timestamptz,
  status public.workout_status not null default 'completed',
  distance_m integer check (distance_m between 0 and 400000),
  duration_s integer check (duration_s between 1 and 172800),
  avg_pace_s_per_km numeric(8, 2) generated always as (
    case when distance_m > 0 and duration_s > 0 then round(duration_s * 1000.0 / distance_m, 2) end
  ) stored,
  avg_hr smallint check (avg_hr between 30 and 250),
  max_hr smallint check (max_hr between 30 and 250),
  elevation_gain_m integer check (elevation_gain_m between 0 and 10000),
  rpe smallint check (rpe between 1 and 10),
  pain_reported boolean not null default false,
  comments text check (char_length(comments) <= 2000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint workout_logs_active_requires_duration check (status = 'skipped' or duration_s is not null),
  constraint workout_logs_hr_order check (avg_hr is null or max_hr is null or avg_hr <= max_hr)
);
comment on column public.workout_logs.workout_date is 'Fecha local del entrenamiento según la zona horaria del usuario (para agregados semanales).';
create index workout_logs_user_date_idx on public.workout_logs (user_id, workout_date desc);
create unique index workout_logs_one_per_calendar_entry on public.workout_logs (calendar_entry_id) where calendar_entry_id is not null;

create trigger workout_logs_set_updated_at before update on public.workout_logs
for each row execute function public.set_updated_at();

-- Sincroniza el estado del calendario con el registro asociado.
create or replace function public.sync_calendar_from_workout()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op in ('UPDATE', 'DELETE') and old.calendar_entry_id is not null
     and (tg_op = 'DELETE' or new.calendar_entry_id is distinct from old.calendar_entry_id) then
    update public.user_training_calendar set status = 'pending'
     where id = old.calendar_entry_id and user_id = old.user_id;
  end if;
  if tg_op in ('INSERT', 'UPDATE') and new.calendar_entry_id is not null then
    update public.user_training_calendar set status = new.status::text::public.calendar_status
     where id = new.calendar_entry_id and user_id = new.user_id;
    if not found then
      raise exception 'La sesión planificada no pertenece al usuario' using errcode = '42501';
    end if;
  end if;
  return coalesce(new, old);
end;
$$;

create trigger workout_logs_sync_calendar
after insert or update or delete on public.workout_logs
for each row execute function public.sync_calendar_from_workout();

create table public.workout_splits (
  id uuid primary key default gen_random_uuid(),
  workout_id uuid not null references public.workout_logs (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  split_index smallint not null check (split_index between 1 and 500),
  distance_m integer not null check (distance_m between 1 and 100000),
  duration_s integer not null check (duration_s between 1 and 86400),
  constraint workout_splits_unique unique (workout_id, split_index)
);

alter table public.workout_logs enable row level security;
alter table public.workout_splits enable row level security;

create policy workouts_select on public.workout_logs for select to authenticated
  using (user_id = (select auth.uid()) or public.is_staff());
create policy workouts_insert_own on public.workout_logs for insert to authenticated
  with check (user_id = (select auth.uid()));
create policy workouts_update_own on public.workout_logs for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy workouts_delete_own on public.workout_logs for delete to authenticated
  using (user_id = (select auth.uid()));

create policy splits_select on public.workout_splits for select to authenticated
  using (user_id = (select auth.uid()) or public.is_staff());
create policy splits_write_own on public.workout_splits for all to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and exists (
    select 1 from public.workout_logs w where w.id = workout_splits.workout_id and w.user_id = (select auth.uid())));

-- ---------------------------------------------------------------------------
-- Competencias
-- ---------------------------------------------------------------------------
create table public.competitions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  name text not null check (char_length(name) between 1 and 120),
  distance_code public.distance_code,
  distance_m integer not null check (distance_m between 100 and 400000),
  event_date date not null,
  location text check (char_length(location) <= 120),
  target_time_s integer check (target_time_s between 60 and 172800),
  user_plan_id uuid references public.user_training_plans (id) on delete set null,
  status public.competition_status not null default 'planned',
  notes text check (char_length(notes) <= 1000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index competitions_user_date_idx on public.competitions (user_id, event_date desc);
create trigger competitions_set_updated_at before update on public.competitions
for each row execute function public.set_updated_at();

create table public.competition_results (
  id uuid primary key default gen_random_uuid(),
  competition_id uuid not null unique references public.competitions (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  finish_time_s integer not null check (finish_time_s between 60 and 172800),
  is_official boolean not null default false,
  notes text check (char_length(notes) <= 1000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
comment on table public.competition_results is 'Resultados REALES informados por el usuario. Las estimaciones nunca se guardan aquí.';
create trigger competition_results_set_updated_at before update on public.competition_results
for each row execute function public.set_updated_at();

create table public.competition_splits (
  id uuid primary key default gen_random_uuid(),
  result_id uuid not null references public.competition_results (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  split_index smallint not null check (split_index between 1 and 500),
  cumulative_distance_m integer not null check (cumulative_distance_m between 1 and 400000),
  cumulative_time_s integer not null check (cumulative_time_s between 1 and 172800),
  constraint competition_splits_unique unique (result_id, split_index)
);

alter table public.competitions enable row level security;
alter table public.competition_results enable row level security;
alter table public.competition_splits enable row level security;

create policy competitions_own on public.competitions for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy competitions_staff_read on public.competitions for select to authenticated using (public.is_staff());

create policy results_own on public.competition_results for all to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and exists (
    select 1 from public.competitions c where c.id = competition_results.competition_id and c.user_id = (select auth.uid())));

create policy comp_splits_own on public.competition_splits for all to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and exists (
    select 1 from public.competition_results r where r.id = competition_splits.result_id and r.user_id = (select auth.uid())));

-- Marcas personales: mejor resultado real por distancia estándar.
create view public.personal_records
with (security_invoker = true) as
select distinct on (c.user_id, c.distance_code)
  c.user_id, c.distance_code, r.finish_time_s, c.event_date, c.name as competition_name, c.id as competition_id
from public.competitions c
join public.competition_results r on r.competition_id = c.id
where c.distance_code is not null and c.status = 'completed'
order by c.user_id, c.distance_code, r.finish_time_s asc, c.event_date asc;

-- ---------------------------------------------------------------------------
-- Hidratación
-- ---------------------------------------------------------------------------
create table public.hydration_logs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  log_date date not null,
  logged_at timestamptz not null default now(),
  beverage public.beverage_type not null default 'water',
  context public.hydration_context not null default 'daily',
  volume_ml integer not null check (volume_ml between 0 and 5000),
  carbs_g smallint check (carbs_g between 0 and 200),
  workout_id uuid references public.workout_logs (id) on delete set null,
  competition_id uuid references public.competitions (id) on delete set null,
  notes text check (char_length(notes) <= 300),
  created_at timestamptz not null default now(),
  constraint hydration_volume_required check (volume_ml > 0 or beverage = 'gel')
);
create index hydration_logs_user_date_idx on public.hydration_logs (user_id, log_date desc);

create table public.hydration_reminders (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  label text not null check (char_length(label) between 1 and 60),
  time_of_day time not null,
  weekdays smallint[] not null default '{1,2,3,4,5,6,7}'
    check (cardinality(weekdays) between 1 and 7 and weekdays <@ array[1,2,3,4,5,6,7]::smallint[]),
  enabled boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index hydration_reminders_user_idx on public.hydration_reminders (user_id);
create trigger hydration_reminders_set_updated_at before update on public.hydration_reminders
for each row execute function public.set_updated_at();

alter table public.hydration_logs enable row level security;
alter table public.hydration_reminders enable row level security;
create policy hydration_logs_own on public.hydration_logs for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy hydration_reminders_own on public.hydration_reminders for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- ---------------------------------------------------------------------------
-- Contenidos educativos
-- ---------------------------------------------------------------------------
create table public.educational_contents (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique check (slug ~ '^[a-z0-9-]{3,80}$'),
  title text not null check (char_length(title) between 1 and 160),
  summary text not null default '',
  body text not null default '',
  category public.content_category not null default 'general',
  is_premium boolean not null default false,
  status public.content_status not null default 'draft',
  reviewed_by uuid references public.profiles (id) on delete set null,
  reviewed_at timestamptz,
  published_at timestamptz,
  created_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index educational_contents_status_idx on public.educational_contents (status, category);
create trigger educational_contents_set_updated_at before update on public.educational_contents
for each row execute function public.set_updated_at();

alter table public.educational_contents enable row level security;
create policy contents_public_read on public.educational_contents for select to anon, authenticated
  using ((status = 'published' and not is_premium) or public.is_staff());
create policy contents_premium_read on public.educational_contents for select to authenticated
  using (status = 'published' and is_premium and public.has_premium((select auth.uid())));
create policy contents_admin_write on public.educational_contents for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- ---------------------------------------------------------------------------
-- Incidencias y reportes de error
-- ---------------------------------------------------------------------------
create table public.incident_reports (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references public.profiles (id) on delete set null,
  category text not null check (category in ('bug', 'content', 'billing', 'other')),
  message text not null check (char_length(message) between 5 and 2000),
  page_path text check (char_length(page_path) <= 200),
  status public.incident_status not null default 'open',
  admin_notes text not null default '',
  created_at timestamptz not null default now(),
  resolved_at timestamptz
);
create index incident_reports_status_idx on public.incident_reports (status, created_at desc);

alter table public.incident_reports enable row level security;
create policy incidents_insert_own on public.incident_reports for insert to authenticated
  with check (user_id = (select auth.uid()) and status = 'open' and admin_notes = '');
create policy incidents_select on public.incident_reports for select to authenticated
  using (user_id = (select auth.uid()) or public.is_admin());
create policy incidents_admin_update on public.incident_reports for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- ---------------------------------------------------------------------------
-- Estadísticas de negocio agregadas (sin datos personales). Solo administradores.
-- ---------------------------------------------------------------------------
create or replace function public.admin_business_stats()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'users_total', (select count(*) from public.profiles),
    'users_onboarded', (select count(*) from public.profiles where onboarding_completed_at is not null),
    'users_last_30d', (select count(*) from public.profiles where created_at > now() - interval '30 days'),
    'premium_active', (select count(distinct user_id) from public.subscriptions s
                        where s.status in ('active', 'trialing') and (s.current_period_end is null or s.current_period_end > now())),
    'active_plans', (select count(*) from public.user_training_plans where status = 'active'),
    'workouts_last_30d', (select count(*) from public.workout_logs where created_at > now() - interval '30 days'),
    'open_incidents', (select count(*) from public.incident_reports where status <> 'resolved'),
    'payment_events_failed', (select count(*) from public.payment_events where processing_error is not null)
  );
end;
$$;
revoke execute on function public.admin_business_stats() from public, anon;


-- ===== supabase/migrations/20261002000500_premium_features.sql =====
-- RUNNER 360 — Funcionalidades Premium configurables desde administración, con control en backend.

create table public.app_features (
  key text primary key check (key ~ '^[a-z_]{2,40}$'),
  label text not null check (char_length(label) between 1 and 80),
  requires_premium boolean not null default true,
  updated_at timestamptz not null default now()
);
comment on table public.app_features is 'Qué funciones requieren Premium. Editable por administradores; se aplica en RLS.';

create trigger app_features_set_updated_at before update on public.app_features
for each row execute function public.set_updated_at();

alter table public.app_features enable row level security;
create policy features_read on public.app_features for select to anon, authenticated using (true);
create policy features_admin_write on public.app_features for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

insert into public.app_features (key, label, requires_premium) values
  ('hydration', 'Hidratación', true),
  ('competitions', 'Competencias', true),
  ('advanced_stats', 'Estadísticas avanzadas', true);

create or replace function public.can_use_feature(p_feature text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.is_staff()
      or coalesce((select not f.requires_premium from public.app_features f where f.key = p_feature), false)
      or public.has_premium((select auth.uid()));
$$;

-- Escritura de módulos Premium: además de ser el titular, la función debe estar habilitada.
-- La lectura y el borrado de datos propios se mantienen siempre (derecho de acceso y supresión).
drop policy hydration_logs_own on public.hydration_logs;
create policy hydration_logs_select_own on public.hydration_logs for select to authenticated
  using (user_id = (select auth.uid()));
create policy hydration_logs_delete_own on public.hydration_logs for delete to authenticated
  using (user_id = (select auth.uid()));
create policy hydration_logs_insert_own on public.hydration_logs for insert to authenticated
  with check (user_id = (select auth.uid()) and public.can_use_feature('hydration'));
create policy hydration_logs_update_own on public.hydration_logs for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()) and public.can_use_feature('hydration'));

drop policy hydration_reminders_own on public.hydration_reminders;
create policy hydration_reminders_select_own on public.hydration_reminders for select to authenticated
  using (user_id = (select auth.uid()));
create policy hydration_reminders_delete_own on public.hydration_reminders for delete to authenticated
  using (user_id = (select auth.uid()));
create policy hydration_reminders_insert_own on public.hydration_reminders for insert to authenticated
  with check (user_id = (select auth.uid()) and public.can_use_feature('hydration'));
create policy hydration_reminders_update_own on public.hydration_reminders for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()) and public.can_use_feature('hydration'));

drop policy competitions_own on public.competitions;
create policy competitions_select_own on public.competitions for select to authenticated
  using (user_id = (select auth.uid()));
create policy competitions_delete_own on public.competitions for delete to authenticated
  using (user_id = (select auth.uid()));
create policy competitions_insert_own on public.competitions for insert to authenticated
  with check (user_id = (select auth.uid()) and public.can_use_feature('competitions'));
create policy competitions_update_own on public.competitions for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()) and public.can_use_feature('competitions'));


-- ===== supabase/migrations/20261012000100_plan_library.sql =====
-- RUNNER 360 — Biblioteca de planes de running (18 planes, contenido importado y versionado).
-- Separa el CATÁLOGO (inmutable, clave content_version) del ESTADO DEL USUARIO.
-- Solo agrega objetos nuevos y columnas opcionales en workout_logs.
-- Reversión: supabase/rollback/20261012000100_plan_library.down.sql

-- ===========================================================================
-- Catálogo
-- ===========================================================================
create table public.library_versions (
  content_version text primary key check (content_version ~ '^[0-9A-Za-z.-]{1,40}$'),
  schema_version text not null check (schema_version ~ '^\d+\.\d+\.\d+$'),
  language text not null,
  checksum text not null check (checksum ~ '^[0-9a-f]{64}$'),
  is_current boolean not null default false,
  source jsonb not null,
  model_runner_assumptions jsonb not null,
  category_legend jsonb not null,
  zone_map jsonb not null,
  load_monitoring jsonb not null,
  practical_rules jsonb not null,
  safety jsonb not null,
  individual_adaptation jsonb not null,
  glossary jsonb not null,
  bibliography jsonb not null,
  imported_at timestamptz not null default now()
);
comment on table public.library_versions is 'Una fila por content_version importada. Textos globales tal cual vienen en el JSON.';
create unique index library_versions_one_current on public.library_versions (is_current) where is_current;

create table public.library_intensities (
  content_version text not null references public.library_versions (content_version) on delete cascade,
  position smallint not null check (position >= 1),
  name text not null,
  zone text not null,
  rpe text not null,
  talk_test text not null,
  feel text not null,
  use_for text not null,
  primary key (content_version, name),
  unique (content_version, position)
);

create table public.library_session_types (
  content_version text not null references public.library_versions (content_version) on delete cascade,
  position smallint not null check (position >= 1),
  code text not null,
  name text not null,
  description text not null,
  purpose text not null,
  primary key (content_version, code),
  unique (content_version, position)
);

create table public.library_strength_exercises (
  content_version text not null references public.library_versions (content_version) on delete cascade,
  routine text not null check (routine in ('A', 'B', 'C')),
  position smallint not null check (position >= 1),
  exercise text not null,
  target text not null,
  sets_reps text not null,
  primary key (content_version, routine, position)
);

create table public.library_plans (
  content_version text not null references public.library_versions (content_version) on delete cascade,
  id text not null check (id ~ '^plan-\d{2}$'),
  number smallint not null check (number >= 1),
  chapter smallint not null check (chapter >= 1),
  distance_label text not null,
  distance_km numeric not null check (distance_km > 0),
  level text not null check (level in ('Principiante', 'Intermedio', 'Avanzado')),
  duration_label text not null,
  duration_weeks smallint not null check (duration_weeks between 1 and 60),
  days_per_week smallint not null check (days_per_week between 1 and 7),
  race_week smallint not null check (race_week between 1 and 60),
  title text not null,
  runner_profile text not null,
  entry_requirements jsonb not null,
  min_weekly_km numeric check (min_weekly_km > 0),
  main_goal text not null,
  secondary_goals jsonb not null,
  strength_routine text not null check (strength_routine in ('A', 'B', 'C')),
  weekly_template text not null,
  phases jsonb not null,
  notes jsonb not null,
  validation jsonb not null,
  primary key (content_version, id),
  unique (content_version, number),
  check (race_week <= duration_weeks)
);
-- Filtro del catálogo: distancia → nivel → duración → días.
create index library_plans_filter_idx on public.library_plans (content_version, distance_km, level, duration_weeks, days_per_week);

create table public.library_weeks (
  content_version text not null,
  plan_id text not null,
  week smallint not null check (week between 1 and 60),
  phase text not null,
  week_type text not null,
  week_type_label text not null,
  weekly_goal text not null,
  progression_criterion text not null,
  distance_km_est numeric not null check (distance_km_est >= 0),
  duration_min_est numeric not null check (duration_min_est >= 0),
  running_sessions smallint not null check (running_sessions between 0 and 7),
  strength_sessions smallint not null check (strength_sessions between 0 and 7),
  zone_pct jsonb not null,
  includes_race boolean not null,
  primary key (content_version, plan_id, week),
  foreign key (content_version, plan_id) references public.library_plans (content_version, id) on delete cascade
);

create table public.library_days (
  content_version text not null,
  plan_id text not null,
  week smallint not null,
  day_index smallint not null check (day_index between 0 and 6),
  day_label text not null,
  is_rest boolean not null,
  strength_only boolean not null default false,
  code text,
  session_type text,
  category text check (category in ('rec', 'easy', 'mod', 'thr', 'hard', 'race')),
  short_label text,
  physiological_goal text,
  warmup text,
  main_set text,
  cooldown text,
  duration_min_est numeric check (duration_min_est > 0),
  distance_km_est numeric check (distance_km_est > 0),
  intensity text,
  technical_notes text,
  strength_after boolean,
  is_quality boolean,
  minutes_by_intensity jsonb,
  primary key (content_version, plan_id, week, day_index),
  foreign key (content_version, plan_id, week) references public.library_weeks (content_version, plan_id, week) on delete cascade,
  constraint library_days_shape check (
    case when is_rest then
      code is null and category is null and duration_min_est is null and distance_km_est is null and is_quality is null
    else
      not strength_only and code is not null and session_type is not null and category is not null
      and short_label is not null and physiological_goal is not null and warmup is not null and main_set is not null
      and cooldown is not null and duration_min_est is not null and distance_km_est is not null and intensity is not null
      and technical_notes is not null and strength_after is not null and is_quality is not null and minutes_by_intensity is not null
    end
  )
);

-- El contenido de una versión no se modifica: para cambiarlo se importa una content_version nueva.
-- Lo único editable es qué versión es la vigente (is_current).
create or replace function public.guard_library_immutable()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_table_name = 'library_versions'
     and (to_jsonb(new) - 'is_current') = (to_jsonb(old) - 'is_current') then
    return new;
  end if;
  raise exception 'El contenido de la biblioteca es inmutable: importá una content_version nueva'
    using errcode = '42501';
end;
$$;

create trigger library_versions_immutable before update on public.library_versions
for each row execute function public.guard_library_immutable();
create trigger library_intensities_immutable before update on public.library_intensities
for each row execute function public.guard_library_immutable();
create trigger library_session_types_immutable before update on public.library_session_types
for each row execute function public.guard_library_immutable();
create trigger library_strength_exercises_immutable before update on public.library_strength_exercises
for each row execute function public.guard_library_immutable();
create trigger library_plans_immutable before update on public.library_plans
for each row execute function public.guard_library_immutable();
create trigger library_weeks_immutable before update on public.library_weeks
for each row execute function public.guard_library_immutable();
create trigger library_days_immutable before update on public.library_days
for each row execute function public.guard_library_immutable();

-- ===========================================================================
-- Configuración comercial (no se fija en el código)
-- ===========================================================================
create table public.library_settings (
  id boolean primary key default true check (id),
  free_preview_weeks smallint not null default 1 check (free_preview_weeks between 0 and 60),
  updated_at timestamptz not null default now()
);
comment on table public.library_settings is 'Semanas de cada plan visibles sin Premium. La ficha del plan siempre es pública.';
insert into public.library_settings (id, free_preview_weeks) values (true, 1);
create trigger library_settings_set_updated_at before update on public.library_settings
for each row execute function public.set_updated_at();

insert into public.app_features (key, label, requires_premium)
values ('plan_library', 'Biblioteca de planes (semanas completas)', true)
on conflict (key) do nothing;

-- ¿La semana p_week de los planes se puede ver? Semanas de muestra para todos; el resto según la función Premium.
create or replace function public.library_week_is_open(p_week smallint)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select p_week <= coalesce((select s.free_preview_weeks from public.library_settings s where s.id), 0)
      or public.can_use_feature('plan_library');
$$;

-- ===========================================================================
-- Estado del usuario
-- ===========================================================================

-- day_map[i + 1] = día de la semana (0 = lunes … 6 = domingo) en el que se hace el día i del plan.
create or replace function public.library_day_map_is_permutation(p_map smallint[])
returns boolean
language sql
immutable
set search_path = ''
as $$
  select cardinality(p_map) = 7
     and coalesce((select array_agg(x order by x) from unnest(p_map) as x), '{}') = array[0,1,2,3,4,5,6]::smallint[];
$$;

-- Problemas de un mapeo de días para un plan: sesiones exigentes en días consecutivos (también entre
-- el domingo y el lunes siguiente) o una competencia movida de su día. Vacío = válido.
create or replace function public.library_day_map_violations(p_version text, p_plan text, p_map smallint[])
returns text[]
language sql
stable
security definer
set search_path = ''
as $$
  with mapped as (
    select d.week, p_map[d.day_index + 1] as weekday, d.day_index, d.category,
           (not d.is_rest and (d.is_quality or d.category in ('thr', 'hard', 'race'))) as demanding
    from public.library_days d
    where d.content_version = p_version and d.plan_id = p_plan
  ), ordered as (
    select m.*, (m.week - 1) * 7 + m.weekday as pos,
           lag(m.demanding) over (order by (m.week - 1) * 7 + m.weekday) as prev_demanding
    from mapped m
  )
  select coalesce(array_agg(distinct v), '{}')
  from (
    select 'consecutive_demanding' as v from ordered o where o.demanding and o.prev_demanding
    union all
    select 'race_moved' from ordered o where o.category = 'race' and o.weekday <> o.day_index
  ) problems;
$$;

create table public.plan_enrollments (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  content_version text not null,
  plan_id text not null,
  start_date date not null check (extract(isodow from start_date) = 1),
  race_date date not null check (extract(isodow from race_date) = 7),
  day_map smallint[] not null default array[0,1,2,3,4,5,6]::smallint[]
    check (public.library_day_map_is_permutation(day_map)),
  status text not null default 'active' check (status in ('active', 'paused', 'completed', 'cancelled')),
  paused_at timestamptz,
  ended_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  foreign key (content_version, plan_id) references public.library_plans (content_version, id) on delete restrict,
  check (race_date > start_date)
);
comment on table public.plan_enrollments is 'Inscripción a un plan de la biblioteca. Conserva la content_version con la que se inscribió.';
-- "Semana actual" y "sesión de hoy": una inscripción vigente por persona.
create unique index plan_enrollments_one_open on public.plan_enrollments (user_id) where status in ('active', 'paused');
create index plan_enrollments_user_idx on public.plan_enrollments (user_id, created_at desc);
create trigger plan_enrollments_set_updated_at before update on public.plan_enrollments
for each row execute function public.set_updated_at();

-- Integridad de la inscripción: plan/versión/titular inmutables, fecha de competencia coherente con la
-- semana RACE y mapeo de días que respete la regla de días exigentes.
create or replace function public.guard_plan_enrollment()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_race_week smallint;
  v_problems text[];
begin
  if tg_op = 'UPDATE' and (new.user_id <> old.user_id or new.content_version <> old.content_version
     or new.plan_id <> old.plan_id or new.start_date <> old.start_date or new.race_date <> old.race_date) then
    raise exception 'No se puede cambiar el plan, la versión ni las fechas de una inscripción' using errcode = '42501';
  end if;
  if tg_op = 'INSERT' then
    select p.race_week into v_race_week from public.library_plans p
     where p.content_version = new.content_version and p.id = new.plan_id;
    if new.race_date <> new.start_date + ((v_race_week - 1) * 7 + 6) then
      raise exception 'La fecha de competencia no coincide con la semana de carrera del plan' using errcode = '23514';
    end if;
    if new.status <> 'active' then
      raise exception 'Una inscripción nueva empieza activa' using errcode = '23514';
    end if;
  end if;
  if tg_op = 'INSERT' or new.day_map is distinct from old.day_map then
    v_problems := public.library_day_map_violations(new.content_version, new.plan_id, new.day_map);
    if cardinality(v_problems) > 0 then
      raise exception 'Mapeo de días inválido: %', array_to_string(v_problems, ', ') using errcode = '23514';
    end if;
  end if;
  return new;
end;
$$;

create trigger plan_enrollments_guard before insert or update on public.plan_enrollments
for each row execute function public.guard_plan_enrollment();

create table public.weekly_checkins (
  id uuid primary key default gen_random_uuid(),
  enrollment_id uuid not null references public.plan_enrollments (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  week_start date not null check (extract(isodow from week_start) = 1),
  plan_week smallint not null check (plan_week between 1 and 60),
  criterion_met boolean,
  recommendation text not null check (recommendation in ('advance', 'repeat', 'reduce', 'regress', 'pause')),
  rule_ids text[] not null default '{}',
  decision text not null check (decision in ('advance', 'repeat', 'reduce', 'regress', 'pause', 'resume')),
  next_week_start date check (extract(isodow from next_week_start) = 1),
  next_plan_week smallint check (next_plan_week between 1 and 60),
  created_at timestamptz not null default now(),
  unique (enrollment_id, week_start),
  check ((decision = 'pause') = (next_plan_week is null)),
  check ((decision = 'pause') or next_week_start is not null),
  check (next_week_start is null or next_week_start > week_start or decision = 'resume')
);
comment on table public.weekly_checkins is 'Respuesta al criterio de progresión, lo que recomendó el motor de reglas y lo que decidió la persona.';
create index weekly_checkins_enrollment_idx on public.weekly_checkins (enrollment_id, week_start);

-- Registro post-sesión: columnas opcionales en workout_logs (los registros existentes no cambian).
alter table public.workout_logs
  add column enrollment_id uuid references public.plan_enrollments (id) on delete set null,
  add column plan_week smallint check (plan_week between 1 and 60),
  add column plan_day_index smallint check (plan_day_index between 0 and 6),
  add column pain_score smallint check (pain_score between 0 and 10),
  add column red_flags text[] not null default '{}'
    check (red_flags <@ array['limp', 'bone_pain', 'swelling', 'night_pain']::text[]),
  add column sleep_quality text check (sleep_quality in ('good', 'fair', 'poor')),
  add constraint workout_logs_plan_ref check ((plan_week is null) = (plan_day_index is null));
comment on column public.workout_logs.pain_score is 'Dato de salud (sensible): dolor 0–10. Nunca se escribe en logs.';
comment on column public.workout_logs.red_flags is 'Dato de salud (sensible): señales de alarma (cojera, dolor óseo, hinchazón, dolor nocturno).';
comment on column public.workout_logs.sleep_quality is 'Dato de salud (sensible): calidad del sueño de la noche anterior.';
-- "Semana actual del usuario": registros de una inscripción por fecha.
create index workout_logs_enrollment_idx on public.workout_logs (enrollment_id, workout_date) where enrollment_id is not null;
create unique index workout_logs_one_per_plan_day on public.workout_logs (enrollment_id, workout_date) where enrollment_id is not null;

-- ===========================================================================
-- RLS
-- ===========================================================================
alter table public.library_versions enable row level security;
alter table public.library_intensities enable row level security;
alter table public.library_session_types enable row level security;
alter table public.library_strength_exercises enable row level security;
alter table public.library_plans enable row level security;
alter table public.library_weeks enable row level security;
alter table public.library_days enable row level security;
alter table public.library_settings enable row level security;
alter table public.plan_enrollments enable row level security;
alter table public.weekly_checkins enable row level security;

-- Catálogo: público y de solo lectura (lo escribe únicamente el importador con la conexión de servicio).
create policy library_versions_read on public.library_versions for select to anon, authenticated using (true);
create policy library_intensities_read on public.library_intensities for select to anon, authenticated using (true);
create policy library_session_types_read on public.library_session_types for select to anon, authenticated using (true);
create policy library_strength_read on public.library_strength_exercises for select to anon, authenticated using (true);
create policy library_plans_read on public.library_plans for select to anon, authenticated using (true);
create policy library_weeks_read on public.library_weeks for select to anon, authenticated using (true);
-- El detalle día por día: semanas de muestra para todos; el resto según la función Premium.
create policy library_days_read on public.library_days for select to anon, authenticated
  using (public.library_week_is_open(week));

create policy library_settings_read on public.library_settings for select to anon, authenticated using (true);
create policy library_settings_admin_write on public.library_settings for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

create policy enrollments_select on public.plan_enrollments for select to authenticated
  using (user_id = (select auth.uid()) or public.is_staff());
create policy enrollments_insert_own on public.plan_enrollments for insert to authenticated
  with check (user_id = (select auth.uid()));
create policy enrollments_update_own on public.plan_enrollments for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy enrollments_delete_own on public.plan_enrollments for delete to authenticated
  using (user_id = (select auth.uid()));

create policy checkins_select on public.weekly_checkins for select to authenticated
  using (user_id = (select auth.uid()) or public.is_staff());
create policy checkins_insert_own on public.weekly_checkins for insert to authenticated
  with check (user_id = (select auth.uid()) and exists (
    select 1 from public.plan_enrollments e
    where e.id = weekly_checkins.enrollment_id and e.user_id = (select auth.uid())));
create policy checkins_delete_own on public.weekly_checkins for delete to authenticated
  using (user_id = (select auth.uid()));

-- Registros: además de ser el titular, la inscripción referenciada tiene que ser propia.
drop policy workouts_insert_own on public.workout_logs;
create policy workouts_insert_own on public.workout_logs for insert to authenticated
  with check (user_id = (select auth.uid()) and (enrollment_id is null or exists (
    select 1 from public.plan_enrollments e where e.id = workout_logs.enrollment_id and e.user_id = (select auth.uid()))));
drop policy workouts_update_own on public.workout_logs;
create policy workouts_update_own on public.workout_logs for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and (enrollment_id is null or exists (
    select 1 from public.plan_enrollments e where e.id = workout_logs.enrollment_id and e.user_id = (select auth.uid()))));


-- ===== supabase/migrations/20261013000100_enrollment_mark.sql =====
-- RUNNER 360 — Marca reciente en la inscripción (opcional), para estimar ritmos de referencia con Riegel.
-- Solo agrega columnas opcionales. Reversión: supabase/rollback/20261013000100_enrollment_mark.down.sql
alter table public.plan_enrollments
  add column mark_distance_m integer check (mark_distance_m between 400 and 100000),
  add column mark_time_s integer check (mark_time_s between 60 and 86400),
  add column mark_date date,
  add constraint plan_enrollments_mark_complete check (
    (mark_distance_m is null and mark_time_s is null and mark_date is null)
    or (mark_distance_m is not null and mark_time_s is not null and mark_date is not null)
  );
comment on column public.plan_enrollments.mark_date is 'Fecha de la marca: solo se usa si tiene 8 semanas o menos.';


-- ===== supabase/migrations/20261013000200_checkin_events.sql =====
-- RUNNER 360 — Check-ins: una sola REVISIÓN semanal por semana, pero pausas y reanudaciones libres
-- (p. ej. pausar por dolor y retomar en la misma semana).
-- Reversión: supabase/rollback/20261013000200_checkin_events.down.sql
alter table public.weekly_checkins drop constraint weekly_checkins_enrollment_id_week_start_key;
create unique index weekly_checkins_one_review_per_week on public.weekly_checkins (enrollment_id, week_start)
  where decision not in ('pause', 'resume');


-- ===== supabase/migrations/20261014000100_monthly_release.sql =====
-- Suscripción mensual con débito automático: cada débito aprobado libera un mes (4 semanas) del plan
-- en el que la persona está inscripta. Los planes de 3, 6 o 12 meses se van liberando mes a mes.
-- Sin suscripción se mantiene la muestra gratuita (library_settings.free_preview_weeks).
-- Solo agrega objetos y reemplaza la condición de lectura de library_days: no borra datos.

-- ===========================================================================
-- Débitos de la suscripción (los escribe solo el webhook con la conexión de servicio)
-- ===========================================================================
create table public.subscription_payments (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  subscription_id uuid references public.subscriptions (id) on delete set null,
  provider public.payment_provider not null,
  provider_payment_id text not null,
  status text not null check (status in ('approved', 'pending', 'rejected', 'refunded')),
  amount_minor bigint check (amount_minor is null or amount_minor >= 0),
  currency text check (currency is null or currency ~ '^[A-Z]{3}$'),
  paid_at timestamptz not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint subscription_payments_provider_ref unique (provider, provider_payment_id)
);
comment on table public.subscription_payments is 'Cada débito automático de la suscripción. Un débito aprobado libera un mes (4 semanas) del plan en curso.';
create index subscription_payments_user_idx on public.subscription_payments (user_id, paid_at desc);
create index subscription_payments_subscription_idx on public.subscription_payments (subscription_id);
create trigger subscription_payments_set_updated_at before update on public.subscription_payments
for each row execute function public.set_updated_at();

alter table public.subscription_payments enable row level security;
create policy subscription_payments_select on public.subscription_payments for select to authenticated
  using (user_id = (select auth.uid()) or public.is_staff());

-- ===========================================================================
-- Semanas liberadas de una inscripción
-- ===========================================================================
-- max(muestra gratuita, 4 × meses pagos). Meses pagos = el mayor entre:
--  · débitos aprobados desde el mes anterior a la inscripción (el débito vigente al inscribirse cuenta), y
--  · con la suscripción al día, el mes del plan en curso (cubre el primer débito aún no informado y
--    las suscripciones anuales o asignadas a mano, que también se liberan mes a mes).
-- Lo ya pagado queda liberado aunque después se dé de baja la suscripción.
create or replace function public.enrollment_open_weeks(p_enrollment uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select greatest(
    coalesce((select s.free_preview_weeks from public.library_settings s where s.id), 0),
    4 * greatest(
      (select count(*) from public.subscription_payments sp
        where sp.user_id = e.user_id and sp.status = 'approved' and sp.paid_at >= e.created_at - interval '31 days'),
      case when public.has_premium(e.user_id) then greatest(0, current_date - e.start_date) / 28 + 1 else 0 end
    )
  )::integer
  from public.plan_enrollments e
  where e.id = p_enrollment
    and (e.user_id = (select auth.uid()) or public.is_staff());
$$;

-- ¿Se puede ver el detalle de la semana p_week del plan? La muestra gratuita para todos; el resto,
-- según los meses liberados de una inscripción propia a ese plan (o si la función se hizo gratuita).
create or replace function public.library_day_is_open(p_version text, p_plan text, p_week smallint)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select p_week <= coalesce((select s.free_preview_weeks from public.library_settings s where s.id), 0)
      or public.is_staff()
      or coalesce((select not f.requires_premium from public.app_features f where f.key = 'plan_library'), false)
      or exists (
        select 1 from public.plan_enrollments e
        where e.user_id = (select auth.uid()) and e.content_version = p_version and e.plan_id = p_plan
          and public.enrollment_open_weeks(e.id) >= p_week
      );
$$;

revoke execute on function public.enrollment_open_weeks(uuid) from public, anon;
grant execute on function public.enrollment_open_weeks(uuid) to authenticated, service_role;
grant execute on function public.library_day_is_open(text, text, smallint) to anon, authenticated, service_role;

alter policy library_days_read on public.library_days
  using (public.library_day_is_open(content_version, plan_id, week));

update public.app_features set label = 'Planes de entrenamiento (liberación mensual con la suscripción)' where key = 'plan_library';


-- ===== supabase/migrations/20261015000100_session_ratings.sql =====
-- Valoración de cada entrenamiento del plan ("¿Cómo te fue?"): 1 = muy mal … 5 = excelente, con una
-- nota opcional. Una por día de entrenamiento de la inscripción; queda registrada como historial.
-- Solo agrega una tabla: no modifica ni borra datos existentes.
create table public.session_ratings (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  enrollment_id uuid not null references public.plan_enrollments (id) on delete cascade,
  workout_date date not null,
  plan_week smallint not null check (plan_week between 1 and 60),
  plan_day_index smallint not null check (plan_day_index between 0 and 6),
  rating smallint not null check (rating between 1 and 5),
  note text check (note is null or char_length(note) <= 500),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint session_ratings_one_per_day unique (enrollment_id, workout_date)
);
alter table public.session_ratings enable row level security;
comment on table public.session_ratings is 'Valoración del corredor de cada entrenamiento del plan (1–5) con nota opcional.';
create index session_ratings_user_idx on public.session_ratings (user_id, workout_date desc);
create trigger session_ratings_set_updated_at before update on public.session_ratings
for each row execute function public.set_updated_at();

create policy session_ratings_select on public.session_ratings for select to authenticated
  using (user_id = (select auth.uid()) or public.is_staff());
create policy session_ratings_insert_own on public.session_ratings for insert to authenticated
  with check (user_id = (select auth.uid()) and exists (
    select 1 from public.plan_enrollments e
    where e.id = session_ratings.enrollment_id and e.user_id = (select auth.uid())));
create policy session_ratings_update_own on public.session_ratings for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and exists (
    select 1 from public.plan_enrollments e
    where e.id = session_ratings.enrollment_id and e.user_id = (select auth.uid())));
create policy session_ratings_delete_own on public.session_ratings for delete to authenticated
  using (user_id = (select auth.uid()));


-- ===== supabase/migrations/20261017000100_precio_usd_y_cotizacion.sql =====
-- Precio de lista en USD (USD 20/mes, USD 180/año) y cotización del dólar para el equivalente en pesos.
-- Mercado Pago Argentina cobra en ARS: el importe en pesos se calcula con la cotización vigente.
-- Reversión: supabase/rollback/20261017000100_precio_usd_y_cotizacion.down.sql

-- Cotizaciones obtenidas por el job diario (solo inserta el servidor; lectura pública).
create table public.fx_rates (
  id bigint generated always as identity primary key,
  source text not null check (source ~ '^[a-z0-9_-]{2,30}$'),
  rate_type text not null check (rate_type ~ '^[a-z0-9_-]{2,40}$'),
  base char(3) not null default 'USD' check (base ~ '^[A-Z]{3}$'),
  quote char(3) not null default 'ARS' check (quote ~ '^[A-Z]{3}$'),
  rate numeric(14, 4) not null check (rate > 0),
  quoted_at timestamptz not null,
  fetched_at timestamptz not null default now()
);
comment on table public.fx_rates is 'Cotizaciones USD→ARS (fuente y tipo configurables). Solo referencia y cálculo del importe en pesos.';
create index fx_rates_latest_idx on public.fx_rates (source, rate_type, fetched_at desc);

alter table public.fx_rates enable row level security;
create policy fx_rates_read on public.fx_rates for select to anon, authenticated using (true);
-- Sin políticas de escritura: solo el servidor (service_role) inserta.

-- Precios de lista nuevos. Las bases nuevas los reciben del seed 10_products.sql; acá se ajusta
-- una base existente, conservando el precio anterior como historial (inactivo).
do $$
begin
  if exists (select 1 from public.subscription_products where id = '00000000-0000-4000-8000-000000000002') then
    update public.product_prices set active = false
     where product_id = '00000000-0000-4000-8000-000000000002' and provider is null and active
       and not (currency = 'USD' and amount_minor = 2000);
    insert into public.product_prices (id, product_id, currency, amount_minor, provider, active)
    select '00000000-0000-4000-8000-000000000111', '00000000-0000-4000-8000-000000000002', 'USD', 2000, null, true
    where not exists (select 1 from public.product_prices
                      where product_id = '00000000-0000-4000-8000-000000000002' and provider is null and active);
  end if;
  if exists (select 1 from public.subscription_products where id = '00000000-0000-4000-8000-000000000003') then
    update public.product_prices set active = false
     where product_id = '00000000-0000-4000-8000-000000000003' and provider is null and active
       and not (currency = 'USD' and amount_minor = 18000);
    insert into public.product_prices (id, product_id, currency, amount_minor, provider, active)
    select '00000000-0000-4000-8000-000000000112', '00000000-0000-4000-8000-000000000003', 'USD', 18000, null, true
    where not exists (select 1 from public.product_prices
                      where product_id = '00000000-0000-4000-8000-000000000003' and provider is null and active);
  end if;
end $$;


-- ===== supabase/migrations/20261018000100_pace_tests.sql =====
-- Último test del corredor cargado en la calculadora de ritmos (distancia libre y tiempo).
-- Se usa para precargar la calculadora y como ritmo de referencia para pasar los planes a km.
-- Reversión: supabase/rollback/20261018000100_pace_tests.down.sql
create table public.user_pace_tests (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  distance_m integer not null check (distance_m between 100 and 100000),
  time_s integer not null check (time_s between 10 and 86400),
  updated_at timestamptz not null default now(),
  -- Ritmo posible para una persona: entre 1:30/km y 30:00/km.
  constraint user_pace_tests_plausible check (time_s::numeric * 1000 / distance_m between 90 and 1800)
);
comment on table public.user_pace_tests is 'Último test de la calculadora de ritmos (uno por usuario).';
alter table public.user_pace_tests enable row level security;

create trigger user_pace_tests_set_updated_at before update on public.user_pace_tests
for each row execute function public.set_updated_at();

create policy user_pace_tests_select_own on public.user_pace_tests for select to authenticated
  using (user_id = (select auth.uid()));
create policy user_pace_tests_insert_own on public.user_pace_tests for insert to authenticated
  with check (user_id = (select auth.uid()));
create policy user_pace_tests_update_own on public.user_pace_tests for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy user_pace_tests_delete_own on public.user_pace_tests for delete to authenticated
  using (user_id = (select auth.uid()));


-- ===== supabase/migrations/20261018000200_admin_owner_and_dashboard.sql =====
-- Rol de administrador del dueño, acceso Premium sin suscripción, "ver como usuario" y panel.
-- Reversión: supabase/rollback/20261018000200_admin_owner_and_dashboard.down.sql
--
-- 1) Correos con derecho a administrador. Solo se leen desde la base (RLS sin políticas: nadie
--    los ve por la API). El rol se otorga al CONFIRMAR el correo, nunca con el alta sola.
create table public.admin_emails (
  email text primary key check (email = lower(email) and email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  created_at timestamptz not null default now()
);
comment on table public.admin_emails is 'Correos que reciben el rol admin al confirmarse. Sin acceso desde la API.';
alter table public.admin_emails enable row level security;

insert into public.admin_emails (email) values ('alejorodriguezaguirrepf@gmail.com') on conflict do nothing;

create or replace function public.grant_owner_admin()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.email_confirmed_at is not null
     and exists (select 1 from public.admin_emails a where a.email = lower(new.email)) then
    update public.profiles set role = 'admin' where id = new.id and role <> 'admin';
  end if;
  return new;
end;
$$;
revoke execute on function public.grant_owner_admin() from public, anon, authenticated;

-- Corre después de on_auth_user_created (orden alfabético), así el perfil ya existe.
create trigger on_auth_user_owner_admin
after insert or update of email_confirmed_at on auth.users
for each row execute function public.grant_owner_admin();

-- Cuentas que ya existen y están confirmadas.
update public.profiles p set role = 'admin'
from auth.users u
where u.id = p.id and u.email_confirmed_at is not null and p.role <> 'admin'
  and exists (select 1 from public.admin_emails a where a.email = lower(u.email));

-- 2) "Ver como usuario": el servidor manda el encabezado x-r360-view-as (free | premium) cuando el
--    admin activa la vista. Solo puede QUITAR permisos (nunca darlos), así que no hace falta
--    confiar en quién lo manda.
create or replace function public.view_as_mode()
returns text
language sql
stable
set search_path = ''
as $$
  select nullif(coalesce(nullif(current_setting('request.headers', true), ''), '{}')::json ->> 'x-r360-view-as', '');
$$;

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.view_as_mode() is null
     and exists (select 1 from public.profiles p where p.id = (select auth.uid()) and p.role = 'admin');
$$;

create or replace function public.is_staff()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.profiles p
    where p.id = (select auth.uid())
      and (p.role = 'coach' or (p.role = 'admin' and public.view_as_mode() is null))
  );
$$;

-- 3) El admin tiene Premium sin suscripción ni cobro (salvo que esté viendo la app "sin suscripción").
create or replace function public.has_premium(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.subscriptions s
    join public.subscription_products p on p.id = s.product_id
    where s.user_id = p_user
      and p.tier = 'premium'
      and (
        (s.status in ('active', 'trialing', 'past_due') and (s.current_period_end is null or s.current_period_end > now()))
        or (s.status = 'cancelled' and s.current_period_end > now())
      )
  )
  or exists (
    select 1 from public.profiles pr
    where pr.id = p_user and pr.role = 'admin'
      and coalesce(case when p_user = (select auth.uid()) then public.view_as_mode() end, 'premium') = 'premium'
  );
$$;

-- 4) Panel: métricas agregadas (solo admin). Cortes por día y mes en hora argentina.
create or replace function public.admin_dashboard()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  tz constant text := 'America/Argentina/Buenos_Aires';
  this_month date := date_trunc('month', now() at time zone tz)::date;
begin
  if not public.is_admin() then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'users_total', (select count(*) from public.profiles),
    'users_this_week', (select count(*) from public.profiles where (created_at at time zone tz)::date >= date_trunc('week', now() at time zone tz)::date),
    'users_this_month', (select count(*) from public.profiles where (created_at at time zone tz)::date >= this_month),
    'users_by_week', (
      select coalesce(jsonb_agg(jsonb_build_object('week', w::date, 'count',
        (select count(*) from public.profiles p where date_trunc('week', p.created_at at time zone tz) = w)) order by w), '[]')
      from generate_series(date_trunc('week', now() at time zone tz) - interval '7 weeks', date_trunc('week', now() at time zone tz), interval '1 week') w),
    'users_by_month', (
      select coalesce(jsonb_agg(jsonb_build_object('month', m::date, 'count',
        (select count(*) from public.profiles p where date_trunc('month', p.created_at at time zone tz) = m)) order by m), '[]')
      from generate_series(this_month - interval '5 months', this_month, interval '1 month') m),
    'subs', (
      select jsonb_build_object(
        'active', count(*) filter (where s.status in ('active', 'trialing', 'past_due') and (s.current_period_end is null or s.current_period_end > now())),
        'cancelled', count(*) filter (where s.status = 'cancelled'),
        'expired', count(*) filter (where s.status = 'expired' or (s.status in ('active', 'trialing', 'past_due') and s.current_period_end <= now())),
        'pending', count(*) filter (where s.status = 'pending'))
      from public.subscriptions s where s.provider <> 'manual'),
    'subs_by_plan', (
      select coalesce(jsonb_agg(jsonb_build_object('plan', x.name, 'active', x.n) order by x.name), '[]')
      from (select p.name, count(s.id) filter (
              where s.status in ('active', 'trialing', 'past_due') and (s.current_period_end is null or s.current_period_end > now())) as n
            from public.subscription_products p
            left join public.subscriptions s on s.product_id = p.id and s.provider <> 'manual'
            where p.tier = 'premium' group by p.name) x),
    'revenue_by_month', (
      select coalesce(jsonb_agg(jsonb_build_object('month', r.month, 'currency', r.currency, 'amount_minor', r.amount) order by r.month, r.currency), '[]')
      from (select date_trunc('month', sp.paid_at at time zone tz)::date as month, coalesce(sp.currency, '—') as currency, sum(coalesce(sp.amount_minor, 0)) as amount
            from public.subscription_payments sp where sp.status = 'approved' group by 1, 2) r),
    'payments_count', (select count(*) from public.subscription_payments),
    'payment_events_count', (select count(*) from public.payment_events),
    'payment_events_failed', (select count(*) from public.payment_events where processing_error is not null),
    'distances', (
      select coalesce(jsonb_agg(jsonb_build_object('distance', d.target_distance, 'count', d.n) order by d.n desc), '[]')
      from (select target_distance, count(*) as n from public.training_profiles group by target_distance) d),
    'calculator', jsonb_build_object(
      'users', (select count(*) from public.user_pace_tests),
      'last_30d', (select count(*) from public.user_pace_tests where updated_at > now() - interval '30 days'))
  );
end;
$$;
revoke execute on function public.admin_dashboard() from public, anon;
grant execute on function public.admin_dashboard() to authenticated;

-- 5) Listado de usuarios con correo (el correo vive en auth.users; solo lo ve el admin).
create or replace function public.admin_users(p_query text default '', p_limit integer default 25, p_offset integer default 0)
returns table (
  id uuid, email text, display_name text, role public.app_role, created_at timestamptz,
  target_distance public.distance_code, plan text, subscription_status text, total_count bigint
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  q text := '%' || replace(replace(lower(coalesce(trim(p_query), '')), '%', ''), '_', '') || '%';
begin
  if not public.is_admin() then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  return query
  select p.id, u.email::text, p.display_name, p.role, p.created_at, tp.target_distance,
         coalesce(s.plan, 'Gratis') as plan, s.status as subscription_status,
         count(*) over () as total_count
  from public.profiles p
  join auth.users u on u.id = p.id
  left join public.training_profiles tp on tp.user_id = p.id
  left join lateral (
    select pr.name as plan,
           case
             when x.status in ('active', 'trialing', 'past_due') and (x.current_period_end is null or x.current_period_end > now()) then 'activa'
             when x.status = 'cancelled' and x.current_period_end > now() then 'cancelada (con acceso)'
             when x.status = 'cancelled' then 'cancelada'
             when x.status = 'pending' then 'pendiente'
             else 'vencida'
           end as status
    from public.subscriptions x join public.subscription_products pr on pr.id = x.product_id
    where x.user_id = p.id order by x.created_at desc limit 1
  ) s on true
  where lower(u.email) like q or lower(coalesce(p.display_name, '')) like q
  order by p.created_at desc
  limit least(greatest(p_limit, 1), 100) offset greatest(p_offset, 0);
end;
$$;
revoke execute on function public.admin_users(text, integer, integer) from public, anon;
grant execute on function public.admin_users(text, integer, integer) to authenticated;


-- ===== supabase/migrations/20261021000100_annual_plan.sql =====
-- Plan anual: pago único por 12 meses (sin renovación automática), cobrado en pesos.
-- Durante su vigencia, cualquier plan de la biblioteca se ve COMPLETO desde el inicio y se puede
-- renovar o cambiar sin volver a pagar. Al vencer, no se generan planes completos nuevos (vuelve la
-- muestra gratuita), pero se conserva el historial y el plan que se empezó con el anual.
-- Solo agrega y reemplaza funciones y actualiza textos del producto anual: no borra datos.
-- Reversión: supabase/rollback/20261021000100_annual_plan.down.sql

-- 1) Textos del producto anual (precio de lista sin cambios: USD 180).
update public.subscription_products
set description = 'Un único pago por 12 meses, sin renovación automática.',
    features = array[
      'Todo lo incluido en Premium mensual',
      'Cualquier plan completo desde el primer día',
      'Renovás o cambiás de plan sin volver a pagar',
      'Te avisamos 15 días antes de que venza'
    ]
where code = 'premium_yearly';

-- 2) Hasta cuándo tiene acceso anual una persona (null si no tiene). Encadena compras: una renovación
--    anticipada empieza cuando termina la anterior.
create or replace function public.annual_access_until(p_user uuid)
returns timestamptz
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when exists (
      select 1 from public.subscriptions s join public.subscription_products p on p.id = s.product_id
      where s.user_id = p_user and p.tier = 'premium' and p.billing_interval = 'year'
        and s.status in ('active', 'trialing', 'past_due', 'cancelled')
        and coalesce(s.current_period_start, s.started_at, s.created_at) <= now() and s.current_period_end > now()
    )
    then (
      select max(s.current_period_end) from public.subscriptions s join public.subscription_products p on p.id = s.product_id
      where s.user_id = p_user and p.tier = 'premium' and p.billing_interval = 'year'
        and s.status in ('active', 'trialing', 'past_due', 'cancelled') and s.current_period_end > now()
    )
  end
  where p_user = (select auth.uid()) or public.is_staff() or (select auth.uid()) is null;
$$;
revoke execute on function public.annual_access_until(uuid) from public, anon;
grant execute on function public.annual_access_until(uuid) to authenticated, service_role;

-- 3) ¿La inscripción se hizo con el plan anual vigente? (período del anual que contiene su alta).
create or replace function public.enrollment_in_annual(p_user uuid, p_created timestamptz)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.subscriptions s join public.subscription_products p on p.id = s.product_id
    where s.user_id = p_user and p.tier = 'premium' and p.billing_interval = 'year'
      and s.status in ('active', 'trialing', 'past_due', 'cancelled', 'expired')
      and s.current_period_end is not null
      and coalesce(s.current_period_start, s.started_at, s.created_at) <= p_created
      and p_created < s.current_period_end
  );
$$;
revoke execute on function public.enrollment_in_annual(uuid, timestamptz) from public, anon, authenticated;

-- 4) Semanas liberadas: con el anual, el plan completo. Si no, la regla mensual de siempre.
create or replace function public.enrollment_open_weeks(p_enrollment uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when public.enrollment_in_annual(e.user_id, e.created_at) then
      coalesce((select lp.duration_weeks from public.library_plans lp where lp.content_version = e.content_version and lp.id = e.plan_id), 0)
    else greatest(
      coalesce((select s.free_preview_weeks from public.library_settings s where s.id), 0),
      4 * greatest(
        (select count(*) from public.subscription_payments sp
          where sp.user_id = e.user_id and sp.status = 'approved' and sp.paid_at >= e.created_at - interval '31 days'),
        case when public.has_premium(e.user_id) then greatest(0, current_date - e.start_date) / 28 + 1 else 0 end
      )
    )
  end::integer
  from public.plan_enrollments e
  where e.id = p_enrollment
    and (e.user_id = (select auth.uid()) or public.is_staff());
$$;

-- 5) Panel: suscriptores e ingresos separados entre mensual y anual.
create or replace function public.admin_dashboard()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  tz constant text := 'America/Argentina/Buenos_Aires';
  this_month date := date_trunc('month', now() at time zone tz)::date;
begin
  if not public.is_admin() then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'users_total', (select count(*) from public.profiles),
    'users_this_week', (select count(*) from public.profiles where (created_at at time zone tz)::date >= date_trunc('week', now() at time zone tz)::date),
    'users_this_month', (select count(*) from public.profiles where (created_at at time zone tz)::date >= this_month),
    'users_by_week', (
      select coalesce(jsonb_agg(jsonb_build_object('week', w::date, 'count',
        (select count(*) from public.profiles p where date_trunc('week', p.created_at at time zone tz) = w)) order by w), '[]')
      from generate_series(date_trunc('week', now() at time zone tz) - interval '7 weeks', date_trunc('week', now() at time zone tz), interval '1 week') w),
    'users_by_month', (
      select coalesce(jsonb_agg(jsonb_build_object('month', m::date, 'count',
        (select count(*) from public.profiles p where date_trunc('month', p.created_at at time zone tz) = m)) order by m), '[]')
      from generate_series(this_month - interval '5 months', this_month, interval '1 month') m),
    'subs', (
      select jsonb_build_object(
        'active', count(*) filter (where s.status in ('active', 'trialing', 'past_due') and (s.current_period_end is null or s.current_period_end > now())),
        'cancelled', count(*) filter (where s.status = 'cancelled'),
        'expired', count(*) filter (where s.status = 'expired' or (s.status in ('active', 'trialing', 'past_due') and s.current_period_end <= now())),
        'pending', count(*) filter (where s.status = 'pending'))
      from public.subscriptions s where s.provider <> 'manual'),
    'subs_by_interval', (
      select coalesce(jsonb_object_agg(x.billing_interval::text, jsonb_build_object('active', x.active, 'expiring_15d', x.expiring, 'ended', x.ended)), '{}')
      from (
        select p.billing_interval,
               count(distinct s.user_id) filter (where s.status in ('active', 'trialing', 'past_due', 'cancelled') and s.current_period_end > now()
                 and (p.billing_interval = 'year' or s.status <> 'cancelled')) as active,
               count(distinct s.user_id) filter (where p.billing_interval = 'year' and s.status in ('active', 'cancelled')
                 and s.current_period_end > now() and s.current_period_end <= now() + interval '15 days') as expiring,
               count(distinct s.user_id) filter (where s.current_period_end <= now() or s.status = 'expired') as ended
        from public.subscriptions s join public.subscription_products p on p.id = s.product_id
        where s.provider <> 'manual' and p.tier = 'premium' and p.billing_interval is not null
        group by p.billing_interval) x),
    'subs_by_plan', (
      select coalesce(jsonb_agg(jsonb_build_object('plan', x.name, 'active', x.n) order by x.name), '[]')
      from (select p.name, count(s.id) filter (
              where s.status in ('active', 'trialing', 'past_due') and (s.current_period_end is null or s.current_period_end > now())) as n
            from public.subscription_products p
            left join public.subscriptions s on s.product_id = p.id and s.provider <> 'manual'
            where p.tier = 'premium' group by p.name) x),
    'revenue_by_month', (
      select coalesce(jsonb_agg(jsonb_build_object('month', r.month, 'currency', r.currency, 'amount_minor', r.amount) order by r.month, r.currency), '[]')
      from (select date_trunc('month', sp.paid_at at time zone tz)::date as month, coalesce(sp.currency, '—') as currency, sum(coalesce(sp.amount_minor, 0)) as amount
            from public.subscription_payments sp where sp.status = 'approved' group by 1, 2) r),
    'revenue_by_interval', (
      select coalesce(jsonb_agg(jsonb_build_object('interval', r.billing_interval, 'currency', r.currency, 'amount_minor', r.amount, 'payments', r.n) order by r.billing_interval, r.currency), '[]')
      from (select coalesce(p.billing_interval::text, 'month') as billing_interval, coalesce(sp.currency, '—') as currency,
                   sum(coalesce(sp.amount_minor, 0)) as amount, count(*) as n
            from public.subscription_payments sp
            left join public.subscriptions s on s.id = sp.subscription_id
            left join public.subscription_products p on p.id = s.product_id
            where sp.status = 'approved' group by 1, 2) r),
    'payments_count', (select count(*) from public.subscription_payments),
    'payment_events_count', (select count(*) from public.payment_events),
    'payment_events_failed', (select count(*) from public.payment_events where processing_error is not null),
    'distances', (
      select coalesce(jsonb_agg(jsonb_build_object('distance', d.target_distance, 'count', d.n) order by d.n desc), '[]')
      from (select target_distance, count(*) as n from public.training_profiles group by target_distance) d),
    'calculator', jsonb_build_object(
      'users', (select count(*) from public.user_pace_tests),
      'last_30d', (select count(*) from public.user_pace_tests where updated_at > now() - interval '30 days'))
  );
end;
$$;
revoke execute on function public.admin_dashboard() from public, anon;
grant execute on function public.admin_dashboard() to authenticated;


-- ===== supabase/migrations/20261025000100_admin_only_in_db.sql =====
-- El rol de administrador ya no se otorga por correo: solo se cambia directamente en la base.
-- Con el registro en un paso (sin correo de confirmación) el correo queda verificado en el alta,
-- así que la regla "admin al confirmar el correo del dueño" permitiría obtener admin registrándose.
-- La cuenta admin existente no cambia.
-- Reversión: supabase/rollback/20261025000100_admin_only_in_db.down.sql

-- 1) Fuera la regla por correo y la lista de correos de administrador (solo tenía el del dueño).
drop trigger if exists on_auth_user_owner_admin on auth.users;
drop function if exists public.grant_owner_admin();
drop table if exists public.admin_emails;

-- 2) Ningún pedido desde la app o la API (ni siquiera de un admin o del servidor con la clave de
--    servicio) puede dar ni quitar el rol admin. Solo desde la base (SQL), fuera de la API.
create or replace function public.guard_profile_privileges()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  from_api constant boolean := session_user = 'authenticator'
    or coalesce(current_setting('role', true), 'none') in ('anon', 'authenticated', 'service_role');
begin
  if (new.role is distinct from old.role or new.can_validate_plans is distinct from old.can_validate_plans) then
    -- Las llamadas con service_role (servidor) no tienen auth.uid().
    if (select auth.uid()) is not null and not public.is_admin() then
      raise exception 'No autorizado para modificar roles o permisos' using errcode = '42501';
    end if;
    if new.id = (select auth.uid()) and new.role <> 'admin' and old.role = 'admin' then
      raise exception 'Un administrador no puede quitarse su propio rol' using errcode = '42501';
    end if;
    if new.role is distinct from old.role and 'admin' in (new.role::text, old.role::text) and from_api then
      raise exception 'El rol de administrador solo se cambia directamente en la base' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;


-- ===== supabase/migrations/20261030000100_payment_notifications.sql =====
-- Notificaciones de pagos: avisos al admin (pagos aprobados y rechazados), avisos al usuario cuando
-- falla el débito automático, período de gracia de 5 días y suscripciones push (PWA).
-- Solo agrega tablas, columnas y funciones, y reemplaza has_premium: no borra datos.
-- Reversión: supabase/rollback/20261030000100_payment_notifications.down.sql

-- 1) Motivo del rechazo de cada débito (status_detail de Mercado Pago, p. ej. cc_rejected_insufficient_amount).
alter table public.subscription_payments add column failure_code text;

-- 2) Período de gracia: con un débito rechazado la suscripción pasa a past_due y conserva el acceso
--    hasta grace_until (5 días) mientras Mercado Pago reintenta el cobro.
alter table public.subscriptions add column grace_until timestamptz;
comment on column public.subscriptions.grace_until is 'Fin del período de gracia de un débito rechazado (estado past_due).';

create or replace function public.has_premium(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.subscriptions s
    join public.subscription_products p on p.id = s.product_id
    where s.user_id = p_user
      and p.tier = 'premium'
      and (
        (s.status in ('active', 'trialing') and (s.current_period_end is null or s.current_period_end > now()))
        -- Débito rechazado: acceso hasta el fin de la gracia (o del período, si no hay gracia).
        or (s.status = 'past_due' and coalesce(s.grace_until, s.current_period_end, 'infinity'::timestamptz) > now())
        or (s.status = 'cancelled' and s.current_period_end > now())
      )
  )
  or exists (
    select 1 from public.profiles pr
    where pr.id = p_user and pr.role = 'admin'
      and coalesce(case when p_user = (select auth.uid()) then public.view_as_mode() end, 'premium') = 'premium'
  );
$$;

-- 3) Notificaciones para el admin. Las escribe el servidor (webhook y tarea diaria) con la clave de
--    servicio; dedupe_key evita duplicados aunque Mercado Pago repita el aviso.
create table public.admin_notifications (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('payment_approved', 'payment_failed', 'payment_recovered', 'access_ended')),
  user_id uuid references public.profiles (id) on delete set null,
  subscription_id uuid references public.subscriptions (id) on delete set null,
  title text not null,
  body text not null,
  data jsonb not null default '{}'::jsonb,
  dedupe_key text not null unique,
  read_at timestamptz,
  created_at timestamptz not null default now()
);
create index admin_notifications_unread_idx on public.admin_notifications (created_at desc) where read_at is null;
create index admin_notifications_kind_idx on public.admin_notifications (kind, created_at desc);
alter table public.admin_notifications enable row level security;
create policy admin_notifications_admin_read on public.admin_notifications for select to authenticated using (public.is_admin());
create policy admin_notifications_admin_update on public.admin_notifications for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
revoke update on public.admin_notifications from authenticated;
grant update (read_at) on public.admin_notifications to authenticated;

-- 4) Avisos al usuario (cartel en la app): débito rechazado, pago regularizado, acceso cortado.
create table public.user_notices (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  subscription_id uuid references public.subscriptions (id) on delete set null,
  kind text not null check (kind in ('payment_failed', 'payment_recovered', 'access_ended')),
  message text not null,
  action_url text,
  dedupe_key text not null unique,
  resolved_at timestamptz,
  seen_at timestamptz,
  created_at timestamptz not null default now()
);
create index user_notices_user_idx on public.user_notices (user_id, created_at desc);
alter table public.user_notices enable row level security;
create policy user_notices_own_read on public.user_notices for select to authenticated
  using (user_id = (select auth.uid()) or public.is_staff());
create policy user_notices_own_seen on public.user_notices for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
revoke update on public.user_notices from authenticated;
grant update (seen_at) on public.user_notices to authenticated;

-- 5) Suscripciones push (Web Push) de cada dispositivo.
create table public.push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  endpoint text not null unique check (endpoint ~ '^https://'),
  p256dh text not null,
  auth text not null,
  created_at timestamptz not null default now()
);
create index push_subscriptions_user_idx on public.push_subscriptions (user_id);
alter table public.push_subscriptions enable row level security;
create policy push_subscriptions_own_read on public.push_subscriptions for select to authenticated using (user_id = (select auth.uid()));
create policy push_subscriptions_own_insert on public.push_subscriptions for insert to authenticated with check (user_id = (select auth.uid()));
create policy push_subscriptions_own_delete on public.push_subscriptions for delete to authenticated using (user_id = (select auth.uid()));

-- 6) Canales de aviso al admin (mail y push), activables desde el panel. Una sola fila.
create table public.notification_settings (
  id boolean primary key default true check (id),
  admin_email_enabled boolean not null default true,
  admin_push_enabled boolean not null default true,
  updated_at timestamptz not null default now()
);
insert into public.notification_settings (id) values (true) on conflict do nothing;
alter table public.notification_settings enable row level security;
create policy notification_settings_admin_read on public.notification_settings for select to authenticated using (public.is_admin());
create policy notification_settings_admin_update on public.notification_settings for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- 7) Panel: débitos rechazados de los últimos 90 días y en qué quedó cada caso.
create or replace function public.admin_payment_problems()
returns table (
  payment_id uuid, provider_payment_id text, failed_at timestamptz, failure_code text,
  amount_minor bigint, currency text, user_id uuid, email text, display_name text,
  plan text, subscription_status public.subscription_status, grace_until timestamptz, resolved boolean
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  return query
  select sp.id, sp.provider_payment_id, sp.paid_at, sp.failure_code, sp.amount_minor, sp.currency,
         sp.user_id, u.email::text, pr.display_name, p.name, s.status, s.grace_until,
         exists (select 1 from public.subscription_payments ok
                 where ok.subscription_id = sp.subscription_id and ok.status = 'approved' and ok.paid_at > sp.paid_at)
  from public.subscription_payments sp
  join public.profiles pr on pr.id = sp.user_id
  join auth.users u on u.id = sp.user_id
  left join public.subscriptions s on s.id = sp.subscription_id
  left join public.subscription_products p on p.id = s.product_id
  where sp.status = 'rejected' and sp.paid_at > now() - interval '90 days'
  order by sp.paid_at desc;
end;
$$;
revoke execute on function public.admin_payment_problems() from public, anon;
grant execute on function public.admin_payment_problems() to authenticated;


-- ===== supabase/migrations/20261109000100_admin_subscribers.sql =====
-- Panel de administración: quién compró una suscripción y cuándo se le debitó.
-- Solo lectura y solo para administradores. No cambia ninguna tabla ni dato.

-- Una fila por usuario con suscripción (la más reciente): plan, origen (Mercado Pago o asignada a
-- mano), estado, próximo vencimiento y resumen de los débitos aprobados.
create or replace function public.admin_subscribers()
returns table (
  user_id uuid, email text, display_name text,
  subscription_id uuid, plan text, billing_interval text, provider public.payment_provider,
  status public.subscription_status, started_at timestamptz, current_period_end timestamptz,
  cancel_at_period_end boolean, grace_until timestamptz, subscribed_at timestamptz,
  approved_count bigint, total_paid_minor bigint, paid_currency text,
  last_paid_at timestamptz, last_paid_minor bigint
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  return query
  select x.* from (
    select distinct on (s.user_id)
           s.user_id as uid, u.email::text as mail, p.display_name as dname,
           s.id as sid, pr.name as plan_name, pr.billing_interval::text as interval_code, s.provider as prov,
           s.status as sstatus, s.started_at as started, s.current_period_end as period_end,
           s.cancel_at_period_end as cancels, s.grace_until as grace, s.created_at as subscribed,
           coalesce(pay.approved_count, 0) as approved, pay.total_minor as total, pay.currency as cur,
           last.paid_at as last_paid, last.amount_minor as last_amount
    from public.subscriptions s
    join public.profiles p on p.id = s.user_id
    join auth.users u on u.id = s.user_id
    join public.subscription_products pr on pr.id = s.product_id
    left join lateral (
      -- Total solo si todos los débitos son de la misma moneda (si no, sumarlos no tiene sentido).
      select count(*) as approved_count,
             case when count(distinct sp.currency) <= 1 then sum(sp.amount_minor)::bigint end as total_minor,
             min(sp.currency) as currency
      from public.subscription_payments sp
      where sp.user_id = s.user_id and sp.status = 'approved'
    ) pay on true
    left join lateral (
      select sp.paid_at, sp.amount_minor
      from public.subscription_payments sp
      where sp.user_id = s.user_id and sp.status = 'approved'
      order by sp.paid_at desc limit 1
    ) last on true
    order by s.user_id, s.created_at desc
  ) x
  order by coalesce(x.last_paid, x.subscribed) desc;
end;
$$;
revoke execute on function public.admin_subscribers() from public, anon;
grant execute on function public.admin_subscribers() to authenticated;

-- Débitos (aprobados, rechazados, pendientes y devueltos) con el correo de cada usuario, del más
-- nuevo al más viejo. Con p_user_id, solo los de esa persona.
create or replace function public.admin_debits(p_user_id uuid default null, p_limit integer default 50, p_offset integer default 0)
returns table (
  payment_id uuid, provider public.payment_provider, provider_payment_id text, status text,
  amount_minor bigint, currency text, paid_at timestamptz, failure_code text,
  user_id uuid, email text, display_name text, total_count bigint
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  return query
  select sp.id, sp.provider, sp.provider_payment_id, sp.status,
         sp.amount_minor, sp.currency, sp.paid_at, sp.failure_code,
         sp.user_id, u.email::text, p.display_name, count(*) over ()
  from public.subscription_payments sp
  join public.profiles p on p.id = sp.user_id
  join auth.users u on u.id = sp.user_id
  where p_user_id is null or sp.user_id = p_user_id
  order by sp.paid_at desc
  limit least(greatest(p_limit, 1), 200) offset greatest(p_offset, 0);
end;
$$;
revoke execute on function public.admin_debits(uuid, integer, integer) from public, anon;
grant execute on function public.admin_debits(uuid, integer, integer) to authenticated;


-- ===== supabase/migrations/20261109000200_free_plan_texts.sql =====
-- Plan gratis: la descripción y la lista de la portada dicen qué incluye (todos los planes, con la
-- primera semana liberada) y que para seguir entrenando hay que suscribirse. Solo textos del producto.
update public.subscription_products
set description = 'Elegí cualquier plan y entrená gratis la primera semana.',
    features = array[
      'Acceso a todos los planes: 5K, 10K, 21K y 42K',
      'La primera semana del plan que elijas, día por día',
      'Registro de entrenamientos y perfil del corredor',
      'Para seguir entrenando después, te suscribís'
    ]
where code = 'free';


-- ===== supabase/migrations/20261109000300_runnie.sql =====
-- Runnie, el asistente de RUNNER 360: cupo diario de mensajes por persona (hora de Argentina).
-- Solo se cuenta cuántos mensajes se enviaron; el texto de las conversaciones no se guarda.
-- Tope: 5 por día sin suscripción, 30 con suscripción (lo decide la base, no el navegador).

create table public.runnie_usage (
  user_id uuid not null references public.profiles (id) on delete cascade,
  day date not null,
  messages integer not null default 0 check (messages >= 0),
  primary key (user_id, day)
);
comment on table public.runnie_usage is 'Mensajes enviados a Runnie por persona y día (solo el conteo, sin contenido).';
alter table public.runnie_usage enable row level security;
-- Cada persona ve su propio conteo. Nadie lo escribe directo: solo las funciones de abajo.
create policy runnie_usage_own_read on public.runnie_usage for select to authenticated using (user_id = (select auth.uid()));

-- Día actual en Argentina (el cupo se renueva a la medianoche de Buenos Aires).
create or replace function public.runnie_today()
returns date language sql stable set search_path = '' as $$
  select (now() at time zone 'America/Argentina/Buenos_Aires')::date;
$$;

-- Tope diario de quien llama: 30 con suscripción (o plan anual), 5 sin suscripción.
create or replace function public.runnie_daily_limit()
returns integer language sql stable security definer set search_path = '' as $$
  select case when public.has_premium((select auth.uid())) then 30 else 5 end;
$$;

-- Mensajes que le quedan hoy a quien llama.
create or replace function public.runnie_remaining()
returns integer language sql stable security definer set search_path = '' as $$
  select greatest(0, public.runnie_daily_limit() - coalesce(
    (select u.messages from public.runnie_usage u where u.user_id = (select auth.uid()) and u.day = public.runnie_today()), 0));
$$;

-- Toma un mensaje del cupo de hoy, de forma atómica. Devuelve cuántos quedan después, o -1 si no quedaban.
create or replace function public.runnie_take_message()
returns integer language plpgsql volatile security definer set search_path = '' as $$
declare
  uid uuid := (select auth.uid());
  lim integer;
  used integer;
begin
  if uid is null then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  lim := public.runnie_daily_limit();
  insert into public.runnie_usage as u (user_id, day, messages)
  values (uid, public.runnie_today(), 1)
  on conflict (user_id, day) do update set messages = u.messages + 1 where u.messages < lim
  returning u.messages into used;
  if used is null then
    return -1;
  end if;
  return lim - used;
end;
$$;

-- Devuelve el mensaje al cupo cuando Runnie no pudo responder. Solo el servidor (service_role):
-- si la pudiera llamar cada persona, podría reponerse el cupo sin límite.
create or replace function public.runnie_give_back(p_user uuid)
returns void language sql volatile security definer set search_path = '' as $$
  update public.runnie_usage set messages = messages - 1
  where user_id = p_user and day = public.runnie_today() and messages > 0;
$$;

revoke execute on function public.runnie_daily_limit() from public, anon;
revoke execute on function public.runnie_remaining() from public, anon;
revoke execute on function public.runnie_take_message() from public, anon;
revoke execute on function public.runnie_give_back(uuid) from public, anon, authenticated;
grant execute on function public.runnie_daily_limit() to authenticated;
grant execute on function public.runnie_remaining() to authenticated;
grant execute on function public.runnie_take_message() to authenticated;
grant execute on function public.runnie_give_back(uuid) to service_role;


-- ===== supabase/migrations/20261109000400_runnie_solo_suscripcion.sql =====
-- Runnie pasa a ser parte de la suscripción: 30 mensajes por día con suscripción (o plan anual) y
-- 0 sin suscripción. Además, con tope 0 no se registra ningún mensaje (antes, el primer mensaje
-- del día entraba aunque el tope fuera 0).

create or replace function public.runnie_daily_limit()
returns integer language sql stable security definer set search_path = '' as $$
  select case when public.has_premium((select auth.uid())) then 30 else 0 end;
$$;

create or replace function public.runnie_take_message()
returns integer language plpgsql volatile security definer set search_path = '' as $$
declare
  uid uuid := (select auth.uid());
  lim integer;
  used integer;
begin
  if uid is null then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  lim := public.runnie_daily_limit();
  if lim <= 0 then
    return -1;
  end if;
  insert into public.runnie_usage as u (user_id, day, messages)
  values (uid, public.runnie_today(), 1)
  on conflict (user_id, day) do update set messages = u.messages + 1 where u.messages < lim
  returning u.messages into used;
  if used is null then
    return -1;
  end if;
  return lim - used;
end;
$$;


-- ===== supabase/migrations/20261110000100_runnie_beneficio.sql =====
-- Runnie en la lista de beneficios de la suscripción mensual (la portada y Suscripción la muestran).
-- El plan anual ya dice "Todo lo incluido en Premium mensual". Solo textos del producto; no se repite.
update public.subscription_products
set features = array_append(features, 'Runnie, tu asistente: respuestas a tus dudas de entrenamiento y de la app')
where code = 'premium_monthly'
  and not ('Runnie, tu asistente: respuestas a tus dudas de entrenamiento y de la app' = any (features));


-- ===== supabase/migrations/20261110000200_passkeys.sql =====
-- Ingreso con huella, Face ID o el bloqueo del dispositivo (llaves de acceso / passkeys, WebAuthn).
-- La huella nunca sale del dispositivo: acá se guarda solo la clave PÚBLICA de cada llave, con la
-- que el servidor verifica la firma al ingresar. Las llaves las crea y actualiza solo el servidor
-- (service_role); cada persona ve y borra las suyas.

create table public.passkeys (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  credential_id text not null unique check (char_length(credential_id) between 16 and 1024),
  public_key text not null check (char_length(public_key) between 16 and 2048),
  counter bigint not null default 0 check (counter >= 0),
  transports text[] not null default '{}',
  device_name text not null default 'Este dispositivo' check (char_length(device_name) between 1 and 60),
  backed_up boolean not null default false,
  created_at timestamptz not null default now(),
  last_used_at timestamptz
);
comment on table public.passkeys is 'Llaves de acceso (huella/Face ID) de cada cuenta: solo la clave pública, nunca datos biométricos.';
create index passkeys_user_idx on public.passkeys (user_id);
alter table public.passkeys enable row level security;
create policy passkeys_own_read on public.passkeys for select to authenticated using (user_id = (select auth.uid()));
create policy passkeys_own_delete on public.passkeys for delete to authenticated using (user_id = (select auth.uid()));

-- Desafíos de un solo uso para registrar una llave o ingresar con ella (vencen a los 5 minutos).
-- Solo el servidor los lee y escribe: sin políticas para usuarios.
create table public.passkey_challenges (
  id uuid primary key default gen_random_uuid(),
  purpose text not null check (purpose in ('register', 'login')),
  user_id uuid references public.profiles (id) on delete cascade,
  challenge text not null,
  expires_at timestamptz not null default now() + interval '5 minutes',
  constraint passkey_challenges_register_user check (purpose = 'login' or user_id is not null)
);
create index passkey_challenges_expires_idx on public.passkey_challenges (expires_at);
alter table public.passkey_challenges enable row level security;
revoke all on public.passkey_challenges from anon, authenticated;
revoke insert, update on public.passkeys from anon, authenticated;


-- ===== supabase/migrations/20261110000300_passkeys_sin_anonimos.sql =====
-- Llaves de acceso: los visitantes sin cuenta no tienen ningún permiso sobre la tabla (las reglas
-- ya no les mostraban filas; esto es una capa más).
revoke all on public.passkeys from anon;


-- ===== supabase/migrations/20261110000400_heart_rate.sql =====
-- Pulsaciones medidas con la cámara (fotopletismografía): conteo de 6" × 10.
-- bpm lo calcula la base (beats × 10): nunca puede quedar distinto. Solo se guardan lecturas de
-- calidad suficiente (confidence >= 0,5). Cada persona ve, crea y borra las suyas; no se editan.
-- Nunca se guardan imágenes: el video se procesa en el dispositivo.

create table public.heart_rate_measurements (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  beats smallint not null check (beats between 4 and 21),
  bpm smallint generated always as (beats * 10) stored,
  confidence numeric(4, 3) not null check (confidence >= 0.5 and confidence <= 1),
  context text not null default 'reposo' check (context in ('reposo', 'post_carrera', 'otro')),
  run_id uuid references public.workout_logs (id) on delete set null,
  measured_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  constraint heart_rate_measured_not_future check (measured_at <= created_at + interval '5 minutes')
);
comment on table public.heart_rate_measurements is 'Pulsaciones (6" × 10) medidas con la cámara del celular. Estimativo, no es un dato médico.';
create index heart_rate_user_idx on public.heart_rate_measurements (user_id, measured_at desc);
create index heart_rate_run_idx on public.heart_rate_measurements (run_id) where run_id is not null;

alter table public.heart_rate_measurements enable row level security;
create policy heart_rate_own_read on public.heart_rate_measurements for select to authenticated
  using (user_id = (select auth.uid()));
-- Al crear: es propia y, si se asocia a una carrera, la carrera también es propia.
create policy heart_rate_own_insert on public.heart_rate_measurements for insert to authenticated
  with check (
    user_id = (select auth.uid())
    and (run_id is null or exists (select 1 from public.workout_logs w where w.id = run_id and w.user_id = (select auth.uid())))
  );
create policy heart_rate_own_delete on public.heart_rate_measurements for delete to authenticated
  using (user_id = (select auth.uid()));
revoke all on public.heart_rate_measurements from anon;
revoke update on public.heart_rate_measurements from authenticated;


-- ===== supabase/migrations/20261111000100_wellness.sql =====
-- Cuestionario wellness diario (antes de entrenar): sueño, energía, dolor muscular, estrés y ánimo,
-- de 1 (peor) a 5 (mejor). score = suma (5–25) lo calcula la base. Uno por persona y día (se puede
-- corregir). Son datos de salud: solo con consentimiento vigente. Los ve la persona y el equipo
-- (entrenador / admin) para seguir su recuperación. Solo agrega una tabla: no toca datos existentes.

create table public.wellness_checkins (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  check_date date not null,
  sleep smallint not null check (sleep between 1 and 5),
  energy smallint not null check (energy between 1 and 5),
  soreness smallint not null check (soreness between 1 and 5),
  stress smallint not null check (stress between 1 and 5),
  mood smallint not null check (mood between 1 and 5),
  score smallint generated always as (sleep + energy + soreness + stress + mood) stored,
  note text check (note is null or char_length(note) <= 300),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint wellness_one_per_day unique (user_id, check_date),
  -- Fecha local de la persona: como mucho un día adelante del UTC del servidor.
  constraint wellness_not_future check (check_date <= (created_at at time zone 'UTC')::date + 1)
);
comment on table public.wellness_checkins is 'Wellness diario (1–5 por ítem, score 5–25). Dato de salud: requiere consentimiento.';
create index wellness_user_date_idx on public.wellness_checkins (user_id, check_date desc);
create index wellness_date_idx on public.wellness_checkins (check_date desc);
create trigger wellness_set_updated_at before update on public.wellness_checkins
for each row execute function public.set_updated_at();

alter table public.wellness_checkins enable row level security;
create policy wellness_select on public.wellness_checkins for select to authenticated
  using (user_id = (select auth.uid()) or public.is_staff());
create policy wellness_insert_own on public.wellness_checkins for insert to authenticated
  with check (user_id = (select auth.uid()) and public.has_consent((select auth.uid()), 'health_data'));
create policy wellness_update_own on public.wellness_checkins for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()) and public.has_consent((select auth.uid()), 'health_data'));
create policy wellness_delete_own on public.wellness_checkins for delete to authenticated
  using (user_id = (select auth.uid()));
revoke all on public.wellness_checkins from anon;


-- ===== supabase/migrations/20261112000100_strength_sessions.sql =====
-- Fuerza desde el contenido 2026.13: cada rutina tiene dos sesiones de 5 ejercicios con su patrón de
-- movimiento (básicos de rodilla y cadera, auxiliar, empuje y tracción). Solo agrega dos columnas; las
-- versiones anteriores quedan como estaban (sesión 1, sin patrón).

alter table public.library_strength_exercises
  add column session smallint not null default 1 check (session in (1, 2)),
  add column pattern text check (pattern is null or pattern in (
    'knee_basic', 'hip_basic', 'knee_aux', 'hip_aux', 'push_horizontal', 'pull_horizontal', 'push_vertical', 'pull_vertical'
  ));
comment on column public.library_strength_exercises.session is 'Sesión de fuerza de la semana (1 = pesada, 2 = liviana). Desde 2026.13.';
comment on column public.library_strength_exercises.pattern is 'Patrón de movimiento del ejercicio. Desde 2026.13; null en versiones anteriores.';


-- ===== supabase/migrations/20261113000100_email_campaigns.sql =====
-- Correos de motivación: cada semana a quienes no tienen suscripción (invitación a suscribirse) y cada
-- 15 días a quienes sí (aliento para seguir entrenando). Cada persona puede darse de baja con el link del
-- correo (sin iniciar sesión) o desde su perfil. Solo agrega tablas y una función: no toca datos.

-- Preferencia y token de baja (uno por persona).
create table public.email_preferences (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  motivational boolean not null default true,
  unsubscribe_token uuid not null unique default gen_random_uuid(),
  updated_at timestamptz not null default now()
);
comment on table public.email_preferences is 'Correos de motivación (opt-out) y token del link de baja.';
create trigger email_preferences_set_updated_at before update on public.email_preferences
for each row execute function public.set_updated_at();
alter table public.email_preferences enable row level security;
create policy email_preferences_own_read on public.email_preferences for select to authenticated
  using (user_id = (select auth.uid()));
create policy email_preferences_own_update on public.email_preferences for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
revoke all on public.email_preferences from anon;
revoke insert, update, delete on public.email_preferences from authenticated;
-- Desde el perfil solo se cambia la preferencia (el token no).
grant update (motivational) on public.email_preferences to authenticated;

-- Fila para cada perfil nuevo y para los que ya existen.
create or replace function public.create_email_preferences()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.email_preferences (user_id) values (new.id) on conflict (user_id) do nothing;
  return new;
end;
$$;
revoke execute on function public.create_email_preferences() from public, anon, authenticated;
create trigger profiles_email_preferences after insert on public.profiles
for each row execute function public.create_email_preferences();
insert into public.email_preferences (user_id) select id from public.profiles on conflict (user_id) do nothing;

-- Registro de envíos (evita duplicados y marca la frecuencia). Solo el servidor lo usa.
create table public.email_sends (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  kind text not null check (kind in ('invite', 'encourage')),
  sent_on date not null default current_date,
  created_at timestamptz not null default now(),
  constraint email_sends_once_per_day unique (user_id, kind, sent_on)
);
comment on table public.email_sends is 'Correos de motivación enviados (invitación semanal y aliento quincenal).';
create index email_sends_user_kind_idx on public.email_sends (user_id, kind, sent_on desc);
alter table public.email_sends enable row level security;
create policy email_sends_staff_read on public.email_sends for select to authenticated using (public.is_admin());
revoke all on public.email_sends from anon;
revoke insert, update, delete on public.email_sends from authenticated;

-- Destinatarios posibles (correo confirmado, cuenta de más de 2 días, sin baja; nunca administradores),
-- con su estado de suscripción y el último envío de cada tipo. Solo para el servidor (service_role).
create or replace function public.email_campaign_candidates()
returns table (user_id uuid, email text, display_name text, premium boolean, last_invite date, last_encourage date, unsubscribe_token uuid)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id, u.email::text, p.display_name, public.has_premium(p.id),
         (select max(s.sent_on) from public.email_sends s where s.user_id = p.id and s.kind = 'invite'),
         (select max(s.sent_on) from public.email_sends s where s.user_id = p.id and s.kind = 'encourage'),
         ep.unsubscribe_token
  from public.profiles p
  join auth.users u on u.id = p.id
  join public.email_preferences ep on ep.user_id = p.id
  where u.email is not null
    and u.email_confirmed_at is not null
    and p.role <> 'admin'
    and p.created_at < now() - interval '2 days'
    and ep.motivational;
$$;
revoke execute on function public.email_campaign_candidates() from public, anon, authenticated;
grant execute on function public.email_campaign_candidates() to service_role;

-- Baja con el link del correo (sin sesión): solo con el token, que no se puede adivinar.
create or replace function public.email_unsubscribe(p_token uuid)
returns boolean
language sql
security definer
set search_path = ''
as $$
  with u as (
    update public.email_preferences set motivational = false where unsubscribe_token = p_token returning user_id
  )
  select exists (select 1 from u);
$$;
revoke execute on function public.email_unsubscribe(uuid) from public, authenticated;
grant execute on function public.email_unsubscribe(uuid) to anon, authenticated, service_role;


-- ===== supabase/migrations/20261113000200_runnie_gratis.sql =====
-- Runnie pasa a ser gratis para todas las personas con cuenta (responde la propia app, sin costo):
-- deja de figurar entre los beneficios de la suscripción mensual y pasa a la lista del plan gratis.
-- Solo textos del producto.
-- El cupo diario (runnie_usage y sus funciones) queda sin uso; no se borra nada.
update public.subscription_products
set features = array_remove(features, 'Runnie, tu asistente: respuestas a tus dudas de entrenamiento y de la app')
where code = 'premium_monthly';

update public.subscription_products
set features = array_append(features, 'Runnie, tu asistente: respuestas a tus dudas de entrenamiento y de la app')
where code = 'free'
  and not ('Runnie, tu asistente: respuestas a tus dudas de entrenamiento y de la app' = any (features));


-- ===== supabase/migrations/20261114000100_birthday_emails.sql =====
-- Correo de cumpleaños: el día del cumpleaños (según la fecha de nacimiento del perfil) cada persona
-- recibe una felicitación. Respeta la misma baja que los correos de motivación (Perfil → Correos o el
-- link del correo). Solo agrega un tipo de envío y una función: no toca datos.

-- Nuevo tipo de envío.
alter table public.email_sends drop constraint email_sends_kind_check;
alter table public.email_sends add constraint email_sends_kind_check check (kind in ('invite', 'encourage', 'birthday'));
comment on table public.email_sends is 'Correos enviados: invitación semanal, aliento quincenal y cumpleaños.';

-- Quienes cumplen años en p_today (correo confirmado y sin baja). Quien nació un 29 de febrero recibe el
-- saludo el 28 en los años que no son bisiestos. Uno por año. Solo para el servidor (service_role).
create or replace function public.email_birthday_candidates(p_today date)
returns table (user_id uuid, email text, display_name text, unsubscribe_token uuid)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id, u.email::text, p.display_name, ep.unsubscribe_token
  from public.profiles p
  join auth.users u on u.id = p.id
  join public.email_preferences ep on ep.user_id = p.id
  where u.email is not null
    and u.email_confirmed_at is not null
    and ep.motivational
    and p.birth_date is not null
    and p.birth_date < p_today
    and (
      (extract(month from p.birth_date) = extract(month from p_today) and extract(day from p.birth_date) = extract(day from p_today))
      or (
        extract(month from p.birth_date) = 2 and extract(day from p.birth_date) = 29
        and extract(month from p_today) = 2 and extract(day from p_today) = 28
        and not (extract(year from p_today)::int % 4 = 0 and (extract(year from p_today)::int % 100 <> 0 or extract(year from p_today)::int % 400 = 0))
      )
    )
    and not exists (
      select 1 from public.email_sends s where s.user_id = p.id and s.kind = 'birthday' and s.sent_on > p_today - 300
    );
$$;
revoke execute on function public.email_birthday_candidates(date) from public, anon, authenticated;
grant execute on function public.email_birthday_candidates(date) to service_role;


-- ===== supabase/migrations/20261114000200_admin_deletions.sql =====
-- Administración: borrar personas y suscripciones que no están activas.
-- 1) Al borrar una persona, sus débitos quedan guardados sin datos personales (user_id en null) para
--    que los ingresos no cambien; cada débito guarda si fue mensual o anual.
-- 2) Funciones para el panel: qué impide borrar a una persona y borrar una suscripción inactiva; la
--    lista de débitos incluye los de cuentas borradas.
-- No borra datos por sí misma: solo cambia la referencia de los débitos y completa su período.

-- 1) Débitos: período (mensual o anual) propio y persona opcional.
alter table public.subscription_payments add column billing_interval public.billing_interval;
comment on column public.subscription_payments.billing_interval is 'Mensual o anual (del producto de la suscripción): se conserva aunque se borre la suscripción o la persona.';
update public.subscription_payments sp
set billing_interval = p.billing_interval
from public.subscriptions s
join public.subscription_products p on p.id = s.product_id
where s.id = sp.subscription_id and sp.billing_interval is null;

create or replace function public.fill_payment_interval()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.billing_interval is null and new.subscription_id is not null then
    select p.billing_interval into new.billing_interval
    from public.subscriptions s join public.subscription_products p on p.id = s.product_id
    where s.id = new.subscription_id;
  end if;
  return new;
end;
$$;
revoke execute on function public.fill_payment_interval() from public, anon, authenticated;
create trigger subscription_payments_fill_interval before insert or update of subscription_id on public.subscription_payments
for each row execute function public.fill_payment_interval();

alter table public.subscription_payments alter column user_id drop not null;
alter table public.subscription_payments drop constraint subscription_payments_user_id_fkey;
alter table public.subscription_payments add constraint subscription_payments_user_id_fkey
  foreign key (user_id) references public.profiles (id) on delete set null;
comment on column public.subscription_payments.user_id is 'Persona que pagó; null si la cuenta se borró (el débito se conserva sin datos personales).';

-- Ingresos por período: usan el período guardado en el débito.
create or replace function public.admin_dashboard()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  tz constant text := 'America/Argentina/Buenos_Aires';
  this_month date := date_trunc('month', now() at time zone tz)::date;
begin
  if not public.is_admin() then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'users_total', (select count(*) from public.profiles),
    'users_this_week', (select count(*) from public.profiles where (created_at at time zone tz)::date >= date_trunc('week', now() at time zone tz)::date),
    'users_this_month', (select count(*) from public.profiles where (created_at at time zone tz)::date >= this_month),
    'users_by_week', (
      select coalesce(jsonb_agg(jsonb_build_object('week', w::date, 'count',
        (select count(*) from public.profiles p where date_trunc('week', p.created_at at time zone tz) = w)) order by w), '[]')
      from generate_series(date_trunc('week', now() at time zone tz) - interval '7 weeks', date_trunc('week', now() at time zone tz), interval '1 week') w),
    'users_by_month', (
      select coalesce(jsonb_agg(jsonb_build_object('month', m::date, 'count',
        (select count(*) from public.profiles p where date_trunc('month', p.created_at at time zone tz) = m)) order by m), '[]')
      from generate_series(this_month - interval '5 months', this_month, interval '1 month') m),
    'subs', (
      select jsonb_build_object(
        'active', count(*) filter (where s.status in ('active', 'trialing', 'past_due') and (s.current_period_end is null or s.current_period_end > now())),
        'cancelled', count(*) filter (where s.status = 'cancelled'),
        'expired', count(*) filter (where s.status = 'expired' or (s.status in ('active', 'trialing', 'past_due') and s.current_period_end <= now())),
        'pending', count(*) filter (where s.status = 'pending'))
      from public.subscriptions s where s.provider <> 'manual'),
    'subs_by_interval', (
      select coalesce(jsonb_object_agg(x.billing_interval::text, jsonb_build_object('active', x.active, 'expiring_15d', x.expiring, 'ended', x.ended)), '{}')
      from (
        select p.billing_interval,
               count(distinct s.user_id) filter (where s.status in ('active', 'trialing', 'past_due', 'cancelled') and s.current_period_end > now()
                 and (p.billing_interval = 'year' or s.status <> 'cancelled')) as active,
               count(distinct s.user_id) filter (where p.billing_interval = 'year' and s.status in ('active', 'cancelled')
                 and s.current_period_end > now() and s.current_period_end <= now() + interval '15 days') as expiring,
               count(distinct s.user_id) filter (where s.current_period_end <= now() or s.status = 'expired') as ended
        from public.subscriptions s join public.subscription_products p on p.id = s.product_id
        where s.provider <> 'manual' and p.tier = 'premium' and p.billing_interval is not null
        group by p.billing_interval) x),
    'subs_by_plan', (
      select coalesce(jsonb_agg(jsonb_build_object('plan', x.name, 'active', x.n) order by x.name), '[]')
      from (select p.name, count(s.id) filter (
              where s.status in ('active', 'trialing', 'past_due') and (s.current_period_end is null or s.current_period_end > now())) as n
            from public.subscription_products p
            left join public.subscriptions s on s.product_id = p.id and s.provider <> 'manual'
            where p.tier = 'premium' group by p.name) x),
    'revenue_by_month', (
      select coalesce(jsonb_agg(jsonb_build_object('month', r.month, 'currency', r.currency, 'amount_minor', r.amount) order by r.month, r.currency), '[]')
      from (select date_trunc('month', sp.paid_at at time zone tz)::date as month, coalesce(sp.currency, '—') as currency, sum(coalesce(sp.amount_minor, 0)) as amount
            from public.subscription_payments sp where sp.status = 'approved' group by 1, 2) r),
    'revenue_by_interval', (
      select coalesce(jsonb_agg(jsonb_build_object('interval', r.billing_interval, 'currency', r.currency, 'amount_minor', r.amount, 'payments', r.n) order by r.billing_interval, r.currency), '[]')
      from (select coalesce(sp.billing_interval::text, p.billing_interval::text, 'month') as billing_interval, coalesce(sp.currency, '—') as currency,
                   sum(coalesce(sp.amount_minor, 0)) as amount, count(*) as n
            from public.subscription_payments sp
            left join public.subscriptions s on s.id = sp.subscription_id
            left join public.subscription_products p on p.id = s.product_id
            where sp.status = 'approved' group by 1, 2) r),
    'payments_count', (select count(*) from public.subscription_payments),
    'payment_events_count', (select count(*) from public.payment_events),
    'payment_events_failed', (select count(*) from public.payment_events where processing_error is not null),
    'distances', (
      select coalesce(jsonb_agg(jsonb_build_object('distance', d.target_distance, 'count', d.n) order by d.n desc), '[]')
      from (select target_distance, count(*) as n from public.training_profiles group by target_distance) d),
    'calculator', jsonb_build_object(
      'users', (select count(*) from public.user_pace_tests),
      'last_30d', (select count(*) from public.user_pace_tests where updated_at > now() - interval '30 days'))
  );
end;
$$;
revoke execute on function public.admin_dashboard() from public, anon;
grant execute on function public.admin_dashboard() to authenticated;


-- 2) Qué impide borrar a una persona (null si se puede). Solo administradores.
create or replace function public.admin_user_deletion_block(p_user uuid)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  r public.app_role;
begin
  if not public.is_admin() then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  if p_user = (select auth.uid()) then return 'self'; end if;
  select role into r from public.profiles where id = p_user;
  if r is null then return 'missing'; end if;
  if r = 'admin' then return 'admin'; end if;
  if public.has_premium(p_user) or public.annual_access_until(p_user) is not null then return 'premium'; end if;
  -- Un débito automático que puede seguir cobrando: primero hay que cancelarlo.
  if exists (select 1 from public.subscriptions s where s.user_id = p_user and s.provider <> 'manual'
             and s.status in ('active', 'trialing', 'past_due')) then return 'subscription'; end if;
  if exists (select 1 from public.subscriptions s where s.user_id = p_user and s.provider <> 'manual'
             and s.status = 'pending' and s.created_at > now() - interval '2 days') then return 'pending'; end if;
  return null;
end;
$$;
revoke execute on function public.admin_user_deletion_block(uuid) from public, anon;
grant execute on function public.admin_user_deletion_block(uuid) to authenticated;

-- Una suscripción se puede borrar si no da acceso ni puede cobrar: cancelada o vencida y terminada,
-- asignada a mano y terminada, o pendiente de pago hace más de 2 días (un pago que nunca se hizo).
create or replace function public.subscription_deletable(p_status public.subscription_status, p_provider public.payment_provider,
  p_period_end timestamptz, p_created_at timestamptz)
returns boolean
language sql
stable
set search_path = ''
as $$
  select (p_status in ('cancelled', 'expired') and (p_period_end is null or p_period_end <= now()))
      or (p_provider = 'manual' and p_period_end is not null and p_period_end <= now())
      or (p_status = 'pending' and p_created_at <= now() - interval '2 days');
$$;

-- Borra una suscripción que no está activa (sus débitos quedan guardados). Solo administradores.
create or replace function public.admin_delete_subscription(p_subscription uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  s public.subscriptions%rowtype;
begin
  if not public.is_admin() then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  select * into s from public.subscriptions where id = p_subscription for update;
  if not found then return 'missing'; end if;
  if not public.subscription_deletable(s.status, s.provider, s.current_period_end, s.created_at) then return 'active'; end if;
  perform public.write_audit_log('subscription.deleted', 'subscription', s.id::text,
    jsonb_build_object('user_id', s.user_id, 'status', s.status, 'provider', s.provider));
  delete from public.subscriptions where id = s.id;
  return 'deleted';
end;
$$;
revoke execute on function public.admin_delete_subscription(uuid) from public, anon;
grant execute on function public.admin_delete_subscription(uuid) to authenticated;

-- Todos los débitos: también los de cuentas borradas (sin correo ni nombre).
create or replace function public.admin_debits(p_user_id uuid default null, p_limit integer default 50, p_offset integer default 0)
returns table (
  payment_id uuid, provider public.payment_provider, provider_payment_id text, status text,
  amount_minor bigint, currency text, paid_at timestamptz, failure_code text,
  user_id uuid, email text, display_name text, total_count bigint
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  return query
  select sp.id, sp.provider, sp.provider_payment_id, sp.status,
         sp.amount_minor, sp.currency, sp.paid_at, sp.failure_code,
         sp.user_id, u.email::text, p.display_name, count(*) over ()
  from public.subscription_payments sp
  left join public.profiles p on p.id = sp.user_id
  left join auth.users u on u.id = sp.user_id
  where p_user_id is null or sp.user_id = p_user_id
  order by sp.paid_at desc
  limit least(greatest(p_limit, 1), 200) offset greatest(p_offset, 0);
end;
$$;
revoke execute on function public.admin_debits(uuid, integer, integer) from public, anon;
grant execute on function public.admin_debits(uuid, integer, integer) to authenticated;


-- ===== supabase/migrations/20261114000300_cancel_locks_plan.sql =====
-- 1) La semana gratis queda fija en 1: ya no se puede cambiar desde el panel ni desde la API.
-- 2) Si la persona cancela su suscripción por su cuenta (o se reintegra el pago), al terminar el período que ya
--    pagó se bloquea el plan completo: lo que falta y lo que ya hizo (también la semana gratis). Vuelve a
--    abrirse si se suscribe de nuevo. Si la suscripción termina por débitos rechazados, sigue la regla de
--    siempre (lo pagado queda liberado), y el anual que termina conserva su plan. El historial de
--    entrenamientos no se toca.
-- Solo cambia una configuración (que ya vale 1) y reemplaza funciones: no borra datos.

update public.library_settings set free_preview_weeks = 1 where free_preview_weeks <> 1;
alter table public.library_settings add constraint library_settings_one_free_week check (free_preview_weeks = 1);
comment on column public.library_settings.free_preview_weeks is 'Semanas gratis de cualquier plan sin suscripción: fija en 1.';

-- ¿La persona canceló por su cuenta y ya terminó lo que pagó? Mira la última suscripción con pago
-- (no las asignadas a mano ni los pagos que nunca se hicieron) y solo si hoy no tiene acceso pago.
create or replace function public.plan_locked_by_cancellation(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select p_user is not null and not public.has_premium(p_user) and coalesce((
    -- Cancelada (por la persona, o un pago reintegrado), o la mensual con la renovación cancelada.
    -- El anual no se renueva solo: que termine no es una cancelación.
    select (s.status = 'cancelled' or (s.cancel_at_period_end and p.billing_interval = 'month')) and s.current_period_end <= now()
    from public.subscriptions s
    join public.subscription_products p on p.id = s.product_id
    where s.user_id = p_user and s.provider <> 'manual' and s.status <> 'pending' and s.current_period_end is not null
    order by s.created_at desc
    limit 1
  ), false);
$$;
revoke execute on function public.plan_locked_by_cancellation(uuid) from public, anon, authenticated;

-- Semanas liberadas: con la cancelación terminada, ninguna; si no, la regla de siempre.
create or replace function public.enrollment_open_weeks(p_enrollment uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when public.plan_locked_by_cancellation(e.user_id) then 0
    when public.enrollment_in_annual(e.user_id, e.created_at) then
      coalesce((select lp.duration_weeks from public.library_plans lp where lp.content_version = e.content_version and lp.id = e.plan_id), 0)
    else greatest(
      coalesce((select s.free_preview_weeks from public.library_settings s where s.id), 0),
      4 * greatest(
        (select count(*) from public.subscription_payments sp
          where sp.user_id = e.user_id and sp.status = 'approved' and sp.paid_at >= e.created_at - interval '31 days'),
        case when public.has_premium(e.user_id) then greatest(0, current_date - e.start_date) / 28 + 1 else 0 end
      )
    )
  end::integer
  from public.plan_enrollments e
  where e.id = p_enrollment
    and (e.user_id = (select auth.uid()) or public.is_staff());
$$;

-- Lectura de los días: la semana gratis tampoco se ve con la cancelación terminada.
create or replace function public.library_day_is_open(p_version text, p_plan text, p_week smallint)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select (p_week <= coalesce((select s.free_preview_weeks from public.library_settings s where s.id), 0)
          and not public.plan_locked_by_cancellation((select auth.uid())))
      or public.is_staff()
      or coalesce((select not f.requires_premium from public.app_features f where f.key = 'plan_library'), false)
      or exists (
        select 1 from public.plan_enrollments e
        where e.user_id = (select auth.uid()) and e.content_version = p_version and e.plan_id = p_plan
          and public.enrollment_open_weeks(e.id) >= p_week
      );
$$;
grant execute on function public.library_day_is_open(text, text, smallint) to anon, authenticated, service_role;

-- Para la app: si el plan de la persona quedó bloqueado por su cancelación (para avisarle por qué).
create or replace function public.my_plan_locked_by_cancellation()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.plan_locked_by_cancellation((select auth.uid()));
$$;
revoke execute on function public.my_plan_locked_by_cancellation() from public, anon;
grant execute on function public.my_plan_locked_by_cancellation() to authenticated;


-- ===== supabase/migrations/20261120000100_prices_ars.sql =====
-- Precios en pesos argentinos (precio final, sin cotización del dólar): Premium mensual $ 25.000 y
-- Premium anual $ 250.000. Los precios anteriores quedan desactivados (no se borran) y el cambio queda
-- en la auditoría de precios. Las suscripciones mensuales que ya existen siguen con el importe con el
-- que se dieron de alta en Mercado Pago.
with wanted(code, amount) as (values ('premium_monthly', 2500000::bigint), ('premium_yearly', 25000000::bigint))
update public.product_prices pr
set active = false
from public.subscription_products p, wanted w
where p.id = pr.product_id and p.code = w.code
  and pr.active and pr.provider is null
  and not (pr.currency = 'ARS' and pr.amount_minor = w.amount);

with wanted(code, amount) as (values ('premium_monthly', 2500000::bigint), ('premium_yearly', 25000000::bigint))
insert into public.product_prices (product_id, currency, amount_minor, provider, active)
select p.id, 'ARS', w.amount, null, true
from wanted w join public.subscription_products p on p.code = w.code
where not exists (
  select 1 from public.product_prices pr
  where pr.product_id = p.id and pr.active and pr.provider is null and pr.currency = 'ARS' and pr.amount_minor = w.amount
);


-- ===== supabase/migrations/20261123000100_email_pay_links.sql =====
-- Pago desde el correo: cada persona tiene un código de pago propio (distinto del de baja) para que la
-- invitación semanal lleve directo a pagar en Mercado Pago sin iniciar sesión. El código solo permite
-- empezar el pago de su propia suscripción. Solo agrega una columna y devuelve el código en la lista de
-- destinatarios: no toca datos.

alter table public.email_preferences add column pay_token uuid not null unique default gen_random_uuid();
comment on column public.email_preferences.pay_token is 'Código del link de pago de los correos (empieza el pago de la propia suscripción).';

drop function if exists public.email_campaign_candidates();
create function public.email_campaign_candidates()
returns table (user_id uuid, email text, display_name text, premium boolean, last_invite date, last_encourage date, unsubscribe_token uuid, pay_token uuid)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id, u.email::text, p.display_name, public.has_premium(p.id),
         (select max(s.sent_on) from public.email_sends s where s.user_id = p.id and s.kind = 'invite'),
         (select max(s.sent_on) from public.email_sends s where s.user_id = p.id and s.kind = 'encourage'),
         ep.unsubscribe_token, ep.pay_token
  from public.profiles p
  join auth.users u on u.id = p.id
  join public.email_preferences ep on ep.user_id = p.id
  where u.email is not null
    and u.email_confirmed_at is not null
    and p.role <> 'admin'
    and p.created_at < now() - interval '2 days'
    and ep.motivational;
$$;
revoke execute on function public.email_campaign_candidates() from public, anon, authenticated;
grant execute on function public.email_campaign_candidates() to service_role;


-- ===== supabase/migrations/20261226000100_email_bounces.sql =====
-- Rebotes: cuando un correo rebota (la dirección no existe) o la persona lo marca como spam, Resend avisa
-- y la app deja de mandarle los correos de motivación (invitación, aliento y cumpleaños) a esa dirección.
-- Es lo mismo que darse de baja: la cuenta sigue igual y se puede volver a activar desde Perfil.
-- Solo agrega una función: no toca datos.
create or replace function public.email_suppress(p_email text)
returns boolean
language sql
security definer
set search_path = ''
as $$
  with u as (
    update public.email_preferences ep set motivational = false
    from auth.users au
    where au.id = ep.user_id and lower(au.email) = lower(trim(p_email)) and ep.motivational
    returning ep.user_id
  )
  select exists (select 1 from u);
$$;
revoke execute on function public.email_suppress(text) from public, anon, authenticated;
grant execute on function public.email_suppress(text) to service_role;


-- ===== supabase/seed/10_products.sql =====
-- Catálogo inicial de productos y precios (configuración, no datos de usuarios).
-- Los precios se administran desde /admin/productos; estos valores son solo el punto de partida.
-- Precio de lista: USD 20/mes y USD 180/año. Mercado Pago Argentina cobra el equivalente en pesos
-- (cotización en public.fx_rates).

insert into public.subscription_products (id, code, name, description, tier, billing_interval, features, sort_order)
values
  ('00000000-0000-4000-8000-000000000001', 'free', 'Free', 'Elegí cualquier plan y entrená gratis la primera semana.', 'free', null,
   array['Acceso a todos los planes: 5K, 10K, 21K y 42K', 'La primera semana del plan que elijas, día por día', 'Registro de entrenamientos y perfil del corredor', 'Para seguir entrenando después, te suscribís', 'Runnie, tu asistente: respuestas a tus dudas de entrenamiento y de la app'], 0),
  ('00000000-0000-4000-8000-000000000002', 'premium_monthly', 'Premium mensual', 'Acceso completo con facturación mensual.', 'premium', 'month',
   array['Planes publicados incluidos en la suscripción', 'Calendario de entrenamiento', 'Historial y estadísticas avanzadas', 'Hidratación y competencias'], 1),
  ('00000000-0000-4000-8000-000000000003', 'premium_yearly', 'Premium anual', 'Acceso completo con facturación anual.', 'premium', 'year',
   array['Todo lo incluido en Premium mensual', 'Un único pago anual'], 2)
on conflict (id) do nothing;

insert into public.product_prices (id, product_id, currency, amount_minor, provider, active)
values ('00000000-0000-4000-8000-000000000111', '00000000-0000-4000-8000-000000000002', 'ARS', 2500000, null, true),
       ('00000000-0000-4000-8000-000000000112', '00000000-0000-4000-8000-000000000003', 'ARS', 25000000, null, true)
on conflict (id) do nothing;


-- ===== supabase/seed/30_educational_content.sql =====
-- Contenido educativo inicial. Orientativo y general: NO reemplaza el consejo de un profesional.
-- reviewed_by queda en NULL hasta que un profesional lo revise (marca interna del panel; los usuarios no ven advertencias).

insert into public.educational_contents (id, slug, title, summary, body, category, is_premium, status, published_at)
values
(
  '00000000-0000-4000-8000-000000000201', 'hidratacion-basica', 'Hidratación: principios generales',
  'Por qué no existe una cantidad única de agua para todas las personas y qué señales tener en cuenta.',
  $md$Las necesidades de líquidos varían mucho entre personas. Dependen del tamaño corporal, la intensidad y duración del ejercicio, la temperatura, la humedad, la ropa y la tasa de sudoración de cada uno. Por eso RUNNER 360 no indica una cantidad universal.

**Algunas pautas generales:**

- Llegar al entrenamiento habiendo bebido con normalidad durante el día.
- En sesiones cortas y frescas, muchas personas no necesitan beber durante el ejercicio.
- En sesiones largas o con calor, planificá cómo vas a acceder a líquidos.
- Beber en exceso también puede ser riesgoso. Evitá forzarte a tomar grandes volúmenes.

**Consultá a un profesional** si entrenás con calor extremo, tenés una enfermedad, tomás medicación que afecte el balance de líquidos o tuviste síntomas como mareos, confusión, calambres intensos o dolor de cabeza persistente.

La app registra lo que vos cargás. No mide tu estado de hidratación.$md$,
  'hydration', false, 'published', now()
),
(
  '00000000-0000-4000-8000-000000000202', 'calor-y-sesiones-largas', 'Calor y sesiones largas',
  'Recaudos generales para entrenar con temperaturas altas.',
  $md$Con calor, el esfuerzo percibido sube a igual ritmo. Algunas medidas generales:

- Elegí horarios más frescos (temprano o al atardecer).
- Ajustá el ritmo por sensación de esfuerzo (RPE), no por el reloj.
- Usá ropa liviana y protección solar.
- En sesiones prolongadas, considerá bebidas con electrolitos según la indicación de tu profesional.

**Suspendé la actividad** ante mareos, confusión, náuseas, piel fría y húmeda o ausencia de sudor con calor intenso, y buscá asistencia.$md$,
  'hydration', false, 'published', now()
),
(
  '00000000-0000-4000-8000-000000000203', 'que-es-el-rpe', 'Qué es el RPE (esfuerzo percibido)',
  'Cómo usar la escala de 1 a 10 para regular la intensidad.',
  $md$El RPE (por sus siglas en inglés, *Rating of Perceived Exertion*) es una escala de 1 a 10 para describir cuán exigente sentís un esfuerzo.

- **1–2:** muy suave, podrías sostenerlo mucho tiempo.
- **3–4:** suave, podés conversar con frases completas.
- **5–6:** moderado, hablás con frases cortas.
- **7–8:** exigente, solo podés decir algunas palabras.
- **9–10:** máximo o casi máximo.

Los planes indican un rango de RPE objetivo. Si un día te sentís peor de lo habitual, priorizá el rango de esfuerzo antes que el ritmo.$md$,
  'training', false, 'published', now()
)
on conflict (id) do nothing;

-- Registro de lo instalado (lo usa scripts/db/migrate.mjs para aplicar solo lo nuevo).
create schema if not exists runner360_meta;
create table if not exists runner360_meta.schema_migrations (version text primary key, applied_at timestamptz not null default now());
insert into runner360_meta.schema_migrations (version) values
  ('20261002000100'),
  ('20261002000200'),
  ('20261002000300'),
  ('20261002000400'),
  ('20261002000500'),
  ('20261012000100'),
  ('20261013000100'),
  ('20261013000200'),
  ('20261014000100'),
  ('20261015000100'),
  ('20261017000100'),
  ('20261018000100'),
  ('20261018000200'),
  ('20261021000100'),
  ('20261025000100'),
  ('20261030000100'),
  ('20261109000100'),
  ('20261109000200'),
  ('20261109000300'),
  ('20261109000400'),
  ('20261110000100'),
  ('20261110000200'),
  ('20261110000300'),
  ('20261110000400'),
  ('20261111000100'),
  ('20261112000100'),
  ('20261113000100'),
  ('20261113000200'),
  ('20261114000100'),
  ('20261114000200'),
  ('20261114000300'),
  ('20261120000100'),
  ('20261123000100'),
  ('20261226000100'),
  ('seed:10_products.sql'),
  ('seed:30_educational_content.sql')
on conflict do nothing;
