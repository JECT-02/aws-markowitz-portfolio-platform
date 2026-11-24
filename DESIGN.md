---
name: Markowitz Portfolio SPA
description: Dashboard demo del portafolio Markowitz serverless — holdings simulados valorados con precios reales de Alpaca sobre la arquitectura de Lambdas.
colors:
  primary: "#4c8dff"
  surface-bg: "#10141b"
  surface-panel: "#1a212b"
  surface-panel-2: "#151b24"
  surface-hover: "#202a37"
  text-body: "#e8edf4"
  text-muted: "#93a1b4"
  text-warn: "#ffb020"
  text-error: "#ff5d5d"
  text-ok: "#6be675"
  border-default: "#2a3543"
  selection-fill: "#2b4a8f"
typography:
  body:
    fontFamily: "system-ui, sans-serif"
    fontSize: "0.95rem"
    fontWeight: 400
    lineHeight: 1.55
  headline:
    fontFamily: "system-ui, sans-serif"
    fontSize: "1rem"
    fontWeight: 600
  title:
    fontFamily: "system-ui, sans-serif"
    fontSize: "0.92rem"
    fontWeight: 600
  label:
    fontFamily: "system-ui, sans-serif"
    fontSize: "0.72rem"
    fontWeight: 500
    letterSpacing: "0.04em"
    textTransform: uppercase
rounded:
  sm: "0.25rem"
  md: "0.4rem"
  lg: "0.5rem"
  pill: "999px"
spacing:
  sm: "0.4rem"
  md: "0.75rem"
  lg: "1.25rem"
  xl: "1.75rem"
components:
  section-card:
    backgroundColor: "{colors.surface-panel}"
    textColor: "{colors.text-body}"
    rounded: "{rounded.lg}"
    padding: "1.25rem 1.5rem"
  button-primary:
    backgroundColor: "{colors.primary}"
    textColor: "#ffffff"
    rounded: "{rounded.md}"
    padding: "0.5rem 1.2rem"
  button-disabled:
    backgroundColor: "{colors.surface-panel-2}"
    textColor: "{colors.text-muted}"
    rounded: "{rounded.md}"
    padding: "0.5rem 1.2rem"
---

# Design System: Markowitz Portfolio SPA

## Overview

**Creative North Star: "La sala de control del pipeline"**

El sistema es un panel operativo oscuro: la interfaz existe para mostrar qué
produjeron las Lambdas y cuándo. La expresión cede ante el dato; la marca vive
en la precisión de los detalles (números tabulares, etiquetas en versalitas,
estados completos). Sin gradientes decorativos, sin sombras ornamentales: la
profundidad es tonal (tres niveles de panel), no lumínica.

**Key Characteristics:**
- Panel oscuro de tres niveles con borde 1px como separador principal.
- Un único acento azul (#4c8dff) reservado a datos "en vivo" y acción primaria.
- Datos numéricos siempre en `font-variant-numeric: tabular-nums`.
- Estados completos: skeleton con shimmer para carga, texto muted para vacío.

## Colors

Paleta contenida: neutros fríos de panel + un acento azul + tres semánticos
(warn/error/ok). Restringida por diseño (modo Operate).

### Primary
- **Azul Señal** (#4c8dff): datos en vivo (cuenta regresiva), barras "Propuesto/
  Actual" de Plotly, acción primaria y anillo de foco. Rareza intencional.

### Neutral
- **Base Noche** (#10141b): fondo del documento.
- **Panel** (#1a212b): secciones principales.
- **Panel Hundido** (#151b24): tarjetas internas (loop-card, stage-card), header.
- **Borde** (#2a3543): separador universal de 1px.
- **Texto** (#e8edf4) cuerpo; **Texto Tenue** (#93a1b4) etiquetas y estado vacío
  (contraste ≥6:1 sobre panel, nunca gris puro).

### Semánticos
- **Ámbar** (#ffb020): avisos (banner #message, estado pendiente).
- **Rojo** (#ff5d5d): errores; **Verde** (#6be675): estados ejecutados/OK.

### Named Rules
**The One Accent Rule.** El azul #4c8dff aparece solo en lo vivo: cuenta
regresiva, acción primaria y foco. Su rareza es la señal de "dato fresco".

## Typography

**Body/Display Font:** system-ui, sans-serif — cara de trabajo de producto
(Operate); sin fuente display propia.

### Hierarchy
- **Headline** (600, 1rem): títulos de sección h2.
- **Title** (600, 0.92rem): títulos de tarjetas internas.
- **Body** (400, 0.95rem, 1.55): todo el texto.
- **Label** (500, 0.72rem, +0.04em, uppercase): etiquetas dt y th; describen el
  valor que les sigue, nunca ornamento sobre un heading.

### Named Rules
**The Data Is Numeric Rule.** Toda cifra va en tabular-nums; las etiquetas en
versalitas describen, el número habla.

## Layout

Contenedor máximo 62rem centrado, padding lateral 2rem (1rem móvil). Secciones
apiladas con separación 1.75rem. La tira de lazos es grid de 3 columnas (1
columna <60rem); el pipeline es `1fr auto 1fr auto 1fr` con flechas tipográficas
que rotan 90° en móvil. Los resúmenes (summary) fluyen con wrap y gap 1.25rem.

## Elevation & Depth

Sistema plano por niveles tonales: Base → Panel → Panel Hundido. No hay
box-shadows; el borde 1px (#2a3543) delimita todo contenedor. El shimmer del
skeleton es el único degradado del sistema y es un estado de carga, no material.

## Shapes

Radios suaves: 0.5rem secciones y tarjetas, 0.4rem botones, 0.25rem pills de
código, 999px para badges. Silueta de tarjeta rectangular, sin recortes
geométricos ni máscaras.

## Components

### Buttons
- **Shape:** radio 0.4rem.
- **Primary:** fondo {colors.primary}, texto blanco, padding 0.5rem 1.2rem.
- **Disabled:** fondo hundido, texto tenue, borde 1px, cursor not-allowed
  (botón de rebalanceo en demo).
- **Focus:** anillo 2px {colors.primary} con offset 2px.

### Cards / Containers
- **Corner Style:** 0.5rem. **Border:** 1px {colors.border-default}.
- **Background:** {colors.surface-panel}; tarjetas internas {colors.surface-panel-2}.
- **Internal Padding:** 1.25rem 1.5rem (secciones), 1rem 1.1rem (tarjetas).

### Stats List (dt/dd)
- Grid `max-content 1fr`; dt = label tenue versalitas; dd = valor en
  tabular-nums con `overflow-wrap: anywhere`. Estado vacío a ancho completo.

### Status Banner (#message)
- Borde y texto ámbar (info) o rojo (error); nunca oculta contenido.

### Do's and Don'ts

### Do:
- **Do** usar tabular-nums en toda cifra y tabla.
- **Do** completar los cuatro estados en cada control: reposo, hover, focus-visible, disabled.
- **Do** etiquetar cada dato con la Lambda que lo produjo y su timestamp.

### Don't:
- **Don't** usar el azul de acento como decoración estática.
- **Don't** añadir sombras o degradados: la profundidad es tonal; el único
  degradado permitido es el shimmer del skeleton.
- **Don't** poner etiquetas versalitas encima de un heading (label solo dentro
  de pares dato/valor).
