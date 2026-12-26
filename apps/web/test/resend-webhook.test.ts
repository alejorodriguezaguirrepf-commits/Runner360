import { createHmac } from "node:crypto";
import { describe, expect, it } from "vitest";
import { addressesToSuppress, verifyResendSignature } from "@/lib/notifications/resend-webhook";

const secret = `whsec_${Buffer.from("clave-de-prueba-32-bytes-123456789").toString("base64")}`;
const sign = (id: string, ts: string, body: string) =>
  `v1,${createHmac("sha256", Buffer.from(secret.slice(6), "base64")).update(`${id}.${ts}.${body}`).digest("base64")}`;

describe("Avisos de Resend", () => {
  const now = 1_800_000_000_000;
  const ts = String(now / 1000);
  const body = JSON.stringify({ type: "email.bounced", data: { to: ["nadie@ejemplo.com"], bounce: { type: "Permanent" } } });
  it("acepta la firma válida y rechaza las falsas, viejas o sin datos", () => {
    expect(verifyResendSignature({ secret, id: "msg_1", timestamp: ts, signature: sign("msg_1", ts, body), body, now })).toBe(true);
    expect(verifyResendSignature({ secret, id: "msg_1", timestamp: ts, signature: sign("msg_1", ts, body + "x"), body, now })).toBe(false);
    expect(verifyResendSignature({ secret, id: "msg_1", timestamp: String(now / 1000 - 3600), signature: sign("msg_1", String(now / 1000 - 3600), body), body, now })).toBe(false);
    expect(verifyResendSignature({ secret, id: null, timestamp: ts, signature: "v1,abc", body, now })).toBe(false);
    expect(verifyResendSignature({ secret: "otro", id: "msg_1", timestamp: ts, signature: sign("msg_1", ts, body), body, now })).toBe(false);
  });
  it("deja de escribir ante un rebote definitivo o un marcado como spam; no ante uno temporal", () => {
    expect(addressesToSuppress(JSON.parse(body))).toEqual(["nadie@ejemplo.com"]);
    expect(addressesToSuppress({ type: "email.bounced", data: { to: "x@y.com" } })).toEqual(["x@y.com"]);
    expect(addressesToSuppress({ type: "email.complained", data: { to: ["z@y.com"] } })).toEqual(["z@y.com"]);
    expect(addressesToSuppress({ type: "email.bounced", data: { to: ["t@y.com"], bounce: { type: "Transient" } } })).toEqual([]);
    expect(addressesToSuppress({ type: "email.delivered", data: { to: ["ok@y.com"] } })).toEqual([]);
  });
});
