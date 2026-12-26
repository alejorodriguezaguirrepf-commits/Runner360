import { createHmac, timingSafeEqual } from "node:crypto";

/**
 * Avisos de Resend (firmados con Svix): verificación de la firma y qué direcciones dejar de escribir.
 * Funciones puras: test/resend-webhook.test.ts.
 */

/** Verifica la firma Svix ("svix-id", "svix-timestamp", "svix-signature") con el secreto "whsec_…". */
export function verifyResendSignature(input: { secret: string; id: string | null; timestamp: string | null; signature: string | null; body: string; now?: number }): boolean {
  const { secret, id, timestamp, signature, body } = input;
  if (!secret.startsWith("whsec_") || !id || !timestamp || !signature) return false;
  const ts = Number(timestamp);
  const now = Math.floor((input.now ?? Date.now()) / 1000);
  if (!Number.isFinite(ts) || Math.abs(now - ts) > 5 * 60) return false;
  const key = Buffer.from(secret.slice("whsec_".length), "base64");
  const expected = createHmac("sha256", key).update(`${id}.${timestamp}.${body}`).digest();
  return signature.split(" ").some((part) => {
    const [version, sig] = part.split(",");
    if (version !== "v1" || !sig) return false;
    const got = Buffer.from(sig, "base64");
    return got.length === expected.length && timingSafeEqual(got, expected);
  });
}

type ResendEvent = { type?: string; data?: { to?: string[] | string; bounce?: { type?: string } } };

/**
 * Direcciones a las que no hay que escribir más: rebote definitivo (la dirección no existe) o marcado como
 * spam. Un rebote temporal (casilla llena, servidor caído) no cuenta.
 */
export function addressesToSuppress(event: ResendEvent): string[] {
  const to = event.data?.to;
  const list = (Array.isArray(to) ? to : to ? [to] : []).filter((x): x is string => typeof x === "string" && x.includes("@"));
  if (event.type === "email.complained") return list;
  if (event.type === "email.bounced") {
    const kind = (event.data?.bounce?.type ?? "").toLowerCase();
    return kind === "transient" || kind === "temporary" ? [] : list;
  }
  return [];
}
