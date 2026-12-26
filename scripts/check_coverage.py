#!/usr/bin/env python3
"""Check and summarize kcov coverage.json reports."""
import argparse
import json
import sys
from pathlib import Path


def numeric(value):
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str):
        try:
            return float(value.rstrip("%"))
        except ValueError:
            return None
    return None


def short_file_name(raw):
    text = str(raw).replace("\\", "/")
    marker = "/src/"
    idx = text.find(marker)
    if idx != -1:
        return "src/" + text[idx + len(marker):]
    if text.startswith("src/"):
        return text
    return text


def coverage_from_json(path):
    data = json.loads(path.read_text(encoding="utf-8"))
    percent = numeric(data.get("percent_covered"))
    covered = numeric(data.get("covered_lines"))
    total = numeric(data.get("total_lines"))
    if percent is None and covered is not None and total and total > 0:
        percent = covered * 100.0 / total
    if percent is None:
        raise ValueError(f"{path} does not contain total coverage")
    files = []
    for entry in data.get("files") or []:
        f_total = int(numeric(entry.get("total_lines")) or 0)
        f_cov = int(numeric(entry.get("covered_lines")) or 0)
        f_pct = numeric(entry.get("percent_covered"))
        if f_pct is None:
            f_pct = (f_cov * 100.0 / f_total) if f_total > 0 else 100.0
        files.append((short_file_name(entry.get("file", "")), f_cov, f_total, f_pct))
    return {
        "path": path,
        "percent": percent,
        "covered": int(covered) if covered is not None else sum(f[1] for f in files),
        "total": int(total) if total is not None else sum(f[2] for f in files),
        "files": files,
    }


def write_summary(summary_path, lines):
    target = Path(summary_path)
    target.parent.mkdir(parents=True, exist_ok=True)
    with target.open("a", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n\n")


def main():
    parser = argparse.ArgumentParser(description="Check kcov coverage reports.")
    parser.add_argument("coverage_dir")
    parser.add_argument("minimum_percent", type=float)
    parser.add_argument("--only", default="", help="Comma-separated substrings to match report paths")
    parser.add_argument("--exclude-prefix", default="", help="Comma-separated src prefixes to exclude for app-only stats")
    parser.add_argument("--top", type=int, default=0, help="Print N lowest-coverage files")
    parser.add_argument("--summary", default="", help="Optional markdown summary file path")
    parser.add_argument("--title", default="Coverage Report", help="Summary section title")
    args = parser.parse_args()

    root = Path(args.coverage_dir)
    only_filters = [item.strip() for item in args.only.split(",") if item.strip()]
    exclude_prefixes = [item.strip() for item in args.exclude_prefix.split(",") if item.strip()]

    raw_paths = sorted(root.rglob("coverage.json"))
    if only_filters:
        raw_paths = [p for p in raw_paths if any(tok in p.as_posix() for tok in only_filters)]

    if not raw_paths:
        print(f"no coverage.json found under {root}", file=sys.stderr)
        return 1

    reports = [coverage_from_json(p) for p in raw_paths]
    if only_filters:
        failed = False
        summary = [f"### {args.title}", "", "| Report | Covered | Total | Coverage |", "|---|---:|---:|---:|"]
        for rep in reports:
            print(f"coverage: {rep['percent']:.2f}% ({rep['covered']}/{rep['total']}) from {rep['path']}")
            summary.append(f"| `{rep['path'].parent.parent.name}` | {rep['covered']} | {rep['total']} | {rep['percent']:.2f}% |")
            if rep["percent"] + 1e-9 < args.minimum_percent:
                failed = True
        if args.summary:
            write_summary(args.summary, summary)
        if failed:
            print(f"coverage below required {args.minimum_percent:.2f}%", file=sys.stderr)
            return 1
        return 0

    best = max(reports, key=lambda item: item["total"])
    print(f"coverage: {best['percent']:.2f}% ({best['covered']}/{best['total']}) from {best['path']}")
    summary = [
        f"### {args.title}",
        "",
        f"- **All `src/`**: **{best['percent']:.2f}%** (`{best['covered']}/{best['total']}` lines across `{len(best['files'])}` files)",
    ]

    if exclude_prefixes and best["files"]:
        app_files = [f for f in best["files"] if not any(f[0].startswith(pfx) for pfx in exclude_prefixes)]
        app_cov = sum(f[1] for f in app_files)
        app_tot = sum(f[2] for f in app_files)
        app_pct = (app_cov * 100.0 / app_tot) if app_tot > 0 else 0.0
        print(f"app-only coverage (excl {', '.join(exclude_prefixes)}): {app_pct:.2f}% ({app_cov}/{app_tot})")
        summary.append(
            f"- **App-only** (excl `{', '.join(exclude_prefixes)}`): **{app_pct:.2f}%** (`{app_cov}/{app_tot}` lines across `{len(app_files)}` files)"
        )

    if args.top > 0 and best["files"]:
        ranked = sorted(best["files"], key=lambda f: (-(f[2] - f[1]), f[3], f[0]))[: args.top]
        print(f"top {len(ranked)} files by uncovered lines:")
        summary.extend(["", "| File | Covered | Total | Uncovered | Coverage |", "|---|---:|---:|---:|---:|"])
        for name, cov, tot, pct in ranked:
            uncov = tot - cov
            print(f"  {pct:6.2f}%  ({cov:4d}/{tot:4d}, -{uncov:4d})  {name}")
            summary.append(f"| `{name}` | {cov} | {tot} | {uncov} | {pct:.2f}% |")

    if args.summary:
        write_summary(args.summary, summary)

    if best["percent"] + 1e-9 < args.minimum_percent:
        print(f"coverage below required {args.minimum_percent:.2f}%", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
