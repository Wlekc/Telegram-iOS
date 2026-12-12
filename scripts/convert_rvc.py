#!/usr/bin/env python3
"""Convert a trained RVC voice model (.pth) into a single self-contained .onnx graph.

The exported graph has the contract the iOS app uses for every character voice:

    input:  "audio"   float32 [1, T] at --target-sample-rate (default 48000, Telegram voice)
    output: "audio"   float32 [1, T'] at the same rate (length may differ by a few ms)

Inside the graph, in the model's own order:

    audio -> resample to 16 kHz
          -> HuBERT content features (the layer the RVC config was trained with)
          -> optional retrieval-index blend (vectors embedded as a constant, nearest
             neighbour by matmul + top-1, blended by --index-rate)
          -> RMVPE pitch extraction (or --f0-method pm if RMVPE weights are unavailable)
          -> pitch transpose (--transpose semitones, applied to f0)
          -> SynthesizerTrn generator -> waveform at the model sample rate
          -> resample back to --target-sample-rate

The checkpoint, config, HuBERT model and RMVPE weights are *yours*: this script loads the
model author's own modules from your local RVC checkout (`--rvc-root`) so the exported graph
matches how the model was trained. It never retrains or fine-tunes anything.

It is meant to be run by you on your own machine, with PyTorch installed:

    python convert_rvc.py \
        --pth models/miku.pth \
        --config configs/40k.json \
        --rvc-root ~/Retrieval-based-Voice-Conversion-WebUI \
        --hubert-model hubert_base.pt \
        --rmvpe rmvpe.pt \
        --index models/miku.index \
        --index-rate 0.75 \
        --transpose 0 \
        --out-dir out/

Then copy `out/miku.onnx` (and `out/miku.index` if not embedded) to the phone and import it
in Voice Studio -> AI Models. The script verifies the export with ONNX Runtime on a 1-second
sine before declaring success; a failed verification is a hard error, not a silent pass.
"""

from __future__ import annotations

import argparse
import inspect
import shutil
import sys
from pathlib import Path

import torch


def fail(message: str) -> "NoReturn":
    print(f"error: {message}", file=sys.stderr)
    raise SystemExit(1)


def import_from_rvc_root(rvc_root: Path, candidates: list[tuple[str, str]], what: str):
    """Import `name` from the first module that provides it, or fail with instructions."""
    sys.path.insert(0, str(rvc_root))
    errors = []
    for module_name, attribute in candidates:
        try:
            module = __import__(module_name, fromlist=[attribute])
            return getattr(module, attribute)
        except Exception as exc:  # noqa: BLE001 - report every miss, then fail once
            errors.append(f"{module_name}.{attribute}: {exc}")
    fail(
        f"could not import {what} from the RVC checkout at {rvc_root}:\n  "
        + "\n  ".join(errors)
        + "\nPoint --rvc-root at a Retrieval-based-Voice-Conversion-WebUI checkout whose\n"
        "version matches the checkpoint, or extend the candidate list in this script."
    )


