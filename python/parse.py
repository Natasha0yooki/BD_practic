
from __future__ import annotations
import re
import sys
from pathlib import Path

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

MARKER = re.compile(r"===\s*(.+?)\s*===")
SCAN = re.compile(
    r"((?:Parallel )?(?:Seq Scan|Index Only Scan|Index Scan|"
    r"Bitmap Heap Scan|Bitmap Index Scan)) on (\w+)"
)


def parse(path: Path) -> dict[str, dict]:
    blocks: dict[str, list[str]] = {}
    current: str | None = None
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        m = MARKER.search(line)
        if m:
            current = m.group(1)
            blocks[current] = []
        elif current:
            blocks[current].append(line)

    result: dict[str, dict] = {}
    for name, lines in blocks.items():
        text = "\n".join(lines)
        ex = re.search(r"Execution Time:\s*([\d.]+)\s*ms", text)
        pl = re.search(r"Planning Time:\s*([\d.]+)\s*ms", text)
        buf = re.search(r"Buffers:([^\n]*)", text)
        hit = read = 0
        if buf:
            h = re.search(r"shared hit=(\d+)", buf.group(1))
            r = re.search(r"read=(\d+)", buf.group(1))
            hit = int(h.group(1)) if h else 0
            read = int(r.group(1)) if r else 0
        scans: list[str] = []
        for kind, tbl in SCAN.findall(text):
            item = f"{kind} on {tbl}"
            if item not in scans:
                scans.append(item)
        batches = [int(x) for x in re.findall(r"Batches:\s*(\d+)", text)]
        workers = [int(x) for x in re.findall(r"Workers Launched:\s*(\d+)", text)]
        result[name] = {
            "exec_ms": float(ex.group(1)) if ex else None,
            "plan_ms": float(pl.group(1)) if pl else None,
            "hit": hit, "read": read,
            "scans": scans,
            "batches": max(batches) if batches else 0,
            "workers": max(workers) if workers else 0,
        }
    return result


def main() -> int:
    src = Path(sys.argv[1] if len(sys.argv) > 1 else "docs/explain_run.txt")
    if not src.exists():
        print(f"Нет файла {src}")
        return 1
    data = parse(src)

    print(f"{'Метка':<34}{'ms':>11}{'hit':>10}{'read':>10}{'batch':>7}{'work':>6}")
    print("-" * 78)
    for name, m in data.items():
        t = f"{m['exec_ms']:.2f}" if m["exec_ms"] is not None else "—"
        print(f"{name:<34}{t:>11}{m['hit']:>10}{m['read']:>10}{m['batches']:>7}{m['workers']:>6}")

    rows = ["| Запрос | Время до (ms) | Время после (ms) | Ускорение | Buffers read до/после | Сканирование до → после |",
            "|---|---|---|---|---|---|"]
    for i in range(1, 6):
        b, a = data.get(f"Q{i} BEFORE"), data.get(f"Q{i} AFTER")
        if not b or not a or b["exec_ms"] is None or a["exec_ms"] is None:
            rows.append(f"| Q{i} | — | — | — | — | нет данных |")
            continue
        speed = b["exec_ms"] / a["exec_ms"] if a["exec_ms"] else 0
        sb = ", ".join(b["scans"][:2]) or "—"
        sa = ", ".join(a["scans"][:2]) or "—"
        rows.append(f"| Q{i} | {b['exec_ms']:.2f} | {a['exec_ms']:.2f} | x{speed:.2f} "
                    f"| {b['read']} / {a['read']} | {sb} → {sa} |")

    out = Path("docs/explain_table.md")
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("\n".join(rows) + "\n", encoding="utf-8")
    print(f"\Таблица сохранена: {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())