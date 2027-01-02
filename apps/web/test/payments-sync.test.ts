import { describe, expect, it, vi } from "vitest";
import { paymentsToApply, syncSubscriptions } from "@/lib/payments/process";
import type { NormalizedPayment, NormalizedSubscriptionEvent, PaymentProvider } from "@/lib/payments/types";

vi.mock("@/lib/notifications/payments", () => ({ notifyPayment: vi.fn(async () => undefined) }));

const pay = (id: string, status: NormalizedPayment["status"], paidAt: string): NormalizedPayment => ({ providerPaymentId: id, status, amountMinor: 2500000, currency: "ARS", paidAt });

describe("Control diario de cobros: qué aplicar", () => {
  it("solo los cobros que faltan o que cambiaron de estado", () => {
    const recorded = new Map([["p1", "approved"], ["p2", "pending"]]);
    const out = paymentsToApply([pay("p1", "approved", "2026-11-01"), pay("p2", "approved", "2026-12-01"), pay("p3", "approved", "2027-01-01")], recorded);
    expect(out.map((p) => p.providerPaymentId)).toEqual(["p2", "p3"]);
  });
});

/** Cliente de base falso: registra lo que se escribe y devuelve datos fijos para cada tabla. */
function fakeAdmin(recorded: { provider_payment_id: string; status: string }[]) {
  const writes: { table: string; op: string; value: unknown }[] = [];
  const from = (table: string) => {
    let op = "select";
    const b: Record<string, unknown> = {};
    const chain = () => b;
    for (const m of ["select", "eq", "not", "or", "order", "limit", "in", "lt", "gt"]) b[m] = chain;
    b.update = (v: unknown) => ((op = "update"), writes.push({ table, op, value: v }), b);
    b.upsert = (v: unknown) => ((op = "upsert"), writes.push({ table, op, value: v }), b);
    b.insert = (v: unknown) => ((op = "insert"), writes.push({ table, op, value: v }), b);
    b.maybeSingle = async () => (table === "subscriptions" ? { data: { id: "s1", user_id: "u1", status: "active", grace_until: null } } : { data: null });
    b.single = async () => ({ data: { id: "s1", user_id: "u1" }, error: null });
    b.then = (resolve: (v: unknown) => unknown) => {
      if (op !== "select") return Promise.resolve({ error: null }).then(resolve);
      if (table === "subscriptions") return Promise.resolve({ data: [{ id: "s1", provider_subscription_id: "pre-1", status: "active", created_at: "2026-10-30" }], error: null }).then(resolve);
      if (table === "subscription_payments") return Promise.resolve({ data: recorded, error: null }).then(resolve);
      return Promise.resolve({ data: [], error: null }).then(resolve);
    };
    return b;
  };
  return { admin: { from, rpc: async () => ({ data: null, error: null }) }, writes };
}

const statusEvent: NormalizedSubscriptionEvent = {
  providerEventId: "sync:pre-1", eventType: "daily_sync", providerSubscriptionId: "pre-1", userId: "u1", productCode: "premium_monthly",
  status: "active", currentPeriodStart: "2026-10-30T00:00:00Z", currentPeriodEnd: "2027-01-30T00:00:00Z", cancelAtPeriodEnd: null,
};

function provider(payments: NormalizedPayment[]): PaymentProvider {
  return {
    id: "mercadopago", label: "Mercado Pago", isConfigured: () => true,
    createCheckout: async () => ({ url: "" }), verifyWebhook: () => true, parseWebhook: async () => null, cancelAtPeriodEnd: async () => undefined,
    snapshot: async () => ({ status: statusEvent, payments }),
  };
}

describe("Control diario de cobros con el proveedor", () => {
  it("registra los cobros que no llegaron por webhook y actualiza la próxima fecha de cobro", async () => {
    const { admin, writes } = fakeAdmin([{ provider_payment_id: "p1", status: "approved" }]);
    const r = await syncSubscriptions(admin as never, provider([pay("p1", "approved", "2026-10-30T12:00:00Z"), pay("p2", "approved", "2026-11-30T12:00:00Z"), pay("p3", "approved", "2026-12-30T12:00:00Z")]));
    expect(r).toEqual({ checked: 1, newPayments: 2, updated: 0, errors: 0 });
    const saved = writes.filter((w) => w.table === "subscription_payments" && w.op === "upsert").map((w) => (w.value as { provider_payment_id: string }).provider_payment_id);
    expect(saved).toEqual(["p2", "p3"]);
    const lastUpdate = writes.filter((w) => w.table === "subscriptions" && w.op === "update").at(-1)!.value as { current_period_end: string; status: string };
    expect(lastUpdate.current_period_end).toBe("2027-01-30T00:00:00Z");
  });
  it("si ya está todo registrado, no agrega cobros (idempotente)", async () => {
    const { admin, writes } = fakeAdmin([{ provider_payment_id: "p1", status: "approved" }]);
    const r = await syncSubscriptions(admin as never, provider([pay("p1", "approved", "2026-10-30T12:00:00Z")]));
    expect(r.newPayments).toBe(0);
    expect(writes.filter((w) => w.table === "subscription_payments")).toHaveLength(0);
  });
  it("sin credenciales del proveedor, no hace nada", async () => {
    const { admin } = fakeAdmin([]);
    const p = { ...provider([]), isConfigured: () => false };
    expect(await syncSubscriptions(admin as never, p)).toEqual({ checked: 0, newPayments: 0, updated: 0, errors: 0 });
  });
});
