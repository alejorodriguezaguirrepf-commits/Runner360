/**
 * Guía del test: qué test hacer según la distancia que se entrena, cuándo y cómo. Sale del diseño de
 * los planes (el 100 % de todas las intensidades es la velocidad del test de 5 km; los controles de
 * cada plan; la app usa el test 8 semanas) y de su bibliografía. Funciones puras: test/test-guide.test.ts.
 */

export type GuideRow = {
  /** Para resaltar la fila del plan de la persona. */
  distanceKm: number;
  levels: string[];
  label: string;
  test: string;
  when: string;
  note?: string;
};

export const TEST_GUIDE: GuideRow[] = [
  {
    distanceKm: 5,
    levels: ["Principiante"],
    label: "5 km · principiante",
    test: "Todavía no un test a fondo. El plan trae controles de 2,5 y 4 km a ritmo suave (70 %, sin pausas) para ver si ya corrés continuo.",
    when: "Tu primer test de 5 km, al terminar el plan, cuando ya corras 5 km seguidos. Mientras tanto, la app usa los ritmos de un corredor modelo de tu nivel.",
  },
  {
    distanceKm: 5,
    levels: ["Intermedio", "Avanzado"],
    label: "5 km · intermedio",
    test: "5 km a la máxima intensidad que puedas sostener.",
    when: "Antes de empezar el plan (o en la primera semana) y en la semana 4, que es de descarga.",
  },
  {
    distanceKm: 10,
    levels: [],
    label: "10 km",
    test: "5 km a la máxima intensidad que puedas sostener.",
    when: "Antes de empezar y en la semana 8, que es de descarga. En el plan de 24 semanas, repetilo cada 8 semanas.",
  },
  {
    distanceKm: 21.1,
    levels: [],
    label: "21 km (media maratón)",
    test: "5 km a la máxima intensidad que puedas sostener.",
    when: "Antes de empezar y después cada 8 semanas. En los planes de 24 y 48 semanas, la semana 8 trae el test.",
    note: "El plan de 12 semanas trae en la semana 8 un control de 10 km al 95 %: no es a fondo; sirve para ver cómo sostenés un ritmo cercano al de carrera.",
  },
  {
    distanceKm: 42.195,
    levels: [],
    label: "42 km (maratón)",
    test: "5 km a la máxima intensidad que puedas sostener.",
    when: "Antes de empezar y después cada 8 semanas. En los planes de 24 y 48 semanas, la semana 8 trae el test.",
    note: "El plan de 12 semanas trae un control de 21,1 km al 85 %, sin ir al máximo. Si estimás tu tiempo de maratón a partir del test de 5 km, tomalo como un límite rápido, no como un objetivo: en corredores recreativos la maratón suele salir más lenta que lo que predice la fórmula de Riegel.",
  },
];

/** Fila de la guía para el plan de la persona (o null). */
export function guideRowFor(distanceKm: number | null, level: string | null): GuideRow | null {
  if (!distanceKm) return null;
  const rows = TEST_GUIDE.filter((r) => Math.abs(r.distanceKm - distanceKm) < 0.5);
  if (rows.length <= 1) return rows[0] ?? null;
  return rows.find((r) => level && r.levels.includes(level)) ?? rows[rows.length - 1]!;
}

export const WHY_5K =
  "Para todas las distancias que entrenamos, el test de referencia es de 5 km a la máxima intensidad sostenible. Según el nivel dura entre 15 y 35 minutos: es lo bastante largo para reflejar tu capacidad aeróbica y lo bastante corto para repetirlo cada 8 semanas sin quedar cansado. El 100 % de todas las intensidades del plan es la velocidad de ese test, y con su tiempo la app calcula tu ritmo en cada tramo de cada sesión.";

export const WHEN_YES = [
  "Al empezar un plan, para que los ritmos sean tuyos desde el primer día.",
  "En una semana de descarga y descansado: sin sesiones intensas ni tirada larga en las 48 horas anteriores.",
  "Cada 8 semanas: después de ese tiempo la app deja de usarlo y vuelve a los ritmos del corredor modelo.",
];

export const WHEN_NO = [
  "En la puesta a punto ni en la semana de la competencia.",
  "Con dolor, enfermo o con el wellness del día bajo.",
  "Con calor fuerte o mucho viento: los ritmos te van a quedar más lentos de lo que sos.",
];

export const HOW_STEPS = [
  "Lugar: una pista de atletismo (12 vueltas y media de 400 m) o un circuito plano, medido y sin semáforos.",
  "Entrada en calor: 12 minutos suaves (70 %), 3 minutos de movilidad y 3 × 100 m rápidos (115 %) con 40 segundos de pausa.",
  "Test: 5 km a la máxima intensidad que puedas sostener de principio a fin. Salí controlado: el primer kilómetro no más rápido que los demás; repartí el esfuerzo parejo y apretá en el último. Al terminar tenés que sentir que no podías ir mucho más rápido (RPE 9).",
  "Anotá el tiempo total. Si usás un reloj con GPS, fijate que la distancia sea de 5 km reales.",
  "Vuelta a la calma: 8 minutos muy suaves (60 %) y 4 minutos de estiramientos.",
  "Cargalo en Test/%: distancia 5000 m y tu tiempo. Desde ese momento, cada sesión del plan te muestra tus ritmos.",
];

export const ALTERNATIVE =
  "Si corriste una carrera de 5 km en las últimas 8 semanas, podés cargar ese tiempo en lugar del test. Cargá siempre un esfuerzo de 5 km: el 100 % del plan es esa velocidad, y con una distancia más larga todos tus ritmos te quedarían más lentos.";

export const SOURCES =
  "Criterios de los planes de RUNNER 360, basados en: López Chicharro, Fisiología del entrenamiento aeróbico y modelo trifásico de intensidad; Seiler (2010), distribución de intensidades; Riegel (1981), predicción de tiempos entre distancias; Vickers y Vertosick (2016), límites de esa predicción en maratón.";
