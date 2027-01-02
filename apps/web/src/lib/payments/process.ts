import "server-only";
import type { SupabaseClient } from "@supabase/supabase-js";
import { logError } from "@/lib/log";
import { notifyPayment } from "@/lib/notifications/payments";
import { graceEnd } from "@/lib/notifications/payment-texts";
import { prepaidPeriod } from "./annual";
import type { NormalizedPayment, NormalizedSubscriptionEvent, PaymentProvider, WebhookInput } from "./types";

export type WebhookOutcome =
  | { status: 200; body: { received: true; duplicate?: boolean; ignored?: boolean } }
  | { status: 400 | 401 | 500 | 503; body: { error: string } };

/**
 * Procesa un webhook de pago de forma idempotente:
 *  1. Verifica la firma (si falla: 401, no se procesa).
 *  2. Registra el evento en payment_events con clave única (provider, provider_event_id).
 *     Si ya existía, responde 200 sin reprocesar.
 *  3. Aplica el cambio de estado sobre subscriptions con service_role.
 *  4. Si el evento trae un débito automático, lo registra en subscription_payments (cada débito
 *     aprobado libera un mes del plan en curso; ver enrollment_open_weeks en la base).
 *  5. Débito rechazado: la suscripción pasa a past_due con 5 días de gracia (Mercado Pago
 *     reintenta el cobro); uno aprobado la regulariza. Avisa al admin y al usuario (sin duplicados).
 */
export async function processWebhook(provider: PaymentProvider, input: WebhookInput, admin: SupabaseClient | null): Promise<WebhookOutcome> {
  if (!provider.isConfigured() || !admin) return { status: 503, body: { error: "Integración de pagos pendiente de configuración" } };
  if (!provider.verifyWebhook(input)) return { status: 401, body: { error: "Firma inválida" } };

  let event: NormalizedSubscriptionEvent | null;
  try {
    event = await provider.parseWebhook(input);
  } catch (e) {
    logError(`webhook:${provider.id}:parse`, e);
    return { status: 500, body: { error: "No se pudo interpretar el evento" } };
  }
  if (!event) return { status: 400, body: { error: "Evento inválido" } };

  let payload: unknown;
  try {
    payload = JSON.parse(input.rawBody);
  } catch {
    payload = {};
  }
  const { data: inserted, error: insertError } = await admin
    .from("payment_events")
    .upsert(
      { provider: provider.id, provider_event_id: event.providerEventId, event_type: event.eventType, signature_valid: true, payload },
      { onConflict: "provider,provider_event_id", ignoreDuplicates: true },
    )
    .select("id");
  if (insertError) {
    logError(`webhook:${provider.id}:store`, insertError);
    return { status: 500, body: { error: "No se pudo registrar el evento" } };
  }
  if (!inserted || inserted.length === 0) return { status: 200, body: { received: true, duplicate: true } };
  const eventRowId = (inserted[0] as { id: string }).id;

  if (!event.providerSubscriptionId || !event.status) {
    await admin.from("payment_events").update({ processed_at: new Date().toISOString() }).eq("id", eventRowId);
    return { status: 200, body: { received: true, ignored: true } };
  }

  try {
    await applyEvent(admin, provider.id, event);
    await admin.from("payment_events").update({ processed_at: new Date().toISOString() }).eq("id", eventRowId);
  } catch (e) {
    logError(`webhook:${provider.id}:apply`, e);
    await admin.from("payment_events").update({ processing_error: e instanceof Error ? e.message : "error" }).eq("id", eventRowId);
    // 200 para que el proveedor no reintente indefinidamente; queda visible en administración.
  }
  return { status: 200, body: { received: true } };
}

/** Aplica el evento (webhook o vuelta del checkout), registra el pago y avisa (sin duplicados). */
async function applyEvent(admin: SupabaseClient, provider: string, event: NormalizedSubscriptionEvent): Promise<void> {
  const applied: Applied = event.prepaid ? { sub: await applyPrepaidEvent(admin, provider, event), recovered: false, graceUntil: null } : await applySubscriptionEvent(admin, provider, event);
  if (applied.sub && event.payment) {
    await recordPayment(admin, provider, applied.sub, event.payment);
    await notifyPayment(admin, provider, applied.sub, event.payment, { recovered: applied.recovered, graceUntil: applied.graceUntil });
  }
}

