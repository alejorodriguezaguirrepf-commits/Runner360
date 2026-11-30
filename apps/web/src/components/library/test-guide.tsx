import { Card, CardTitle, cx } from "@/components/ui/primitives";
import { ALTERNATIVE, HOW_STEPS, SOURCES, TEST_GUIDE, WHEN_NO, WHEN_YES, WHY_5K, type GuideRow } from "@/lib/test-guide";

/**
 * Guía del test (Test/%): qué test hacer según la distancia, cuándo y cómo. Con el plan de la persona,
 * resalta su fila y dice en qué semanas de su plan está el test.
 */
export function TestGuide({ mine, planTests, testStatus }: { mine: GuideRow | null; planTests: string | null; testStatus: string | null }) {
  return (
    <section id="guia-test" aria-labelledby="guia-test-titulo" className="mt-8 scroll-mt-20 space-y-4">
      <h2 id="guia-test-titulo" className="text-xl font-extrabold">¿Qué test hacer, cuándo y cómo?</h2>

      {mine || testStatus ? (
        <Card className="border-primary">
          <CardTitle>Tu test</CardTitle>
          {testStatus ? <p className="text-sm">{testStatus}</p> : null}
          {mine ? (
            <p className="mt-1 text-sm">
              <span className="font-semibold">Tu plan ({mine.label}):</span> {mine.test} {planTests ?? mine.when}
            </p>
          ) : null}
        </Card>
      ) : null}

      <Card>
        <CardTitle>Por qué un test de 5 km</CardTitle>
        <p className="text-sm">{WHY_5K}</p>
      </Card>

      <Card>
        <CardTitle>Según la distancia que entrenás</CardTitle>
        <ul className="divide-y divide-line">
          {TEST_GUIDE.map((r) => (
            <li key={r.label} className={cx("py-3 first:pt-0 last:pb-0", mine?.label === r.label && "-mx-2 rounded-xl bg-surface-2 px-2")}>
              <p className="font-bold text-ink">
                {r.label}
                {mine?.label === r.label ? <span className="ml-2 rounded-md bg-primary px-1.5 py-0.5 text-xs font-bold text-on-primary">Tu plan</span> : null}
              </p>
              <p className="mt-1 text-sm"><span className="font-semibold">Test:</span> {r.test}</p>
              <p className="mt-1 text-sm"><span className="font-semibold">Cuándo:</span> {r.when}</p>
              {r.note ? <p className="mt-1 text-sm text-muted">{r.note}</p> : null}
            </li>
          ))}
        </ul>
      </Card>

      <div className="grid gap-4 md:grid-cols-2">
        <Card>
          <CardTitle>Cuándo conviene</CardTitle>
          <ul className="list-disc space-y-1 pl-5 text-sm">{WHEN_YES.map((x) => <li key={x}>{x}</li>)}</ul>
        </Card>
        <Card>
          <CardTitle>Cuándo no</CardTitle>
          <ul className="list-disc space-y-1 pl-5 text-sm">{WHEN_NO.map((x) => <li key={x}>{x}</li>)}</ul>
        </Card>
      </div>

      <Card>
        <CardTitle>Cómo hacerlo</CardTitle>
        <ol className="list-decimal space-y-2 pl-5 text-sm">{HOW_STEPS.map((x) => <li key={x}>{x}</li>)}</ol>
        <p className="mt-3 text-sm text-muted">{ALTERNATIVE}</p>
        <p className="mt-3 text-sm text-muted">Si en el test sentís dolor, mareos o algo fuera de lo normal, pará: ningún tiempo vale una lesión.</p>
      </Card>

      <p className="text-xs text-muted">{SOURCES}</p>
    </section>
  );
}
