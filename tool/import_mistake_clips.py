#!/usr/bin/env python3
"""Import exported Tilawa mistake clip zip(s) into test/tilawa_corpus/.

Converts each 16 kHz mono PCM16 WAV clip to lossless FLAC, deduplicates by
WAV SHA-256, and merges ground-truth metadata into test/tilawa_corpus/corpus.json.

Usage:
  python3 tool/import_mistake_clips.py mistake_clips_*.zip handled_mistakes/*.zip
"""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path


def convert_wav_to_flac(wav_bytes: bytes, dest_flac: Path) -> None:
    dest_flac.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tmp:
        tmp.write(wav_bytes)
        tmp_path = tmp.name
    try:
        subprocess.run(
            ["flac", "-8", "--silent", "--force", tmp_path, "-o", str(dest_flac)],
            check=True,
        )
    finally:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)


def infer_expect_flag(inferred_label: str) -> bool:
    if inferred_label in ("true_positive", "false_negative"):
        return True
    if inferred_label == "false_positive":
        return False
    raise ValueError(f"Unsupported inferredLabel: {inferred_label!r}")


def collect_zips(inputs: list[str]) -> list[Path]:
    zips: list[Path] = []
    for raw in inputs:
        p = Path(raw)
        if p.is_dir():
            zips.extend(sorted(p.glob("*.zip")))
        elif p.is_file() and p.suffix == ".zip":
            zips.append(p)
        else:
            print(f"Skipping non-zip input: {raw}", file=sys.stderr)
    return zips


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "zips",
        nargs="+",
        help="One or more mistake clip .zip files or directories containing them",
    )
    parser.add_argument(
        "--corpus-dir",
        default="test/tilawa_corpus",
        help="Destination corpus directory (default: test/tilawa_corpus)",
    )
    args = parser.parse_args()

    if shutil.which("flac") is None:
        print("Error: `flac` CLI not found in PATH.", file=sys.stderr)
        return 1

    corpus_dir = Path(args.corpus_dir)
    audio_dir = corpus_dir / "audio"
    corpus_json = corpus_dir / "corpus.json"
    audio_dir.mkdir(parents=True, exist_ok=True)

    if corpus_json.exists():
        data = json.loads(corpus_json.read_text(encoding="utf-8"))
        clips: list[dict] = data.get("clips", [])
    else:
        clips = []

    by_sha: dict[str, dict] = {c["sha256"]: c for c in clips}
    existing_ids: set[str] = {c["id"] for c in clips}

    zips = collect_zips(args.zips)
    if not zips:
        print("No zip files found.", file=sys.stderr)
        return 1

    added = 0
    skipped_dup = 0
    skipped_other = 0

    for zp in zips:
        with zipfile.ZipFile(zp, "r") as zf:
            if "manifest.json" not in zf.namelist():
                print(f"Skipping {zp}: no manifest.json", file=sys.stderr)
                continue
            manifest = json.loads(zf.read("manifest.json").decode("utf-8"))
            for entry in manifest.get("clips", []):
                wav_name = entry["file"]
                if wav_name not in zf.namelist():
                    print(f"Warning: {wav_name} missing in {zp}", file=sys.stderr)
                    skipped_other += 1
                    continue
                inferred_label = entry.get("inferredLabel", "")
                if inferred_label not in ("true_positive", "false_positive", "false_negative"):
                    print(
                        f"Skipping {zp.name}:{wav_name} (unsupported label {inferred_label!r})",
                        file=sys.stderr,
                    )
                    skipped_other += 1
                    continue

                wav_bytes = zf.read(wav_name)
                sha256 = hashlib.sha256(wav_bytes).hexdigest()
                if sha256 in by_sha:
                    skipped_dup += 1
                    continue

                surah = int(entry["surah"])
                ayah = int(entry["ayah"])
                ayah_idx = int(entry["ayahIdx"])
                app_word_idx = int(entry["appWordIdx"])
                diag = entry.get("diagnostics") or {}
                tilawa_word_idx = int(diag.get("tilawaWordIdx", app_word_idx))

                base_id = f"s{surah:03d}_a{ayah:03d}_w{tilawa_word_idx:02d}_{sha256[:8]}"
                clip_id = base_id
                suffix = 2
                while clip_id in existing_ids:
                    clip_id = f"{base_id}_{suffix}"
                    suffix += 1
                existing_ids.add(clip_id)

                flac_rel = f"audio/{clip_id}.flac"
                flac_path = corpus_dir / flac_rel
                convert_wav_to_flac(wav_bytes, flac_path)

                rec = {
                    "id": clip_id,
                    "audio": flac_rel,
                    "sha256": sha256,
                    "sourceZip": zp.name,
                    "sourceFile": wav_name,
                    "surah": surah,
                    "surahName": entry.get("surahName", ""),
                    "ayah": ayah,
                    "ayahIdx": ayah_idx,
                    "appWordIdx": app_word_idx,
                    "tilawaWordIdx": tilawa_word_idx,
                    "expectedWord": entry.get("expectedWord", ""),
                    "expectFlag": infer_expect_flag(inferred_label),
                    "originalLabel": inferred_label,
                    "originalTrigger": diag.get("detectorTrigger"),
                    "hintAyah": diag.get("hintAyah"),
                    "hintEndAyah": diag.get("hintEndAyah"),
                    "sampleRate": int(entry.get("sampleRate", 16000)),
                    "durationMs": int(entry.get("durationMs", 0)),
                    "capturedAt": diag.get("capturedAt"),
                    "notes": "",
                }
                clips.append(rec)
                by_sha[sha256] = rec
                added += 1

    # Deterministic Quran-order sort (ayahIdx, tilawaWordIdx, id)
    clips.sort(key=lambda c: (c["ayahIdx"], c["tilawaWordIdx"], c["id"]))

    out = {
        "schemaVersion": 1,
        "clipCount": len(clips),
        "clips": clips,
    }
    corpus_json.write_text(
        json.dumps(out, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )

    total_bytes = sum((corpus_dir / c["audio"]).stat().st_size for c in clips)
    should_flag = sum(1 for c in clips if c["expectFlag"])
    should_not = len(clips) - should_flag
    print(
        f"Imported {added} new clip(s), skipped {skipped_dup} duplicate(s), "
        f"skipped {skipped_other} other."
    )
    print(
        f"Corpus total: {len(clips)} clips ({should_flag} should_flag, "
        f"{should_not} should_not_flag), {total_bytes / (1024 * 1024):.2f} MiB FLAC."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
