import type { Metadata } from "next";
import Link from "next/link";
import { Card } from "@/components/ui/primitives";
import { getPricedProducts } from "@/lib/data/pricing";
import { EMAIL_PLANS, isEmailPlan, isPayError, PAY_ERRORS, payUserFromToken } from "@/lib/payments/email-pay";
import { createAdminClient } from "@/lib/supabase/admin";
import { AutoGo } from "./auto-go";

export const metadata: Metadata = { title: "Pagar la suscripción", robots: { index: false, follow: false } };
export const dynamic = "force-dynamic";

/**
 * Link de pago de los correos: muestra el plan elegido y pasa solo a Mercado Pago (sin iniciar sesión).
 * El botón es un link común a /pagar/[código]/ir, que arma el pago y redirige; así funciona en
 * cualquier programa de correo. El pago no se arma con un simple vistazo del programa de correo.
 */
export default async function PayFromEmailPage({ params, searchParams }: { params: Promise<{ token: string }>; searchParams: Promise<{ plan?: string; error?: string }> }) {
  const { token } = await params;
  const { plan: raw, error } = await searchParams;
  const plan = isEmailPlan(raw) ? raw : "mensual";
  const admin = createAdminClient();
  const [products, who] = await Promise.all([getPricedProducts(admin), admin ? payUserFromToken(admin, token) : Promise.resolve(null)]);
  const product = products?.find((p) => p.code === EMAIL_PLANS[plan]) ?? null;
  const other = plan === "mensual" ? "anual" : "mensual";
  const price = product?.priceLabel ?? null;

  // Antes de mandar a pagar: ¿el link es válido? ¿ya tiene acceso pago?
  let problem: string | null = isPayError(error) ? PAY_ERRORS[error] : null;
  if (!problem && !who) problem = PAY_ERRORS.invalid;
  if (!problem && who && admin) {
    const [{ data: premium }, { data: annualUntil }] = await Promise.all([
      admin.rpc("has_premium", { p_user: who.userId }),
      admin.rpc("annual_access_until", { p_user: who.userId }),
    ]);
    // Mismas reglas que al pagar: con acceso pago no se compra otra mensual; al anual se pasa desde la mensual cancelada.
    if (premium === true && plan === "mensual") problem = PAY_ERRORS.premium;
    else if (premium === true && plan === "anual" && !annualUntil) problem = PAY_ERRORS.annual_switch;
  }
  const go = `/pagar/${encodeURIComponent(token)}/ir?plan=${plan}`;

  return (
    <section className="mx-auto max-w-lg px-4 py-16">
      <Card>
        <p className="text-sm font-semibold uppercase tracking-wide text-muted">Suscripción a RUNNER 360</p>
        <h1 className="mt-1 text-2xl font-extrabold">{plan === "mensual" ? "Plan mensual" : "Plan anual"}</h1>
        {price ? (
          <p className="tabular mt-2 text-3xl font-extrabold">
            {price}
            <span className="text-base font-medium text-muted"> {plan === "mensual" ? "/ mes" : "/ año"}</span>
          </p>
        ) : null}
        <p className="mt-2 text-sm text-muted">
          {plan === "mensual"
            ? "Débito automático por Mercado Pago. Cada mes pago libera el mes siguiente de tu plan. Cancelás cuando quieras."
            : "Un solo pago por Mercado Pago: 12 meses con tu plan completo desde el primer día, sin renovación automática."}
        </p>
        {problem ? (
          <div role="alert" className="mt-5 rounded-xl border border-warning/40 bg-warning-bg p-3 text-sm text-ink">
            {problem}
            <div className="mt-3 flex flex-wrap gap-3">
              {error && error !== "premium" && error !== "invalid" ? (
                <a href={go} className="inline-flex min-h-11 items-center rounded-xl bg-primary px-4 font-semibold text-on-primary">Probar de nuevo</a>
              ) : null}
              <Link href="/inicio" className="inline-flex min-h-11 items-center rounded-xl border border-line px-4 font-semibold text-ink">Ir a la app</Link>
            </div>
          </div>
        ) : (
          <div className="mt-5 space-y-2">
            <a href={go} className="inline-flex min-h-12 w-full items-center justify-center rounded-xl bg-primary px-5 text-base font-bold text-on-primary sm:w-auto">
              {`Pagar ${price ?? ""} con Mercado Pago`.replace("  ", " ")}
            </a>
            <p className="text-xs text-muted">Te llevamos a Mercado Pago…</p>
            <AutoGo href={go} />
          </div>
        )}
        <p className="mt-4 text-sm">
          <Link href={`/pagar/${encodeURIComponent(token)}?plan=${other}`} className="font-semibold text-primary-ink underline">
            Prefiero el plan {other}
          </Link>
        </p>
        <p className="mt-6 text-xs text-muted">
          ¿Ya tenés tu cuenta abierta?{" "}
          <Link href="/ingresar" className="underline">Iniciá sesión</Link> y suscribite desde la app.
        </p>
      </Card>
    </section>
  );
}