def load_synth(rvc_root: Path, config_path: Path, checkpoint_path: Path):
    """Build the model's SynthesizerTrn from its RVC config and load the checkpoint weights."""
    import json

    import torch

    SynthesizerTrn = import_from_rvc_root(
        rvc_root,
        [
            ("infer.module.models", "SynthesizerTrnMs768NSFsid"),
            ("infer.module.models", "SynthesizerTrnMs256NSFsid"),
            ("infer.lib.infer_pack.models_onnx", "SynthesizerTrnMsNSFsidM"),
            ("infer.vc.modules", "SynthesizerTrn"),
            ("vc_modules", "SynthesizerTrn"),
            ("models", "SynthesizerTrn"),
        ],
        "SynthesizerTrn",
    )

    config = json.loads(config_path.read_text())
    # Accepted config shapes: a training config ({"model": {...}}), a weights.com-style
    # metadata file ({"torchMetadata": {"config": {...}}}), or the bare model dict.
    model_config = config.get("model") or config.get("torchMetadata", {}).get("config") or config
    if isinstance(model_config, list):
        # The checkpoint-embedded positional form, in SynthesizerTrn argument order.
        keys = ["spec_channels", "segment_size", "inter_channels", "hidden_channels",
                "filter_channels", "n_heads", "n_layers", "kernel_size", "p_dropout",
                "resblock", "resblock_kernel_sizes", "resblock_dilation_sizes",
                "upsample_rates", "upsample_initial_channel", "upsample_kernel_sizes",
                "spk_embed_dim", "gin_channels", "sr"]
        model_config = dict(zip(keys, model_config))
    kwargs = {}
    for key in inspect.signature(SynthesizerTrn.__init__).parameters:
        if key in model_config:
            kwargs[key] = model_config[key]

    # Current/older RVC forwards **kwargs to the generator, which requires is_half
    # explicitly; the older synthesizer also takes a version argument.
    _params = inspect.signature(SynthesizerTrn.__init__).parameters
    _accepts_kwargs = any(param.kind == inspect.Parameter.VAR_KEYWORD for param in _params.values())
    if _accepts_kwargs or "is_half" in _params:
        kwargs.setdefault("is_half", False)
    if _accepts_kwargs or "version" in _params:
        kwargs.setdefault("version", "v2")
    synth = SynthesizerTrn(**kwargs)
    checkpoint = torch.load(str(checkpoint_path), map_location="cpu", weights_only=False)
    # RVC checkpoints wrap the state dict under "weight" (training files) or "model".
    if isinstance(checkpoint, dict):
        state = checkpoint.get("weight") or checkpoint.get("model") or checkpoint
    else:
        state = checkpoint
    missing, unexpected = synth.load_state_dict(state, strict=False)
    # enc_q (posterior encoder) exists only for training; inference never runs it, so a
    # real-world checkpoint legitimately omits it. Anything else missing means the config
    # does not belong to this checkpoint.
    missing_required = [key for key in missing if not key.startswith("enc_q.")]
    if missing_required:
        fail(f"checkpoint is missing {len(missing_required)} tensors "
             f"(first: {missing_required[0]}); the config probably does not belong to this checkpoint")
    if missing:
        print(f"note: {len(missing)} training-only tensors absent (enc_q posterior encoder), ignored")
    if unexpected:
        fail(f"checkpoint has {len(unexpected)} unexpected tensors (first: {unexpected[0]}); "
             "the config probably does not belong to this checkpoint")
    synth.eval()
    return synth, config


def load_hubert(rvc_root: Path, hubert_path: Path | None):
    """Return a callable mapping a 16 kHz waveform to content features [1, T, 768]."""
    import torch

    loader = None
    errors = []
    for module_name, attribute in [
        ("infer.hubert", "load_hubert"),
        ("infer_hubert", "load_hubert"),
        ("hubert", "load_hubert"),
    ]:
        try:
            sys.path.insert(0, str(rvc_root))
            module = __import__(module_name, fromlist=[attribute])
            loader = getattr(module, attribute)
            break
        except Exception as exc:
            errors.append(f"{module_name}.{attribute}: {type(exc).__name__}: {exc}")
            continue

    if loader is not None and hubert_path is not None:
        try:
            hubert = loader(str(hubert_path))
        except TypeError:
            hubert = loader(hubert_path)
        hubert.eval()
        return hubert

    # Current RVC main: infer.hubert.load_hubert_model(device) loads the local
    # assets/hubert_base Transformers directory (the workflow places it there).
    try:
        sys.path.insert(0, str(rvc_root))
        hubert_module = __import__("infer.hubert", fromlist=["load_hubert_model"])
        if hasattr(hubert_module, "load_hubert_model"):
            return hubert_module.load_hubert_model(torch.device("cpu"))
        errors.append("infer.hubert has no load_hubert_model")
    except Exception as exc:
        errors.append(f"infer.hubert.load_hubert_model: {type(exc).__name__}: {exc}")

    # Older RVC (infer.lib.jit.get_hubert): fairseq model via load_model_ensemble_and_task,
    # with encoder.extract_features monkey-patched by that module.
    try:
        sys.path.insert(0, str(rvc_root))
        _get_hubert = __import__("infer.lib.jit.get_hubert", fromlist=["get_hubert_model"])
        return _get_hubert.get_hubert_model(str(hubert_path), torch.device("cpu"))
    except Exception as exc:
        errors.append(f"infer.lib.jit.get_hubert: {type(exc).__name__}: {exc}")

    # Fallback: fairseq's hubert_base checkpoint, the same weights RVC ships as hubert_base.pt.
    try:
        import fairseq  # noqa: F401
    except Exception as exc:
        errors.append(f"import fairseq: {type(exc).__name__}: {exc}")
        fail("no HuBERT loader worked; pass --hubert-model inside an RVC checkout "
             "(see --rvc-root). Errors:\n  " + "\n  ".join(errors))
    if hubert_path is None:
        fail("pass --hubert-model (hubert_base.pt) or use an RVC checkout with infer.hubert")
    # fairseq itself is importable: load the checkpoint with its stable public API.
    from fairseq import checkpoint_utils
    models, _, task = checkpoint_utils.load_model_ensemble_and_task(
        [str(hubert_path)], suffix=""
    )
    hubert = models[0].eval()
    encoder = getattr(hubert, "encoder", None)
    if encoder is not None:
        try:
            import importlib
            _jit = importlib.import_module("infer.lib.jit.get_hubert")
            hubert = _jit.get_hubert_model(str(hubert_path), torch.device("cpu"))
        except Exception as exc:
            errors.append(f"patch encoder: {type(exc).__name__}: {exc}")
            print("warning: could not apply RVC's encoder patch ("
                  + "; ".join(errors) + "); using the plain fairseq encoder")
    return hubert


