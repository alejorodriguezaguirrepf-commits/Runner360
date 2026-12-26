import { NextResponse, type NextRequest } from "next/server";
import { readEnv } from "@/lib/env";
import { logError } from "@/lib/log";
import { addressesToSuppress, verifyResendSignature } from "@/lib/notifications/resend-webhook";
import { createAdminClient } from "@/lib/supabase/admin";

export const dynamic = "force-dynamic";

/**
 * Avisos de Resend: si un correo rebota (la dirección no existe) o lo marcan como spam, se deja de
 * mandar los correos de motivación a esa dirección. Solo con la firma válida (RESEND_WEBHOOK_SECRET).
 */
export async function POST(request: NextRequest) {
  const secret = readEnv("RESEND_WEBHOOK_SECRET");
  if (!secret) return NextResponse.json({ error: "Pendiente de configuración" }, { status: 503 });
  const body = await request.text();
  const ok = verifyResendSignature({
    secret,
    id: request.headers.get("svix-id"),
    timestamp: request.headers.get("svix-timestamp"),
    signature: request.headers.get("svix-signature"),
    body,
  });
  if (!ok) return NextResponse.json({ error: "Firma inválida" }, { status: 401 });
  let event: unknown;
  try {
    event = JSON.parse(body);
  } catch {
    return NextResponse.json({ error: "Aviso inválido" }, { status: 400 });
  }
  const emails = addressesToSuppress(event as Parameters<typeof addressesToSuppress>[0]);
  if (!emails.length) return NextResponse.json({ ok: true, suppressed: 0 });
  const admin = createAdminClient();
  if (!admin) return NextResponse.json({ error: "Pendiente de configuración" }, { status: 503 });
  let suppressed = 0;
  for (const email of emails) {
    const { data, error } = await admin.rpc("email_suppress", { p_email: email });
    if (error) {
      logError("resend-webhook", { code: error.code });
      return NextResponse.json({ error: "No se pudo guardar" }, { status: 500 });
    }
    if (data === true) suppressed++;
  }
  return NextResponse.json({ ok: true, suppressed });
}