export type ReturnOutcome = "active" | "pending" | "ignored";

/**
 * Vuelta del checkout: consulta al proveedor el estado real de la operación y lo aplica igual que el
 * webhook, sin esperarlo (el webhook sigue haciendo falta para las renovaciones). Solo se aplica si la
 * operación pertenece a quien vuelve (external_reference); los parámetros de la URL no se creen.
 * Idempotente: repetirlo o que llegue también el webhook no duplica nada.
 */
export async function confirmCheckoutReturn(provider: PaymentProvider | null, params: URLSearchParams, userId: string, admin: SupabaseClient | null): Promise<ReturnOutcome> {
  if (!provider?.eventFromReturn || !provider.isConfigured() || !admin) return "ignored";
  try {
    const event = await provider.eventFromReturn(params);
    if (!event || event.userId !== userId || !event.providerSubscriptionId || !event.status) return "ignored";
    await applyEvent(admin, provider.id, event);
    return event.status === "active" ? "active" : "pending";
  } catch (e) {
    logError(`checkout-return:${provider.id}`, e);
    return "ignored";
  }
}

type SubscriptionRef = { id: string; user_id: string };
type Applied = { sub: SubscriptionRef | null; recovered: boolean; graceUntil: string | null };

/**
 * Estado de una suscripción mensual según el débito del evento (pura, testeable):
 *  - rechazado: past_due con gracia (se conserva la gracia ya abierta para no extenderla con cada reintento);
 *  - aprobado: activa, sin gracia (si venía con problemas, se regulariza);
 *  - sin débito: un aviso de "autorizada" no saca de past_due ni de expired (eso lo decide un débito aprobado).
 */
export function debitStatus(
  existing: { status: string; grace_until: string | null } | null,
  eventStatus: string | null,
  payment: { status: string } | null | undefined,
  now = new Date(),
): { status?: string; graceUntil?: string | null; recovered: boolean } {
  const troubled = existing?.status === "past_due" || existing?.status === "expired";
  if (payment?.status === "rejected" && eventStatus !== "cancelled") {
    const open = existing?.status === "past_due" && existing.grace_until && new Date(existing.grace_until) > now;
    return { status: "past_due", graceUntil: open ? existing.grace_until : graceEnd(now).toISOString(), recovered: false };
  }
  if (payment?.status === "approved" && eventStatus !== "cancelled") return { status: "active", graceUntil: null, recovered: troubled };
  if (troubled && eventStatus === "active") return { recovered: false };
  return { status: eventStatus ?? undefined, recovered: false };
}

async function applySubscriptionEvent(admin: SupabaseClient, provider: string, event: NormalizedSubscriptionEvent): Promise<Applied> {
  const { data: existing } = await admin
    .from("subscriptions")
    .select("id, user_id, status, grace_until")
    .eq("provider", provider)
    .eq("provider_subscription_id", event.providerSubscriptionId)
    .maybeSingle<SubscriptionRef & { status: string; grace_until: string | null }>();

  const debit = debitStatus(existing ?? null, event.status, event.payment);
  const changes: Record<string, unknown> = {};
  if (debit.status) changes.status = debit.status;
  if (debit.graceUntil !== undefined) changes.grace_until = debit.graceUntil;
  if (event.currentPeriodStart) changes.current_period_start = event.currentPeriodStart;
  if (event.currentPeriodEnd) changes.current_period_end = event.currentPeriodEnd;
  if (event.cancelAtPeriodEnd !== null) changes.cancel_at_period_end = event.cancelAtPeriodEnd;
  if (event.status === "cancelled") changes.cancelled_at = new Date().toISOString();
  if (debit.status === "active") changes.started_at = event.currentPeriodStart ?? new Date().toISOString();
  const result = (sub: SubscriptionRef): Applied => ({ sub, recovered: debit.recovered, graceUntil: (changes.grace_until as string | null | undefined) ?? existing?.grace_until ?? null });

  if (existing) {
    const { error } = await admin.from("subscriptions").update(changes).eq("id", existing.id);
    if (error) throw new Error(error.message);
    return result({ id: existing.id, user_id: existing.user_id });
  }
  if (!event.userId || !event.productCode) throw new Error("Evento sin referencia de usuario o producto");
  const { data: product } = await admin.from("subscription_products").select("id").eq("code", event.productCode).maybeSingle<{ id: string }>();
  if (!product) throw new Error("Producto desconocido");
  const { data: created, error } = await admin
    .from("subscriptions")
    .insert({
      user_id: event.userId,
      product_id: product.id,
      provider,
      provider_subscription_id: event.providerSubscriptionId,
      ...changes,
    })
    .select("id, user_id")
    .single<SubscriptionRef>();
  if (error || !created) throw new Error(error?.message ?? "No se pudo crear la suscripción");
  return result(created);
}