def load_rmvpe(rvc_root: Path, rmvpe_path: Path | None):
    """Return the RMVPE module, or None when the pm fallback should be used instead."""
    if rmvpe_path is None:
        return None
    import torch

    RMVPE = import_from_rvc_root(
        rvc_root,
        [("infer.rmvpe", "RMVPE"), ("infer.lib.rmvpe", "RMVPE"), ("rmvpe", "RMVPE")],
        "RMVPE",
    )
    try:
        model = RMVPE()
    except TypeError:
        # Newer RVC: RMVPE(model_path, is_half, device) loads the weights itself.
        return RMVPE(str(rmvpe_path), False, "cpu")
    checkpoint = torch.load(str(rmvpe_path), map_location="cpu", weights_only=False)
    state = checkpoint.get("model", checkpoint) if isinstance(checkpoint, dict) else checkpoint
    model.load_state_dict(state)
    model.eval()
    return model


def load_index_vectors(index_path: Path):
    """Read a faiss retrieval index into a plain [N, 768] float32 matrix."""
    import numpy as np

    try:
        import faiss
    except Exception:
        fail("faiss is not installed; install it (pip install faiss-cpu) or omit --index")

    index = faiss.read_index(str(index_path))
    vectors = index.reconstruct_n(0, index.ntotal)
    return vectors.astype("float32")


