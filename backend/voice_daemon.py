#!/usr/bin/env python3
"""WallyVoice 本地零样本音色克隆与神经语音合成驻留守护进程。

通过标准输入/输出（JSON Lines）与原生 Swift 主程序通信，常驻内存避免重复加载权重：
1. 优先直接复用本机 HuggingFace 缓存中的 Apple Silicon MLX 模型：
   - 零样本音色克隆：`mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit`
   - 极速预置神经语音：`mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit`
2. 同时兼容用户关注的 `k2-fsa/OmniVoice`（若后续在环境中安装 `omnivoice` 可无缝切换）。
"""

from __future__ import annotations

import glob
import json
import os
import sys
import time
import traceback
from contextlib import redirect_stdout
from pathlib import Path
from typing import Any, Dict, Optional

import numpy as np
import soundfile as sf

HF_HUB = Path(os.environ.get("HF_HUB_CACHE", os.path.expanduser("~/.cache/huggingface/hub")))

MODEL_HUB_DIRS = {
    "qwen3_clone": (
        "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit",
        "models--mlx-community--Qwen3-TTS-12Hz-1.7B-Base-8bit",
    ),
    "qwen3_fast": (
        "mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit",
        "models--mlx-community--Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit",
    ),
    "voxcpm2": (
        "mlx-community/VoxCPM2-8bit",
        "models--mlx-community--VoxCPM2-8bit",
    ),
}


def resolve_local_snapshot(hub_dir: str) -> Optional[str]:
    """优先解析本机已缓存的 HuggingFace snapshot 绝对路径，实现完全离线秒级加载。"""
    pattern = str(HF_HUB / hub_dir / "snapshots" / "*")
    matches = sorted(glob.glob(pattern))
    for cand in reversed(matches):
        p = Path(cand)
        if p.is_dir() and (p / "config.json").exists():
            return str(p)
    return None


