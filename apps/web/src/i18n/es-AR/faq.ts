/**
 * Preguntas frecuentes (es-AR). Única fuente para la portada y para los datos estructurados
 * (FAQPage). Textos aprobados: solo se corrigen tildes y puntuación.
 */
export type FaqItem = { id: string; question: string; answer: string; order: number };

export const faq = {
  title: "Preguntas frecuentes",
  items: [
    {
      id: "quien-disena",
      order: 1,
      question: "¿Quién diseña los planes?",
      answer:
        "Los planes los diseña Alejo Rodríguez Aguirre, licenciado en Ciencias del Entrenamiento, magíster en Entrenamiento y Gestión Deportiva, ex atleta de maratón y actual entrenador físico de atletas.",
    },
    {
      id: "experiencia-previa",
      order: 2,
      question: "¿Necesito experiencia previa?",
      answer:
        "No, no necesitás experiencia previa. Armé planes para distintos niveles, y algunos están pensados para quienes arrancan desde cero. Elegís el que corresponde a tu nivel de hoy y empezás desde ahí.",
    },
    {
      id: "reemplaza-entrenador",
      order: 3,
      question: "¿La app reemplaza a un entrenador?",
      answer:
        "No, no lo reemplaza. Pero te da las herramientas necesarias para llevar adelante un plan de entrenamiento serio si entrenás solo o sos autodidacta.",
    },
    {
      id: "gratis",
      order: 4,
      question: "¿Puedo usarla gratis?",
      answer: "Sí. Tenés una opción gratuita con la primera semana de cualquier plan.",
    },
    {
      id: "cobro",
      order: 5,
      question: "¿Cómo se cobran las suscripciones?",
      answer:
        "Por débito automático a través de Mercado Pago. La suscripción mensual se debita sola cada mes; el plan anual se paga una sola vez por 12 meses, sin renovación automática.",
    },
    {
      id: "cancelar",
      order: 6,
      question: "¿Puedo cancelar cuando quiera?",
      answer:
        "Sí. Desde Suscripción, tocá «Cancelar renovación». Se da de baja el débito automático y seguís con acceso hasta el fin del período que ya pagaste.",
    },
  ] satisfies FaqItem[],
} as const;
