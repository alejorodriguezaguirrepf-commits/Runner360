import { NextRequest } from "next/server";
import { beforeEach, describe, expect, it, vi } from "vitest";

const checkout = vi.fn();
const user = { current: { userId: "u1", email: "ana@x.com" } as { userId: string; email: string } | null };

vi.mock("@/lib/supabase/admin", () => ({
  createAdminClient: () => ({
    from: () => ({ select: () => ({ eq: () => ({ eq: () => ({ maybeSingle: async () => ({ data: { id: "prod-1" } }) }) }) }) }),
  }),
}));
vi.mock("@/lib/payments/checkout", () => ({ createCheckoutUrl: (...a: unknown[]) => checkout(...a), siteBase: () => "https://runner360.ar" }));
vi.mock("@/lib/payments/email-pay", async (orig) => ({ ...(await orig<typeof import("@/lib/payments/email-pay")>()), payUserFromToken: async () => user.current }));

const TOKEN = "1b400324-4ff0-4db9-97c7-3a6ff2f71784";
async function hit(plan = "mensual", ip = `10.0.0.${Math.floor(Math.random() * 250)}`) {
  const { GET } = await import("@/app/(marketing)/pagar/[token]/ir/route");
  const req = new NextRequest(`https://runner360.ar/pagar/${TOKEN}/ir?plan=${plan}`, { headers: { "x-forwarded-for": ip } });
  return GET(req, { params: Promise.resolve({ token: TOKEN }) });
}

describe("Link de pago del correo", () => {
  beforeEach(() => {
    checkout.mockReset();
    user.current = { userId: "u1", email: "ana@x.com" };
  });
  it("con un código válido, redirige directo a Mercado Pago (link común, sin formularios)", async () => {
    checkout.mockResolvedValue({ url: "https://www.mercadopago.com.ar/subscriptions/checkout?preapproval_id=abc" });
    const res = await hit("mensual");
    expect(res.status).toBe(303);
    expect(res.headers.get("location")).toBe("https://www.mercadopago.com.ar/subscriptions/checkout?preapproval_id=abc");
    expect(checkout).toHaveBeenCalledWith(expect.anything(), expect.objectContaining({ userId: "u1", email: "ana@x.com", provider: "mercadopago", successUrl: `https://runner360.ar/pagar/${TOKEN}/listo` }));
  });
  it("si ya tiene suscripción, vuelve a la página con el aviso (no un error suelto)", async () => {
    checkout.mockResolvedValue({ error: "Ya tenés una suscripción activa." });
    const res = await hit("mensual");
    expect(res.headers.get("location")).toContain(`/pagar/${TOKEN}?plan=mensual&error=premium`);
  });
  it("si Mercado Pago no responde, vuelve con el aviso para probar de nuevo", async () => {
    checkout.mockResolvedValue({ error: "No pudimos iniciar el pago. Probá más tarde." });
    const res = await hit("anual");
    expect(res.headers.get("location")).toContain("plan=anual&error=checkout");
  });
  it("con un código que no existe, avisa que el link no es válido", async () => {
    user.current = null;
    const res = await hit("mensual");
    expect(res.headers.get("location")).toContain("error=invalid");
    expect(checkout).not.toHaveBeenCalled();
  });
});
