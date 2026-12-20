FROM python:3.11-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends ffmpeg fonts-dejavu-core \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY requirements.txt .
# CPU-only torch keeps the image small (no CUDA)
RUN pip install --no-cache-dir torch --index-url https://download.pytorch.org/whl/cpu \
 && pip install --no-cache-dir -r requirements.txt

# Download the pretrained models at build time, so tasks start fast and offline
ENV HF_HOME=/models
RUN python -c "from faster_whisper import WhisperModel; WhisperModel('base', device='cpu', compute_type='int8')" \
 && python -c "from transformers import pipeline; pipeline('text-classification', model='lxyuan/distilbert-base-multilingual-cased-sentiments-student')"

COPY worker/ .
ENV PYTHONUNBUFFERED=1
CMD ["python", "worker.py"]
