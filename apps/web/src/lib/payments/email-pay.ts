import "server-only";
import type { SupabaseClient } from "@supabase/supabase-js";

/** Planes que se pueden pagar desde el correo ("?plan=mensual" o "?plan=anual"). */
export const EMAIL_PLANS = { mensual: "premium_monthly", anual: "premium_yearly" } as const;
export type EmailPlan = keyof typeof EMAIL_PLANS;
export const isEmailPlan = (p: unknown): p is EmailPlan => p === "mensual" || p === "anual";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** Persona a la que pertenece un código de pago de los correos (null si no existe). */
export async function payUserFromToken(admin: SupabaseClient, token: string): Promise<{ userId: string; email: string } | null> {
  if (!UUID.test(token)) return null;
  const { data } = await admin.from("email_preferences").select("user_id").eq("pay_token", token).maybeSingle<{ user_id: string }>();
  if (!data) return null;
  const { data: u } = await admin.auth.admin.getUserById(data.user_id);
  return u.user?.email ? { userId: data.user_id, email: u.user.email } : null;
}

/** Motivos por los que no se pudo abrir el pago (códigos para la URL: nunca texto libre). */
export const PAY_ERRORS = {
  premium: "Tu cuenta ya tiene una suscripción activa: no necesitás pagar de nuevo. Entrá a la app para entrenar.",
  annual_switch: "Para pasar al plan anual, primero cancelá la renovación mensual desde la app y esperá a que termine el mes pago.",
  invalid: "Este link de pago no es válido. Entrá a la app para suscribirte.",
  config: "Los pagos no están disponibles en este momento. Probá de nuevo en un rato.",
  price: "Ese plan no está disponible en este momento.",
  busy: "Probaste muchas veces seguidas. Esperá un minuto y volvé a tocar el botón.",
  checkout: "Mercado Pago no respondió. Probá de nuevo en unos minutos.",
} as const;
export type PayError = keyof typeof PAY_ERRORS;
export const isPayError = (c: unknown): c is PayError => typeof c === "string" && c in PAY_ERRORS;

/** Código del motivo a partir del mensaje de createCheckoutUrl. */
export function checkoutErrorCode(message: string): PayError {
  if (/ya tenés una suscripción activa/i.test(message)) return "premium";
  if (/pasar al anual/i.test(message)) return "annual_switch";
  if (/pendiente de configuración/i.test(message)) return "config";
  if (/precio/i.test(message)) return "price";
  return "checkout";
}