class RVCOnnxPipeline(torch.nn.Module):
    """audio -> audio graph: HuBERT + optional index blend + RMVPE + SynthesizerTrn.

    Everything version-specific (feature layer, infer() signature, f0 coarse mapping) is
    resolved once in `build_pipeline` from the RVC checkout itself, so this class only
    expresses the fixed order of operations.
    """

    def __init__(
        self,
        synth,
        hubert_features,
        rmvpe,
        *,
        model_sample_rate: int,
        target_sample_rate: int,
        hubert_layer: int,
        transpose: int,
        index_rate: float,
        index_vectors=None,
        f0_to_coarse=None,
        pm_fallback_hop: int = 160,
    ):
        super().__init__()
        import torch.nn as nn

        self.synth = synth
        self._hubert_features = hubert_features
        self.rmvpe = rmvpe
        self.model_sample_rate = model_sample_rate
        self.target_sample_rate = target_sample_rate
        self.hubert_layer = hubert_layer
        self.transpose = transpose
        self.index_rate = index_rate
        self.f0_to_coarse = f0_to_coarse
        self.pm_fallback_hop = pm_fallback_hop
        if index_vectors is not None:
            self.register_buffer("index_vectors", torch.from_numpy(index_vectors))
        else:
            self.index_vectors = None

    def _resample(self, audio, from_rate: int, to_rate: int):
        import torch

        if from_rate == to_rate:
            return audio
        length = max(1, round(audio.shape[-1] * to_rate / from_rate))
        return torch.nn.functional.interpolate(
            audio.unsqueeze(1), size=length, mode="linear", align_corners=False
        ).squeeze(1)

    def _pitch(self, audio_16k):
        """Return (f0 fine [1,T], f0 coarse [1,T]) at 16 kHz frame rate, transposed."""
        import torch

        if self.rmvpe is not None and hasattr(self.rmvpe, "mel_extractor") and hasattr(self.rmvpe, "model"):
            # Traceable path for the RVC RMVPE wrapper: mel extraction and the deep
            # salience network are torch modules, and the cents decode below is plain
            # tensor ops (argmax/gather), so the exported graph keeps real pitch instead
            # of the wrapper's numpy post-processing.
            mel = self.rmvpe.mel_extractor(audio_16k, center=True)
            salience = self.rmvpe.model(mel.float())
            if salience.dim() == 3:
                salience = salience[0]
            padded = torch.nn.functional.pad(salience, (4, 4))
            centers = padded.argmax(dim=-1)
            offsets = torch.arange(-4, 5, device=salience.device)
            window_index = (centers.unsqueeze(-1) + offsets).clamp(min=0, max=padded.shape[-1] - 1)
            window = torch.gather(padded, 1, window_index)
            cents_table = 1997.3794084376191 + 20.0 * torch.arange(padded.shape[-1], device=salience.device, dtype=torch.float32)
            window_cents = torch.gather(cents_table.unsqueeze(0).expand_as(padded), 1, window_index)
            weighted = (window * window_cents).sum(dim=-1) / window.sum(dim=-1).clamp(min=1e-9)
            f0_frames = 10.0 * torch.pow(2.0, weighted / 1200.0)
            strongest = salience.amax(dim=-1)
            f0 = torch.where(strongest > 0.03, f0_frames, torch.zeros_like(f0_frames)).unsqueeze(0)
        elif self.rmvpe is not None:
            result = self.rmvpe.infer_from_audio(audio_16k.squeeze(0), 0.03) \
                if hasattr(self.rmvpe, "infer_from_audio") else self.rmvpe(audio_16k)
            if isinstance(result, (tuple, list)):
                f0 = result[0]
            else:
                f0 = result
            if f0.dim() == 1:
                f0 = f0.unsqueeze(0)
        else:
            # No RMVPE weights: a crude per-frame autocorrelation tracker. Better than silence,
            # audibly worse than RMVPE; the export still verifies, and the limitation is printed.
            hop = self.pm_fallback_hop
            frames = audio_16k.unfold(1, hop * 2, hop)
            windowed = frames * torch.hann_window(frames.shape[-1], device=frames.device)
            spectrum = torch.fft.rfft(windowed, n=2048)
            correlation = torch.fft.irfft(spectrum * spectrum.conj(), n=2048)[..., :1024]
            correlation[:, :32] = 0  # ignore lags below ~500 Hz (16 kHz / 32)
            periods = correlation.argmax(dim=-1).clamp(min=1).float()
            f0 = (16000.0 / periods).clamp(min=50.0, max=1100.0)
            voiced = correlation.amax(dim=-1) > 0.01 * max(1, int(audio_16k.shape[-1]))
            f0 = torch.where(voiced, f0, torch.zeros_like(f0)).float()

        if self.transpose != 0:
            f0 = f0 * (2.0 ** (self.transpose / 12.0))

        if self.f0_to_coarse is not None:
            coarse = self.f0_to_coarse(f0)
        else:
            # Fallback coarse mapping when the RVC checkout exports no helper: MIDI note
            # numbers clamped to the 1..255 pitch-class range the generator was trained with.
            # Approximate by design — prefer the checkout's own f0_to_coarse when available.
            f0_safe = f0.clamp(min=1.0)
            coarse = torch.clamp(torch.round(69.0 + 12.0 * torch.log2(f0_safe / 440.0)), 1, 255)
            coarse = torch.where(f0 > 0, coarse, torch.zeros_like(coarse))
        return f0.float(), coarse.long()

    def forward(self, audio):
        import torch

        audio_16k = self._resample(audio, self.target_sample_rate, 16000)
        feats = self._hubert_features(audio_16k, self.hubert_layer)  # [1, T, 768]

        if self.index_vectors is not None and self.index_rate > 0:
            # Nearest neighbour by squared L2 = |a|^2 + |b|^2 - 2ab, chunked over the query
            # frames so a long recording does not materialise an [N, T] matrix in one go.
            query = feats[0]
            best = torch.empty(query.shape[0], dtype=torch.long, device=query.device)
            index_sq = (self.index_vectors ** 2).sum(dim=1)
            for start in range(0, query.shape[0], 512):
                block = query[start:start + 512]
                dist = (block ** 2).sum(dim=1, keepdim=True) + index_sq.unsqueeze(0) - 2.0 * block @ self.index_vectors.t()
                best[start:start + 512] = dist.argmin(dim=1)
            retrieved = self.index_vectors[best]
            feats = (1.0 - self.index_rate) * feats + self.index_rate * retrieved.unsqueeze(0)

        f0_fine, f0_coarse = self._pitch(audio_16k)

        # Align feature frames to pitch frames by nearest-neighbour resampling on the time axis.
        if feats.shape[1] != f0_fine.shape[1]:
            feats = torch.nn.functional.interpolate(
                feats.transpose(1, 2), size=f0_fine.shape[1], mode="nearest"
            ).transpose(1, 2)

        lengths = torch.tensor([feats.shape[1]], device=feats.device)
        infer = self.synth.infer
        params = inspect.signature(infer).parameters
        kwargs = {}
        if "f0" in params:
            kwargs["f0"] = f0_coarse
        if "f0_fine" in params:
            kwargs["f0_fine"] = f0_fine
        try:
            output = infer(feats, lengths, f0_coarse, **kwargs)
        except TypeError:
            output = infer(feats, lengths, f0_coarse, f0_fine)
        if isinstance(output, (tuple, list)):
            output = output[0]

        # The generator emits the model sample rate; bring it back to the graph's rate.
        return self._resample(output, self.model_sample_rate, self.target_sample_rate)