class VoiceCloneDaemon:
    def __init__(self) -> None:
        self.loaded_key: Optional[str] = None
        self.loaded_model: Any = None
        self.loaded_backend: Optional[str] = None

    def capabilities(self) -> Dict[str, Any]:
        caps: Dict[str, Any] = {"models": {}, "omnivoice_installed": False}
        for key, (repo, hub_dir) in MODEL_HUB_DIRS.items():
            snap = resolve_local_snapshot(hub_dir)
            caps["models"][key] = {
                "repo": repo,
                "cached": snap is not None,
                "snapshot": snap,
            }
        try:
            import omnivoice  # noqa: F401
            caps["omnivoice_installed"] = True
        except Exception:
            caps["omnivoice_installed"] = False
        return caps

    def ensure_loaded(self, engine: str) -> None:
        if self.loaded_key == engine and self.loaded_model is not None:
            return

        # 释放旧模型引用，节约 16GB 统一内存
        self.loaded_model = None
        self.loaded_key = None
        self.loaded_backend = None

        if engine == "omnivoice":
            import torch
            from omnivoice import OmniVoice

            device = "mps" if torch.backends.mps.is_available() else "cpu"
            dtype = torch.float16 if device == "mps" else torch.float32
            self.loaded_model = OmniVoice.from_pretrained(
                "k2-fsa/OmniVoice",
                device_map=device,
                dtype=dtype,
                load_asr=False,
            )
            self.loaded_key = engine
            self.loaded_backend = "omnivoice"
            return

        if engine not in MODEL_HUB_DIRS:
            engine = "qwen3_clone"

        repo, hub_dir = MODEL_HUB_DIRS[engine]
        local_snap = resolve_local_snapshot(hub_dir)
        model_path = local_snap if local_snap else repo
        if local_snap:
            os.environ["HF_HUB_OFFLINE"] = "1"

        from mlx_audio.tts.utils import load_model

        self.loaded_model = load_model(model_path)
        self.loaded_key = engine
        self.loaded_backend = "mlx_audio"

    def synthesize(self, req: Dict[str, Any]) -> Dict[str, Any]:
        t0 = time.time()
        text = str(req.get("text", "")).strip()
        if not text:
            raise ValueError("合成文本为空")

        out_wav = str(req["out_wav"])
        ref_audio = req.get("ref_audio")
        ref_text = str(req.get("ref_text") or "").strip()
        requested_engine = str(req.get("engine") or "qwen3_clone")

        has_valid_ref = bool(ref_audio and os.path.isfile(str(ref_audio)) and ref_text)
        # 若请求 qwen3_clone 但尚未提供参考音色，优先回退到已缓存的 voxcpm2
        effective_engine = requested_engine
        if requested_engine == "qwen3_clone" and not has_valid_ref:
            effective_engine = "voxcpm2" if resolve_local_snapshot(MODEL_HUB_DIRS["voxcpm2"][1]) else "qwen3_clone"

        with redirect_stdout(sys.stderr):
            self.ensure_loaded(effective_engine)

            if self.loaded_backend == "omnivoice":
                kwargs: Dict[str, Any] = {"text": text}
                if ref_audio and os.path.isfile(str(ref_audio)):
                    kwargs["ref_audio"] = str(ref_audio)
                if ref_text:
                    kwargs["ref_text"] = ref_text
                audio = self.loaded_model.generate(**kwargs)
                wav_np = np.asarray(audio[0] if isinstance(audio, (list, tuple)) else audio, dtype=np.float32).squeeze()
                sr = 24000
                sf.write(out_wav, wav_np, sr)
            else:
                gen_kwargs: Dict[str, Any] = {"text": text}
                if has_valid_ref:
                    gen_kwargs["ref_audio"] = str(ref_audio)
                    gen_kwargs["ref_text"] = ref_text

                results = list(self.loaded_model.generate(**gen_kwargs))
                if not results:
                    raise RuntimeError("MLX TTS 未返回有效音频帧")

                chunks = []
                sr = 24000
                for item in results:
                    sr = int(getattr(item, "sample_rate", 24000))
                    arr = np.asarray(item.audio, dtype=np.float32).squeeze()
                    if arr.ndim > 0 and arr.size > 0:
                        chunks.append(arr)

                if not chunks:
                    raise RuntimeError("合成音频为空")

                wav_np = np.concatenate(chunks, axis=0) if len(chunks) > 1 else chunks[0]
                peak = float(np.max(np.abs(wav_np))) if wav_np.size > 0 else 0.0
                if peak > 0.98:
                    wav_np = wav_np * (0.95 / peak)
                elif 0.01 < peak < 0.35:
                    wav_np = wav_np * min(2.5, 0.75 / peak)

                sf.write(out_wav, wav_np, sr)

        elapsed_ms = int((time.time() - t0) * 1000)
        return {
            "ok": True,
            "out_wav": out_wav,
            "engine_used": effective_engine,
            "cloned": effective_engine in ("qwen3_clone", "omnivoice") and has_valid_ref,
            "elapsed_ms": elapsed_ms,
        }


def emit(payload: Dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def main() -> None:
    daemon = VoiceCloneDaemon()
    emit({"event": "ready", "capabilities": daemon.capabilities()})

    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        req_id = None
        try:
            req = json.loads(line)
            req_id = req.get("id")
            cmd = req.get("cmd")
            if cmd == "ping":
                emit({"id": req_id, "ok": True, "capabilities": daemon.capabilities()})
            elif cmd == "warmup":
                engine = str(req.get("engine") or "qwen3_clone")
                t0 = time.time()
                with redirect_stdout(sys.stderr):
                    daemon.ensure_loaded(engine)
                emit({
                    "id": req_id,
                    "ok": True,
                    "engine": daemon.loaded_key,
                    "elapsed_ms": int((time.time() - t0) * 1000),
                })
            elif cmd == "unload":
                daemon.loaded_model = None
                daemon.loaded_key = None
                emit({"id": req_id, "ok": True})
            elif cmd == "synthesize":
                res = daemon.synthesize(req)
                res["id"] = req_id
                emit(res)
            elif cmd == "quit":
                emit({"id": req_id, "ok": True})
                break
            else:
                emit({"id": req_id, "ok": False, "error": f"未知指令: {cmd}"})
        except Exception as exc:
            emit({
                "id": req_id,
                "ok": False,
                "error": str(exc),
                "trace": traceback.format_exc(limit=3),
            })


if __name__ == "__main__":
    main()
