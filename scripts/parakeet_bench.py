#!/usr/bin/env python3
"""Parakeet (FluidAudio) against Groq on real dictations.

Reads the runs that carry an archived recording (Detta's `keepAudio`), transcribes each
with fluidaudiocli, and writes a Markdown report: word error rate against what Groq heard,
time per clip, and every sentence where they disagree. Groq is the reference, not the truth:
the disagreements are there to be read, the number only says how often they happen.

    scripts/parakeet_bench.py [--models ultra,v3] [--out report.md]
"""
import argparse, json, re, statistics, subprocess, sys, tempfile
from pathlib import Path

SUPPORT = Path.home() / "Library/Application Support/Detta"
CLI = Path.home() / "Documents/Projects/personal-projects/FluidAudio/.build/release/fluidaudiocli"


def words(text):
    return re.findall(r"\w+", text.lower())


def wer(ref, hyp):
    r, h = words(ref), words(hyp)
    if not r:
        return 0.0 if not h else 1.0
    row = list(range(len(h) + 1))
    for i, rw in enumerate(r, 1):
        prev, row[0] = row[0], i
        for j, hw in enumerate(h, 1):
            prev, row[j] = row[j], min(row[j] + 1, row[j - 1] + 1, prev + (rw != hw))
    return row[-1] / len(r)


def transcribe(model, wav, vocab):
    # Detta's own vocabulary, so Parakeet gets the same names Groq is prompted with.
    # Boosting bends ordinary words into vocabulary entries ("dimmi" -> "Timmy"), hence --no-vocab.
    extra = ["--custom-vocab", vocab] if vocab else []
    with tempfile.NamedTemporaryFile(suffix=".json") as out:
        subprocess.run([str(CLI), "transcribe", str(wav), "--model-version", model,
                        *extra, "--output-json", out.name], check=True, capture_output=True)
        data = json.loads(Path(out.name).read_text() or "{}")
    return data.get("text", "").strip(), data.get("processingTimeSeconds") or 0.0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--models", default="ultra,v3")
    ap.add_argument("--out", default="-")
    ap.add_argument("--no-vocab", action="store_true")
    args = ap.parse_args()

    runs, fixes = [], {}
    for line in (SUPPORT / "runs.jsonl").read_text().splitlines():
        try:
            run = json.loads(line)
        except ValueError:
            continue
        if run.get("event") == "correction" and run.get("audio"):
            fixes.setdefault(run["audio"], []).extend(run.get("pairs") or [])
            continue
        wav = SUPPORT / "audio" / str(run.get("audio") or "")
        if run.get("audio") and wav.exists() and run.get("heard"):
            runs.append((run, wav))
    if not runs:
        sys.exit("no archived dictations yet")

    vocab = tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False)
    vocab.write("\n".join(json.loads((SUPPORT / "vocabulary.json").read_text())))
    vocab.close()

    lines = [f"# Parakeet contro Groq, {len(runs)} dettature{', senza vocabolario' if args.no_vocab else ''}", ""]
    for model in args.models.split(","):
        rates, times, diffs, fixed = [], [], [], []
        for run, wav in runs:
            text, secs = transcribe(model, wav, None if args.no_vocab else vocab.name)
            # Words the user corrected after Groq: did this model already get them right?
            got = set(words(text))
            for heard, corrected, verdict in fixes.get(run["audio"], []):
                fixed.append((all(w in got for w in words(corrected)), heard, corrected, verdict, run["at"]))
            rate = wer(run["heard"], text)
            rates.append(rate)
            times.append(secs)
            if rate > 0:
                diffs.append((rate, run, text))
        lines += [f"## {model}", "",
                  f"- Differenza media da Groq: {statistics.mean(rates):.1%} delle parole (mediana {statistics.median(rates):.1%})",
                  f"- Identiche a Groq: {rates.count(0)} su {len(rates)}",
                  f"- Tempo per dettatura: mediana {statistics.median(times):.2f} s, massimo {max(times):.2f} s",
                  f"- Audio totale: {sum(r['audioSeconds'] for r, _ in runs):.0f} s", "",
                  f"- Parole che hai corretto a mano dopo Groq: {len(fixed)}, già giuste in Parakeet: {sum(f[0] for f in fixed)}", ""]
        for ok, heard, corrected, verdict, at in fixed:
            lines.append(f"  - {'✓' if ok else '✗'} {heard} → {corrected} ({verdict}) · {at}")
        lines += ["", "Dove non sono d'accordo, dalla più diversa:", ""]
        for rate, run, text in sorted(diffs, key=lambda d: -d[0]):
            lines += [f"- **{rate:.0%}** · {run['at']} · {run.get('app', '')}",
                      f"  - Groq: {run['heard']}", f"  - Parakeet: {text}"]
        lines.append("")
    report = "\n".join(lines)
    if args.out == "-":
        print(report)
    else:
        Path(args.out).write_text(report)


if __name__ == "__main__":
    # Self-check of the scorer, the only logic here that can be wrong silently.
    assert wer("ciao come stai", "ciao come stai") == 0
    assert abs(wer("ciao come stai", "ciao stai") - 1 / 3) < 1e-9
    assert wer("Ciao, come stai?", "ciao come stai") == 0
    main()
