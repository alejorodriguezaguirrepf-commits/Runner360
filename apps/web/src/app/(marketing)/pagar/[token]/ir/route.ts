import { NextResponse, type NextRequest } from "next/server";
import { logError } from "@/lib/log";
import { createCheckoutUrl, siteBase } from "@/lib/payments/checkout";
import { checkoutErrorCode, EMAIL_PLANS, isEmailPlan, payUserFromToken } from "@/lib/payments/email-pay";
import { rateLimit } from "@/lib/rate-limit";
import { createAdminClient } from "@/lib/supabase/admin";

export const dynamic = "force-dynamic";

/**
 * Link de pago de los correos: arma el pago en Mercado Pago y redirige ahí (un link común, sin
 * formularios ni JavaScript, para que funcione en cualquier programa de correo). Si no se puede,
 * vuelve a la página del link con el motivo.
 */
export async function GET(request: NextRequest, { params }: { params: Promise<{ token: string }> }) {
  const { token } = await params;
  const raw = request.nextUrl.searchParams.get("plan");
  const plan = isEmailPlan(raw) ? raw : "mensual";
  const back = (code: string) => NextResponse.redirect(new URL(`/pagar/${encodeURIComponent(token)}?plan=${plan}&error=${code}`, request.url), 303);
  const ip = request.headers.get("x-forwarded-for")?.split(",")[0]?.trim() ?? "sin-ip";
  if (!rateLimit(`email-pay:${ip}`, 10, 60_000).ok || !rateLimit(`email-pay-token:${token}`, 6, 60_000).ok) return back("busy");
  const admin = createAdminClient();
  if (!admin) return back("config");
  const who = await payUserFromToken(admin, token);
  if (!who) return back("invalid");
  const { data: product } = await admin.from("subscription_products").select("id").eq("code", EMAIL_PLANS[plan]).eq("active", true).maybeSingle<{ id: string }>();
  if (!product) return back("price");
  const base = siteBase();
  const result = await createCheckoutUrl(admin, {
    userId: who.userId,
    email: who.email,
    productId: product.id,
    provider: "mercadopago",
    successUrl: `${base}/pagar/${token}/listo`,
    cancelUrl: `${base}/pagar/${token}/listo?cancelado=1`,
  });
  if ("error" in result) {
    const code = checkoutErrorCode(result.error);
    if (code === "checkout" || code === "config") logError("email-pay", { code, message: result.error });
    return back(code);
  }
  return NextResponse.redirect(result.url, 303);
}
