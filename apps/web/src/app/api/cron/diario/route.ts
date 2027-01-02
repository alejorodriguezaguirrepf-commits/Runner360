import { todayIn } from "@runner360/shared";
import { NextResponse, type NextRequest } from "next/server";
import { isCronAuthorized } from "@/lib/cron-auth";
import { serverEnv } from "@/lib/env.server";
import { refreshRate } from "@/lib/fx/rates";
import { runEmailCampaigns } from "@/lib/notifications/campaigns";
import { expireGracePeriods } from "@/lib/notifications/payments";
import { syncSubscriptions } from "@/lib/payments/process";
import { getProvider } from "@/lib/payments/registry";
import { createAdminClient } from "@/lib/supabase/admin";

/**
 * Tarea diaria (Vercel Cron, ver vercel.json): controla con Mercado Pago los cobros de cada suscripción
 * (respaldo por si se perdió un webhook), actualiza la cotización del dólar y corta el acceso
 * de las suscripciones con un débito rechazado cuya gracia (5 días) venció sin cobro. Además manda los
 * correos de motivación (invitación semanal y aliento cada 15 días).
 * Vercel manda "Authorization: Bearer $CRON_SECRET"; sin ese secreto configurado no corre.
 */
export const dynamic = "force-dynamic";
export const maxDuration = 60;

export async function GET(request: NextRequest) {
  if (!serverEnv.cronSecret) return NextResponse.json({ error: "Tarea programada pendiente de configuración" }, { status: 503 });
  if (!isCronAuthorized(request.headers.get("authorization"), serverEnv.cronSecret)) return NextResponse.json({ error: "No autorizado" }, { status: 401 });
  const quote = await refreshRate();
  const admin = createAdminClient();
  // Primero el control de cobros: un débito que sí entró evita cortarle el acceso a quien pagó.
  const mp = getProvider("mercadopago");
  const payments = admin && mp ? await syncSubscriptions(admin, mp) : null;
  const graceEnded = admin ? await expireGracePeriods(admin) : null;
  const emails = admin ? await runEmailCampaigns(admin, todayIn("America/Argentina/Buenos_Aires")) : null;
  return NextResponse.json({ fx: quote ? { ok: true, source: quote.source, rateType: quote.rateType, quotedAt: quote.quotedAt } : { ok: false }, payments, graceEnded, emails });
}
