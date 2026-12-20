"""ClipCloud pipeline: long video -> best short vertical clips with subtitles.

Steps (same five steps as the "Cómo decide dónde cortar" slide):
  1. Listen   : Whisper (faster-whisper, pretrained) -> text with timestamps.
  2. Split    : join Whisper segments into candidate windows of 15-60 s.
  3. Score    : hook (text rules) + audio energy + emotion (pretrained model).
  4. Cut      : ffmpeg crops to 9:16 and burns the subtitles.
  5. (v2)     : learn weights from creators' choices -> out of scope.

No model is trained here: everything is pretrained or rule based.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import time
from dataclasses import dataclass, field, asdict
from pathlib import Path

import numpy as np

MIN_LEN = float(os.getenv("CLIP_MIN_S", "15"))
MAX_LEN = float(os.getenv("CLIP_MAX_S", "60"))
TOP_K = int(os.getenv("CLIP_TOP_K", "3"))
WHISPER_MODEL = os.getenv("WHISPER_MODEL", "base")
LANGUAGE = os.getenv("WHISPER_LANG", "es")
ENABLE_EMOTION = os.getenv("ENABLE_EMOTION", "1") == "1"
WEIGHTS = {"hook": 0.40, "energy": 0.35, "emotion": 0.25}

HOOK_WORDS = {
    "secreto", "nunca", "siempre", "increíble", "importante", "error", "errores",
    "truco", "verdad", "dinero", "gratis", "mejor", "peor", "atención", "ojo",
    "cuidado", "clave", "problema", "solución", "nadie", "todos", "imagina",
    "historia", "resultado", "millones", "miles", "primero", "aprende",
}


@dataclass
class Segment:
    start: float
    end: float
    text: str


@dataclass
class Candidate:
    start: float
    end: float
    text: str
    hook: float = 0.0
    energy: float = 0.0
    emotion: float = 0.0
    score: float = 0.0
    segments: list[Segment] = field(default_factory=list, repr=False)

    @property
    def duration(self) -> float:
        return self.end - self.start


def run(cmd: list[str]) -> None:
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)


# 1. Listen ------------------------------------------------------------------
_whisper = None


def transcribe(video: Path) -> list[Segment]:
    global _whisper
    from faster_whisper import WhisperModel

    if _whisper is None:
        _whisper = WhisperModel(WHISPER_MODEL, device="cpu", compute_type="int8")
    segments, _info = _whisper.transcribe(str(video), language=LANGUAGE, vad_filter=True)
    return [Segment(s.start, s.end, s.text.strip()) for s in segments if s.text.strip()]


# 2. Split -------------------------------------------------------------------
def build_candidates(segments: list[Segment]) -> list[Candidate]:
    """Every run of consecutive segments that lasts MIN_LEN..MAX_LEN seconds.
    Windows always start and end on segment borders, so phrases stay complete."""
    out = []
    for i in range(len(segments)):
        for j in range(i, len(segments)):
            dur = segments[j].end - segments[i].start
            if dur > MAX_LEN:
                break
            if dur >= MIN_LEN:
                chunk = segments[i : j + 1]
                out.append(Candidate(chunk[0].start, chunk[-1].end,
                                     " ".join(s.text for s in chunk), segments=chunk))
    return out


# 3. Score -------------------------------------------------------------------
def hook_score(text: str, first_text: str) -> float:
    words = re.findall(r"\w+", text.lower())
    if not words:
        return 0.0
    questions = text.count("?") + text.count("¿")
    numbers = len(re.findall(r"\d+", text))
    strong = sum(w in HOOK_WORDS for w in words)
    raw = (questions * 2 + numbers + strong) / (len(words) / 20)  # per ~20 words
    bonus = 0.3 if ("?" in first_text or "¿" in first_text) else 0.0  # opens with a question
    return float(min(1.0, raw / 4 + bonus))


def audio_rms(video: Path, workdir: Path) -> np.ndarray:
    """Loudness per second (RMS) of the audio track."""
    wav = workdir / "audio.raw"
    run(["ffmpeg", "-y", "-i", str(video), "-ac", "1", "-ar", "16000",
         "-f", "s16le", str(wav)])
    pcm = np.frombuffer(wav.read_bytes(), dtype=np.int16).astype(np.float32) / 32768
    n = len(pcm) // 16000
    if n == 0:
        return np.zeros(1)
    return np.sqrt((pcm[: n * 16000].reshape(n, 16000) ** 2).mean(axis=1))


def energy_score(rms: np.ndarray, start: float, end: float) -> float:
    a, b = int(start), max(int(start) + 1, int(end))
    window = rms[a:b]
    if window.size == 0 or rms.std() == 0:
        return 0.0
    z = (window.mean() - rms.mean()) / rms.std()
    return float(1 / (1 + np.exp(-2 * z)))  # 0..1, 0.5 = average loudness


_emotion = None


def emotion_scores(texts: list[str]) -> list[float]:
    """Emotional intensity 0..1 = 1 - P(neutral) from a pretrained sentiment model."""
    global _emotion
    if not ENABLE_EMOTION:
        return [0.0] * len(texts)
    from transformers import pipeline as hf_pipeline

    if _emotion is None:
        _emotion = hf_pipeline("text-classification",
                               model="lxyuan/distilbert-base-multilingual-cased-sentiments-student",
                               top_k=None, truncation=True)
    results = _emotion(texts, batch_size=16)
    scores = []
    for res in results:
        neutral = next((r["score"] for r in res if r["label"] == "neutral"), 0.0)
        scores.append(float(1 - neutral))
    return scores


def score(candidates: list[Candidate], rms: np.ndarray) -> None:
    emo = emotion_scores([c.text for c in candidates])
    w = dict(WEIGHTS)
    if not ENABLE_EMOTION:
        w["emotion"] = 0.0
    total = sum(w.values())
    for c, e in zip(candidates, emo):
        c.hook = hook_score(c.text, c.segments[0].text)
        c.energy = energy_score(rms, c.start, c.end)
        c.emotion = e
        c.score = (w["hook"] * c.hook + w["energy"] * c.energy + w["emotion"] * c.emotion) / total


def pick_top(candidates: list[Candidate], k: int = TOP_K) -> list[Candidate]:
    chosen: list[Candidate] = []
    for c in sorted(candidates, key=lambda c: c.score, reverse=True):
        if all(c.end <= x.start or c.start >= x.end for x in chosen):  # no overlap
            chosen.append(c)
        if len(chosen) == k:
            break
    return sorted(chosen, key=lambda c: c.start)


# 4. Cut ---------------------------------------------------------------------
def _ts(t: float) -> str:
    h, rem = divmod(max(t, 0), 3600)
    m, s = divmod(rem, 60)
    return f"{int(h):02d}:{int(m):02d}:{s:06.3f}".replace(".", ",")


def write_srt(c: Candidate, path: Path) -> None:
    lines = []
    for n, s in enumerate(c.segments, 1):
        lines += [str(n), f"{_ts(s.start - c.start)} --> {_ts(s.end - c.start)}", s.text, ""]
    path.write_text("\n".join(lines), encoding="utf-8")


def cut_clip(video: Path, c: Candidate, out: Path, workdir: Path) -> None:
    srt = workdir / f"{out.stem}.srt"
    write_srt(c, srt)
    style = "FontName=DejaVu Sans,FontSize=12,Bold=1,Outline=2,Alignment=2,MarginV=70"
    vf = ("crop='min(iw,ih*9/16)':'min(ih,iw*16/9)',scale=1080:1920,"
          f"subtitles='{srt.as_posix()}':force_style='{style}'")
    run(["ffmpeg", "-y", "-ss", f"{c.start:.2f}", "-to", f"{c.end:.2f}", "-i", str(video),
         "-vf", vf, "-c:v", "libx264", "-preset", "veryfast", "-crf", "23",
         "-c:a", "aac", "-b:a", "128k", str(out)])


# Orchestration ----------------------------------------------------------------
def process(video: Path, outdir: Path) -> dict:
    t0 = time.time()
    outdir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        workdir = Path(tmp)
        segments = transcribe(video)
        t_asr = time.time() - t0
        candidates = build_candidates(segments)
        if not candidates and segments:  # short video: use it whole
            candidates = [Candidate(segments[0].start, segments[-1].end,
                                    " ".join(s.text for s in segments), segments=segments)]
        rms = audio_rms(video, workdir)
        score(candidates, rms)
        top = pick_top(candidates)
        clips = []
        for n, c in enumerate(top, 1):
            out = outdir / f"clip_{n}.mp4"
            cut_clip(video, c, out, workdir)
            clips.append({"file": out.name, "start": round(c.start, 2), "end": round(c.end, 2),
                          "score": round(c.score, 3), "hook": round(c.hook, 3),
                          "energy": round(c.energy, 3), "emotion": round(c.emotion, 3),
                          "text": c.text})
    report = {
        "video": video.name,
        "video_seconds": round(float(len(rms)), 1),
        "segments": len(segments),
        "candidates": len(candidates),
        "transcribe_seconds": round(t_asr, 1),
        "total_seconds": round(time.time() - t0, 1),
        "weights": WEIGHTS,
        "clips": clips,
        "ranking": [  # top 10 candidates, to show in the demo why these were chosen
            {"start": round(c.start, 1), "end": round(c.end, 1), "score": round(c.score, 3),
             "hook": round(c.hook, 2), "energy": round(c.energy, 2), "emotion": round(c.emotion, 2),
             "text": c.text[:120]}
            for c in sorted(candidates, key=lambda c: c.score, reverse=True)[:10]
        ],
    }
    (outdir / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    return report


if __name__ == "__main__":
    import sys

    r = process(Path(sys.argv[1]), Path(sys.argv[2] if len(sys.argv) > 2 else "out"))
    print(json.dumps({k: v for k, v in r.items() if k != "ranking"}, ensure_ascii=False, indent=2))
