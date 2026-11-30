import { addDays, formatClock, MARK_MAX_AGE_WEEKS } from "@runner360/plan-library";
import { formatDate, todayIn } from "@runner360/shared";
import type { Metadata } from "next";
import { TestGuide } from "@/components/library/test-guide";
import { PageHeader } from "@/components/ui/primitives";
import { requireOnboardedSession } from "@/lib/auth";
import { enrollmentOver, getOpenEnrollment } from "@/lib/data/enrollment";
import { createAdminClient } from "@/lib/supabase/admin";
import { guideRowFor } from "@/lib/test-guide";
import { PaceCalculator } from "./pace-calculator";

export const metadata: Metadata = { title: "Test/%" };

const distance = (m: number) => (m >= 1000 ? `${(m / 1000).toLocaleString("es-AR", { maximumFractionDigits: 2 })} km` : `${m} m`);

export default async function CalculatorPage() {
  const { supabase, user, profile } = await requireOnboardedSession();
  const today = todayIn(profile.timezone);
  const [{ data }, open] = await Promise.all([
    supabase
      .from("user_pace_tests")
      .select("distance_m, time_s, updated_at")
      .eq("user_id", user.id)
      .maybeSingle<{ distance_m: number; time_s: number; updated_at: string }>(),
    getOpenEnrollment(supabase, user.id),
  ]);

  // Estado del test cargado: vale 8 semanas.
  let testStatus: string;
  if (!data) {
    testStatus = "Todavía no cargaste un test: mientras tanto, los ritmos de tus sesiones son los de un corredor modelo de tu nivel.";
  } else {
    const loaded = data.updated_at.slice(0, 10);
    const until = addDays(loaded, MARK_MAX_AGE_WEEKS * 7);
    testStatus =
      until >= today
        ? `Tu test: ${distance(data.distance_m)} en ${formatClock(data.time_s)}, cargado el ${formatDate(loaded, "long")}. Lo usamos hasta el ${formatDate(until, "long")}; antes de esa fecha, hacé uno nuevo.`
        : `Tu último test (${distance(data.distance_m)} en ${formatClock(data.time_s)}) es del ${formatDate(loaded, "long")} y ya pasaron más de 8 semanas: hacé uno nuevo para que tus ritmos vuelvan a ser los tuyos.`;
  }

  // Tu plan: en qué semanas trae el test o el control (solo semana y nombre, con la conexión de servicio).
  const active = open && !enrollmentOver(open, today) ? open : null;
  const mine = active ? guideRowFor(active.plan.distance_km, active.plan.level) : null;
  let planTests: string | null = null;
  const admin = active ? createAdminClient() : null;
  if (active && admin) {
    const { data: rows } = await admin
      .from("library_days")
      .select("week, short_label")
      .eq("content_version", active.enrollment.content_version)
      .eq("plan_id", active.plan.id)
      .eq("code", "CTRL")
      .order("week");
    const list = ((rows ?? []) as { week: number; short_label: string | null }[]).map((r) => `semana ${r.week} (${(r.short_label ?? "test").toLowerCase()})`);
    const beginner = mine?.levels.includes("Principiante") ?? false;
    if (list.length) {
      planTests = beginner
        ? `En tu plan, los controles están en: ${list.join(", ")}. Son a ritmo suave; el test a fondo de 5 km, al terminar el plan.`
        : `En tu plan está en: ${list.join(", ")}. Además, hacelo antes de empezar si no tenés un test de las últimas 8 semanas, y después cada 8 semanas.`;
    }
  }

  return (
    <>
      <PageHeader
        title="Test/%"
        subtitle="Cargá tu test y te calculamos los parciales del 50 % al 100 % en cada distancia. El 100 % es el ritmo de tu test; el porcentaje es sobre la velocidad."
      />
      <p className="-mt-2 mb-4 text-sm">
        <a href="#guia-test" className="font-semibold text-primary-ink underline">¿Qué test hago, cuándo y cómo? →</a>
      </p>
      <PaceCalculator initial={data ? { meters: data.distance_m, seconds: data.time_s, savedAt: data.updated_at } : null} />
      <TestGuide mine={mine} planTests={planTests} testStatus={testStatus} />
    </>
  );
}
