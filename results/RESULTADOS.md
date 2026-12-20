# Resultados de las pruebas (AWS Academy Learner Lab, us-east-1, 18-dic-2026)

Video de prueba: `samples/podcast_demo.mp4`, 129 s, podcast en español (voz sintética).
Trabajador: ECS Fargate 2 vCPU / 4 GB, imagen de 4,15 GB con Whisper `base` (int8) y el modelo de emoción incluidos.

## 1. Un video, de punta a punta

| Momento | Tiempo |
|---|---|
| Video subido a S3 → mensaje en SQS | ~8 s |
| CloudWatch detecta la fila → Auto Scaling pide 1 trabajador | ~80 s |
| Trabajador listo (descarga de la imagen desde ECR) | ~130 s |
| Procesamiento (descarga + Whisper + puntaje + 3 clips + subida) | **82 s** (0,64× la duración del video) |
| Resultado `DONE` en DynamoDB | 225 s |
| Fila vacía 3 min → Auto Scaling vuelve a 0 trabajadores | automático |

En un PC local (Docker, CPU) el mismo video tomó 38 s: la diferencia es la CPU de 2 vCPU de Fargate.

## 2. Prueba de carga: 10 videos al mismo tiempo

| | v1 | v2 |
|---|---|---|
| Política de escalado | +1 (1–3 en espera), +2 (4+), espera 180 s | +1 (1–2), +3 (3–5), +5 (6+), espera 120 s |
| Trabajadores máximos | 4 (el 3.º y 4.º llegaron en el minuto 9) | 5 (desde el minuto 4) |
| Detección de la fila (subida → Auto Scaling) | 3,1 min | 3,1 min |
| Primer trabajador procesando | 4,1 min | 3,8 min |
| **10 videos terminados** | **11,1 min** | **7,6 min (−31 %)** |
| Fase de procesamiento (1.er trabajador → último video) | 7,0 min | 3,8 min (−46 %) |
| Tiempo medio de procesamiento por video | 78,6 s | 93,0 s |
| Vuelta a 0 trabajadores después del último video | ~5 min | ~5 min |
| Videos perdidos o fallidos | 0 | 0 |

![Comparación](comparacion_escalado.png)

Detalle de cada prueba: [`loadtest_10.png`](loadtest_10.png), [`loadtest_10b.png`](loadtest_10b.png);
datos crudos en los `.csv` (serie de tiempo) y `jobs_*.csv` (cada video, trabajador y duración).

Referencia secuencial: con 1 solo trabajador, 10 videos × ~80 s ≈ 13,3 min de procesamiento;
con v2 la fase de procesamiento duró 3,8 min (≈ 3,5× más rápido).

## 3. Hallazgos

1. **La fila desacopla y no pierde nada**: los 10 videos esperaron en SQS mientras no había trabajadores y
   todos terminaron (`DONE` en DynamoDB, 0 mensajes en la DLQ).
2. **El escalado en v1 era demasiado lento para trabajos cortos**: subía de 1 o 2 tareas cada 3 minutos,
   y cada video dura ~1,5 min. Con pasos proporcionales al tamaño de la fila (v2) se usan los 5 trabajadores
   desde el inicio y el lote termina un 31 % antes.
3. **El retraso de detección (~3 min) es fijo**: las métricas de SQS llegan a CloudWatch cada minuto y la alarma
   necesita al menos un dato. Para reducirlo habría que publicar una métrica propia o mantener 1 trabajador
   siempre encendido (costo fijo).
4. **Arranque en frío de ~40–60 s** por la imagen de 4 GB. Mejora posible: imagen más pequeña o modelos en S3.
5. **Variabilidad de Fargate**: el mismo video tardó entre 60 y 114 s según la tarea; con 5 tareas a la vez el
   promedio sube (93 s frente a 79 s).
6. Con la primera versión se encendieron 2 trabajadores para 1 solo video (la alarma volvió a disparar mientras
   el primero arrancaba); se corrigió aumentando el tiempo de espera entre escalados.

## 4. Costo

Fargate 2 vCPU / 4 GB ≈ 0,099 USD por hora (us-east-1). Cada prueba de 10 videos usó ~0,6–0,8 horas-tarea
(≈ 0,07 USD). Con 0 trabajadores el sistema solo paga almacenamiento (S3, ECR) y llamadas (SQS, DynamoDB):
centavos al mes. Todas las pruebas costaron menos de 1 USD.