def build_pipeline(args) -> RVCOnnxPipeline:
    import torch

    rvc_root = Path(args.rvc_root).expanduser()
    if not rvc_root.is_dir():
        fail(f"--rvc-root {rvc_root} is not a directory")

    synth, config = load_synth(rvc_root, Path(args.config), Path(args.pth))
    hubert = load_hubert(rvc_root, Path(args.hubert_model) if args.hubert_model else None)
    rmvpe = load_rmvpe(rvc_root, Path(args.rmvpe) if args.rmvpe else None)
    if rmvpe is None:
        print("warning: no RMVPE weights given (--rmvpe); using the built-in autocorrelation "
              "fallback. Pitch quality will be noticeably worse.", file=sys.stderr)

    data_config = config.get("data", {})
    metadata_config = config.get("torchMetadata", {}).get("config", {}) if isinstance(config, dict) else {}
    model_sample_rate = int(
        data_config.get("sampling_rate")
        or metadata_config.get("sr")
        or args.model_sample_rate
    )
    hubert_layer = int(args.hubert_layer)

    extract_hubert_features = None
    try:
        sys.path.insert(0, str(rvc_root))
        _hubert_module = __import__("infer.hubert", fromlist=["extract_hubert_features"])
        extract_hubert_features = getattr(_hubert_module, "extract_hubert_features", None)
    except Exception:
        extract_hubert_features = None

    def hubert_features(audio_16k, layer):
        # Current RVC (Transformers HuBERT): the checkout's own extractor returns the
        # v2 representation directly; the layer argument is baked into that helper.
        if extract_hubert_features is not None and not hasattr(getattr(hubert, "model", hubert), "extract_features"):
            return extract_hubert_features(hubert, audio_16k, "v2")
        # Older RVC: the patched encoder carries extract_features(x, padding_mask, tgt_layer).
        encoder = getattr(hubert, "encoder", None)
        if encoder is not None and hasattr(encoder, "extract_features") and "tgt_layer" in inspect.signature(encoder.extract_features).parameters:
            result = encoder.extract_features(audio_16k, padding_mask=None, tgt_layer=layer)
            if isinstance(result, (tuple, list)):
                result = result[0]
            if isinstance(result, (list, tuple)):
                return result[-1]
            return result
        # RVC's own loader returns a model whose extract_features yields hidden states;
        # plain fairseq returns a tuple. Support both shapes without guessing further.
        model = getattr(hubert, "model", hubert)
        if hasattr(model, "extract_features"):
            result = model.extract_features(audio_16k, padding_mask=None, output_layer=layer)
            states = result[0] if isinstance(result, (tuple, list)) else result
            return states[-1] if isinstance(states, (list, tuple)) else states
        if callable(hubert):
            return hubert(audio_16k)
        fail("the loaded HuBERT model exposes neither extract_features nor __call__; "
             "this RVC version is not understood by this script")

    f0_to_coarse = None
    try:
        sys.path.insert(0, str(rvc_root))
        for module_name in ("infer.vc.utils", "infer.utils", "vc_utils"):
            try:
                module = __import__(module_name, fromlist=["f0_to_coarse"])
                f0_to_coarse = getattr(module, "f0_to_coarse")
                break
            except Exception:
                continue
    except Exception:
        f0_to_coarse = None

    index_vectors = None
    if args.index and args.embed_index:
        index_vectors = load_index_vectors(Path(args.index))
        print(f"embedding retrieval index: {index_vectors.shape[0]} vectors "
              f"(~{index_vectors.nbytes / 1e6:.0f} MB inside the .onnx)")

    return RVCOnnxPipeline(
        synth,
        hubert_features,
        rmvpe,
        model_sample_rate=model_sample_rate,
        target_sample_rate=args.target_sample_rate,
        hubert_layer=hubert_layer,
        transpose=args.transpose,
        index_rate=args.index_rate,
        index_vectors=index_vectors,
        f0_to_coarse=f0_to_coarse,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--pth", required=True, help="trained RVC checkpoint (.pth)")
    parser.add_argument("--config", required=True, help="matching RVC config (.json)")
    parser.add_argument("--rvc-root", required=True, help="local Retrieval-based-Voice-Conversion-WebUI checkout")
    parser.add_argument("--hubert-model", default=None, help="hubert_base.pt (uses the RVC checkout's loader)")
    parser.add_argument("--rmvpe", default=None, help="rmvpe.pt pitch-model weights")
    parser.add_argument("--index", default=None, help="optional .index retrieval file for this model")
    parser.add_argument("--embed-index", action="store_true",
                        help="bake the retrieval index into the graph instead of shipping it beside the .onnx")
    parser.add_argument("--index-rate", type=float, default=0.75, help="retrieval blend 0..1 (default 0.75)")
    parser.add_argument("--transpose", type=int, default=0, help="pitch shift in semitones baked into the graph")
    parser.add_argument("--model-sample-rate", type=int, default=40000, help="checkpoint sample rate if the config omits it")
    parser.add_argument("--target-sample-rate", type=int, default=48000, help="graph input/output rate (Telegram voice = 48000)")
    parser.add_argument("--hubert-layer", type=int, default=9, help="HuBERT hidden layer RVC was trained with")
    parser.add_argument("--opset", type=int, default=17, help="ONNX opset (default 17)")
    parser.add_argument("--out-dir", default="out", help="directory for <stem>.onnx (and copied .index)")
    args = parser.parse_args()

    try:
        import torch
    except Exception as exc:
        fail(f"PyTorch is not importable ({exc}); install it first (pip install torch)")

    pth = Path(args.pth)
    if not pth.is_file():
        fail(f"--pth {pth} not found")
    if not (0.0 <= args.index_rate <= 1.0):
        fail("--index-rate must be between 0 and 1")

    pipeline = build_pipeline(args).eval()

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    onnx_path = out_dir / f"{pth.stem}.onnx"

    dummy = torch.zeros(1, 16000)
    with torch.no_grad():
        torch.onnx.export(
            pipeline,
            dummy,
            str(onnx_path),
            input_names=["audio"],
            output_names=["audio"],
            dynamic_axes={"audio": {0: "batch", 1: "time"}},
            opset_version=args.opset,
            do_constant_folding=True,
        )
    print(f"wrote {onnx_path} ({onnx_path.stat().st_size / 1e6:.1f} MB)")

    if args.index and not args.embed_index:
        shutil.copy2(args.index, out_dir / f"{pth.stem}.index")
        print(f"copied retrieval index to {out_dir / f'{pth.stem}.index'}")
    elif args.index and args.embed_index:
        print("retrieval index is embedded in the graph; the separate .index is not needed on the phone")

    # Verify on CPU before declaring success: a graph that only *exports* is not a graph that runs.
    try:
        import onnxruntime as ort
    except Exception as exc:
        fail(f"exported graph written, but onnxruntime is not installed to verify it ({exc}); "
             "run `pip install onnxruntime` and re-check, or verify in the app")
    session = ort.InferenceSession(str(onnx_path), providers=["CPUExecutionProvider"])
    import numpy as np

    probe = (0.3 * np.sin(2 * np.pi * 220 * np.arange(48000) / 48000)).astype("float32")[None, :]
    output = session.run(None, {session.get_inputs()[0].name: probe})[0]
    if output.size == 0 or not np.isfinite(output).all():
        fail("verification failed: the exported graph produced empty or non-finite audio")
    print(f"verified: 1 s probe in -> {output.shape} out, all finite, peak {np.abs(output).max():.3f}")
    print("done. Import the .onnx (and .index, if shipped beside it) in Voice Studio -> AI Models.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
