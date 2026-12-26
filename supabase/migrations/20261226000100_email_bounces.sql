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
