import { describe, expect, it } from "vitest";
import { ALTERNATIVE, guideRowFor, HOW_STEPS, TEST_GUIDE, WHY_5K } from "@/lib/test-guide";

describe("Guía del test", () => {
  it("cubre las distancias que entrenamos y elige la fila del plan de la persona", () => {
    expect(guideRowFor(5, "Principiante")!.label).toBe("5 km · principiante");
    expect(guideRowFor(5, "Intermedio")!.label).toBe("5 km · intermedio");
    expect(guideRowFor(10, "Intermedio")!.label).toBe("10 km");
    expect(guideRowFor(21.1, "Avanzado")!.label).toBe("21 km (media maratón)");
    expect(guideRowFor(42.195, "Avanzado")!.label).toBe("42 km (maratón)");
    expect(guideRowFor(null, null)).toBeNull();
  });
  it("el test de referencia es de 5 km (el 100 % del plan); principiantes primero los controles suaves", () => {
    expect(WHY_5K).toContain("5 km");
    for (const r of TEST_GUIDE.filter((x) => x.label !== "5 km · principiante")) expect(r.test).toContain("5 km a la máxima intensidad");
    expect(guideRowFor(5, "Principiante")!.test).toContain("70 %");
  });
  it("cómo hacerlo: entrada en calor y vuelta a la calma como en los planes, y cargarlo en Test/%", () => {
    expect(HOW_STEPS.join(" ")).toContain("12 minutos suaves (70 %)");
    expect(HOW_STEPS.join(" ")).toContain("3 × 100 m rápidos (115 %)");
    expect(HOW_STEPS.join(" ")).toContain("Test/%");
    // Solo un esfuerzo de 5 km: con una distancia más larga el 100 % quedaría más lento.
    expect(ALTERNATIVE).toContain("5 km");
    expect(ALTERNATIVE).not.toMatch(/10 km/);
  });
});
