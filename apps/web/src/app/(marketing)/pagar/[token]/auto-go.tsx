"use client";

import { useEffect } from "react";

/** Al abrir la página en el navegador, pasa sola a Mercado Pago (el botón hace lo mismo). */
export function AutoGo({ href }: { href: string }) {
  useEffect(() => {
    const id = window.setTimeout(() => window.location.assign(href), 600);
    return () => window.clearTimeout(id);
  }, [href]);
  return null;
}