type PrepaidRow = SubscriptionRef & { status: string; current_period_start: string | null; current_period_end: string | null };

/**
 * Pago único del plan anual (un registro de suscripción por pago, sin renovación automática).
 * Al aprobarse: 12 meses desde el pago, o desde que termina el anual vigente (renovación anticipada).
 * Devolución o contracargo: el acceso termina en ese momento. Solo productos anuales.
 */
async function applyPrepaidEvent(admin: SupabaseClient, provider: string, event: NormalizedSubscriptionEvent): Promise<SubscriptionRef | null> {
  if (!event.userId || !event.productCode) throw new Error("Pago sin referencia de usuario o producto");
  const { data: product } = await admin
    .from("subscription_products")
    .select("id, billing_interval")
    .eq("code", event.productCode)
    .maybeSingle<{ id: string; billing_interval: string | null }>();
  if (!product) throw new Error("Producto desconocido");
  if (product.billing_interval !== "year") return null;

  const { data: existing } = await admin
    .from("subscriptions")
    .select("id, user_id, status, current_period_start, current_period_end")
    .eq("provider", provider)
    .eq("provider_subscription_id", event.providerSubscriptionId)
    .maybeSingle<PrepaidRow>();
  const now = new Date();
  const changes: Record<string, unknown> = { status: event.status, cancel_at_period_end: true };

  if (event.status === "active" && !existing?.current_period_end) {
    const { data: others } = await admin
      .from("subscriptions")
      .select("current_period_end, subscription_products!inner(billing_interval)")
      .eq("user_id", event.userId)
      .eq("subscription_products.billing_interval", "year")
      .in("status", ["active", "cancelled"])
      .gt("current_period_end", now.toISOString())
      .neq("provider_subscription_id", event.providerSubscriptionId ?? "");
    const ends = ((others ?? []) as { current_period_end: string }[]).map((o) => new Date(o.current_period_end));
    const paidAt = event.payment ? new Date(event.payment.paidAt) : now;
    const { start, end } = prepaidPeriod(paidAt, ends.length ? new Date(Math.max(...ends.map((d) => d.getTime()))) : null);
    Object.assign(changes, { started_at: paidAt.toISOString(), current_period_start: start.toISOString(), current_period_end: end.toISOString() });
  }
  if (event.status === "cancelled") {
    const start = existing?.current_period_start ? new Date(existing.current_period_start) : null;
    Object.assign(changes, {
      cancelled_at: now.toISOString(),
      current_period_start: new Date(Math.min(start?.getTime() ?? now.getTime(), now.getTime() - 1000)).toISOString(),
      current_period_end: now.toISOString(),
    });
  }

  if (existing) {
    // Un pago ya aprobado no vuelve a "pendiente" por un aviso que llega tarde.
    if (existing.status === "active" && event.status === "pending") return existing;
    const { error } = await admin.from("subscriptions").update(changes).eq("id", existing.id);
    if (error) throw new Error(error.message);
    return existing;
  }
  const { data: created, error } = await admin
    .from("subscriptions")
    .insert({ user_id: event.userId, product_id: product.id, provider, provider_subscription_id: event.providerSubscriptionId, ...changes })
    .select("id, user_id")
    .single<SubscriptionRef>();
  if (error || !created) throw new Error(error?.message ?? "No se pudo registrar el plan anual");
  return created;
}

