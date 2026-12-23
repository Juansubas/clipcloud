# ClipCloud

**De un video largo a clips cortos verticales con subtítulos, de forma automática y distribuida en AWS.**

Proyecto final de *Computación Distribuida y Frameworks para el Desarrollo de Aplicaciones Inteligentes*
(Maestría Virtual en Computación para el Desarrollo de Aplicaciones Inteligentes, Universidad del Valle, 2026) — Juan Sebastián Páez García.

## El problema

Los creadores de contenido graban videos largos (podcasts, transmisiones, tutoriales), pero las plataformas
premian los clips cortos (TikTok, Reels, Shorts). Elegir los mejores momentos, cortarlos y subtitularlos a mano
toma horas.

## La solución

El creador sube un video a S3 y recibe automáticamente los **3 mejores momentos** como clips verticales
(1080×1920) con subtítulos. El procesamiento es **asíncrono, escalable y tolerante a fallas**.

## Arquitectura (prototipo)

```
                     ┌──────────── AWS (us-east-1) ─────────────────────────────────────────┐
 video.mp4 ──▶ S3 uploads/ ──(evento)──▶ SQS clipcloud-jobs ──▶ ECS Fargate (0..5 trabajadores)
                     │                       │   └─ 3 intentos ─▶ SQS DLQ          │
                     │                       ▼                                     ├──▶ S3 outputs/<job>/ (clips + report.json)
                     │              CloudWatch alarmas ──▶ Application Auto Scaling ├──▶ DynamoDB (estado del trabajo)
                     │                                                             └──▶ CloudWatch Logs
                     │   ECR: imagen Docker del trabajador (código + modelos preentrenados)
                     └───────────────────────────────────────────────────────────────────────┘
```

| Servicio | Rol | Escalabilidad | Tolerancia a fallas |
|---|---|---|---|
| **S3** | Videos de entrada y clips de salida | Capacidad ilimitada | Replicación en varias zonas |
| **SQS** (+ DLQ) | Fila de trabajos | Absorbe picos: los videos esperan sin perderse | Si un trabajador falla, el mensaje reaparece (visibilidad 15 min); tras 3 intentos va a la DLQ |
| **ECS Fargate** | Ejecuta los trabajadores (contenedores) | Escala de 0 a 5 tareas según la fila | Tareas en 2 zonas de disponibilidad; una tarea caída se reemplaza |
| **Application Auto Scaling + CloudWatch** | Decide cuántos trabajadores | +1/+2 tareas si hay videos esperando; vuelve a 0 si la fila está vacía 3 min | — |
| **ECR** | Imagen Docker versionada | Todas las tareas usan la misma imagen | Permite volver a una versión anterior |
| **DynamoDB** | Estado de cada trabajo | Sin servidor, pago por uso | Replicado en varias zonas |

Decisiones para el laboratorio (AWS Academy Learner Lab): se usa el rol **LabRole** (no se pueden crear roles IAM),
subredes públicas con IP pública (sin NAT Gateway) y sin balanceador, porque el video se sube directo a S3.
La arquitectura objetivo completa (CloudFront, API con ALB, Transcribe, MLflow) está en `docs/`.

## La parte inteligente (sin entrenar modelos)

`worker/pipeline.py` sigue 4 pasos:

1. **Escuchar** — [faster-whisper](https://github.com/SYSTRAN/faster-whisper) (`base`, preentrenado) convierte la voz en texto con marcas de tiempo.
2. **Dividir** — une segmentos consecutivos en ventanas de **15 a 60 s** que empiezan y terminan en frases completas.
3. **Puntuar** cada ventana (0–1):
   - **Gancho (40 %)**: preguntas, cifras y palabras de impacto (reglas de texto).
   - **Energía (35 %)**: volumen del audio comparado con el promedio del video.
   - **Emoción (25 %)**: intensidad emocional con un modelo preentrenado de Hugging Face
     (`lxyuan/distilbert-base-multilingual-cased-sentiments-student`).
4. **Cortar** — elige las 3 ventanas con mayor puntaje que no se solapan y ffmpeg las recorta a 9:16 con subtítulos.

`report.json` guarda el ranking con los puntajes, para explicar **por qué** se eligió cada clip.
Aprender los pesos a partir de los clips que aceptan los creadores queda como fase 2.

## Estructura

```
worker/pipeline.py   procesamiento (Whisper + puntaje + ffmpeg)
worker/worker.py     trabajador: SQS → S3 → pipeline → S3 + DynamoDB
Dockerfile           imagen con Python 3.11, ffmpeg y los modelos incluidos
infra/setup.sh       crea S3, SQS (+DLQ), notificación S3→SQS, DynamoDB, ECR, cluster ECS, logs
infra/deploy.sh      definición de tarea, servicio ECS y Auto Scaling
infra/power.sh       on/off de los trabajadores (ahorro de créditos)
infra/loadtest.sh    prueba de carga: sube N videos y registra el escalado
infra/charts.py      gráficas de una prueba de carga
infra/compare.py     gráfica comparando dos pruebas
demo.sh              demo guiada paso a paso (subida → escalado → clips)
results/             datos y gráficas de las pruebas
docs/                arquitectura objetivo, reporte Act 15 e informe final
```

## Cómo ejecutarlo

Requisitos: Docker, AWS CLI y credenciales de AWS (en el Learner Lab: *AWS Details → AWS CLI*).

```bash
# 1. Probar local (sin AWS)
docker build -t clipcloud-worker:dev .
docker run --rm -e QUEUE_URL=x -v "$PWD/samples:/data" clipcloud-worker:dev python pipeline.py /data/video.mp4 /data/out

# 2. Crear la infraestructura
bash infra/setup.sh

# 3. Subir la imagen a ECR
source infra/outputs.env
aws ecr get-login-password | docker login --username AWS --password-stdin ${REPO_URI%/*}
docker tag clipcloud-worker:dev $REPO_URI:latest && docker push $REPO_URI:latest

# 4. Desplegar el servicio con Auto Scaling
bash infra/deploy.sh

# 5. Usarlo
aws s3 cp mi_video.mp4 s3://$BUCKET/uploads/
aws s3 ls s3://$BUCKET/outputs/mi_video/

# 6. Apagar los trabajadores
bash infra/power.sh off
```

El video de prueba (`samples/podcast_demo.mp4`, 129 s) no está en el repositorio por su tamaño; sirve cualquier `.mp4` con voz en español.

## Resultados

| Prueba | Resultado |
|---|---|
| 1 video de 129 s | 82 s de procesamiento; 225 s de punta a punta (incluye detección y arranque del trabajador) |
| 10 videos, escalado v1 (+1/+2) | 11,1 min, hasta 4 trabajadores |
| 10 videos, escalado v2 (+1/+3/+5) | **7,6 min (−31 %)**, 5 trabajadores, 0 videos perdidos |

![Antes y después](results/comparacion_escalado.png)

Detalle completo en [`results/RESULTADOS.md`](results/RESULTADOS.md) e informe en [`docs/informe/`](docs/informe/).
