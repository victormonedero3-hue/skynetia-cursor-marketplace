# Estado de skynetia-cursor-marketplace

## 07-12-2026 (Madrid) — Retirado el plugin skynetia-gbrain-read

- Orden directa de Víctor del 07/12/2026 00:13 (vía Victopus), a partir del parte de seguridad MCP de CIBER Vigilancia: GBrain se retiró del servidor el 18/11/2026 y el plugin apuntaba a `gbrain.skynetia.es/mcp`.
- Se elimina `plugins/skynetia-gbrain-read/` y su entrada de `.cursor-plugin/marketplace.json`, que queda con `plugins: []` (versión 1.2.0). README actualizado. No existía plugin de escritura.
- No se ha tocado ningún servidor ni credencial. Si hay que dejar el repo vacío o archivarlo, es decisión aparte (no se hace aquí). Cursor puede no admitir un marketplace sin plugins: no comprobado.
- Propuesta en borrador, sin fusionar.

## 05-11-2026 13:04 (Madrid) — Regla de trabajo en la nube

- Encargo de Víctor del 5-nov: registrada la norma «trabajamos 100 % en la nube»
  y su precedencia sobre las instrucciones antiguas del Mac, sin borrar historia.
- Solo documentación, en rama y PR; la fusión la decide Víctor. No se ha accedido
  al Mac/VPS, movido carpetas o secretos, activado ganchos, migrado sistemas ni
  cambiado producción. No se han enviado datos nuevos a TypeSafe.
- Pendiente: revisar y fusionar esta PR; decidir las dependencias del Mac citadas
  en la norma común. No se certifica el estado vivo ni la migración de esas piezas.