/** Idempotente por (provider, provider_payment_id): un débito que cambia de estado se actualiza. */
async function recordPayment(admin: SupabaseClient, provider: string, subscription: SubscriptionRef, payment: NormalizedPayment): Promise<void> {
  const { error } = await admin.from("subscription_payments").upsert(
    {
      user_id: subscription.user_id,
      subscription_id: subscription.id,
      provider,
      provider_payment_id: payment.providerPaymentId,
      status: payment.status,
      amount_minor: payment.amountMinor,
      currency: payment.currency,
      paid_at: payment.paidAt,
      failure_code: payment.status === "rejected" ? (payment.failureCode ?? null) : null,
    },
    { onConflict: "provider,provider_payment_id" },
  );
  if (error) throw new Error(error.message);
}

/**
 * Cobros que el control diario tiene que aplicar: los que la app no tiene registrados, o que cambiaron
 * de estado (p. ej. pendiente → aprobado). Pura: se prueba en test/payments-sync.test.ts.
 */
export function paymentsToApply(payments: NormalizedPayment[], recorded: Map<string, string>): NormalizedPayment[] {
  return payments.filter((p) => recorded.get(p.providerPaymentId) !== p.status);
}

export type SyncResult = { checked: number; newPayments: number; updated: number; errors: number };

/**
 * Control diario (respaldo de los webhooks): para cada suscripción mensual que puede estar cobrando, le
 * pregunta al proveedor su estado y sus cobros, registra los que falten (del más viejo al más nuevo) y
 * actualiza estado y período. Idempotente: si los webhooks ya llegaron, no cambia nada.
 */
export async function syncSubscriptions(admin: SupabaseClient, provider: PaymentProvider, now = new Date(), limit = 40): Promise<SyncResult> {
  const result: SyncResult = { checked: 0, newPayments: 0, updated: 0, errors: 0 };
  if (!provider.snapshot || !provider.isConfigured()) return result;
  const recent = new Date(now.getTime() - 7 * 86_400_000).toISOString();
  const { data, error } = await admin
    .from("subscriptions")
    .select("id, provider_subscription_id, status, created_at")
    .eq("provider", provider.id)
    .not("provider_subscription_id", "is", null)
    .not("provider_subscription_id", "like", "payment:%")
    .or(`status.in.(active,past_due,trialing),and(status.eq.pending,created_at.gt.${recent})`)
    .order("created_at", { ascending: true })
    .limit(limit);
  if (error) {
    logError(`sync:${provider.id}:list`, { code: error.code });
    return { ...result, errors: 1 };
  }
  for (const sub of (data ?? []) as { id: string; provider_subscription_id: string }[]) {
    result.checked++;
    try {
      const snap = await provider.snapshot(sub.provider_subscription_id);
      if (!snap) continue;
      const { data: rows } = await admin.from("subscription_payments").select("provider_payment_id, status").eq("subscription_id", sub.id);
      const recorded = new Map(((rows ?? []) as { provider_payment_id: string; status: string }[]).map((r) => [r.provider_payment_id, r.status]));
      const missing = paymentsToApply(snap.payments, recorded);
      for (const payment of missing) {
        await applyEvent(admin, provider.id, { ...snap.status, providerEventId: `sync:${sub.provider_subscription_id}:${payment.providerPaymentId}`, payment });
        if (recorded.has(payment.providerPaymentId)) result.updated++;
        else result.newPayments++;
      }
      // Al final, estado y próxima fecha de cobro tal como están hoy en el proveedor.
      await applyEvent(admin, provider.id, { ...snap.status, payment: null });
    } catch (e) {
      result.errors++;
      logError(`sync:${provider.id}`, e);
    }
  }
  return result;
}
